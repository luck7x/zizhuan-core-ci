// 按天认人的调度（docs/extraction-retire-plan.md §3.3）：找这一天要认的卡、算到期、建任务并把这一批固定下来。
// 每个日期同时最多一个活动任务（幂等键）；一个任务就是一个批次，批次结束后再为剩下的卡建下一个。
import '../../../base/src/day_due.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../projection/card_people_source.dart';

const dayPeopleKind = 'day_people';
const dayPeopleDelayMs = 60000; // 最后一次提出认人满 1 分钟（0.7 起：写完就改对名字；原来 1 小时），或之后经过下面的检查点
const dayPeopleCheckpointHours = [12, 17, 23];
const dayPeopleDailyRequests = 200; // 每天最多实际请求数（主请求与返修都算；0.7 起一两张卡就认一次，升级时还要把旧卡重读一遍）
const dayPeopleBatchCards = 10; // 实验里 20 张一批不达标（§3.6）
const dayPeopleBatchChars = 8000;

KindJobQueue dayPeopleQueue(Store s) => KindJobQueue(s, kind: dayPeopleKind);

const _wanted = '$peopleWantedSql AND NOT ($peopleGivenUpSql)';
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};

/// 这一天要认、还没放弃的卡，按记录时间排。[failures] 是当前代际的失败次数。
Future<List<Row>> dayPeopleCards(Store s, String date) => s.q(
      'SELECT c.id, c.revision, c.content, c.input_tz, st.generation, st.requested_utc_ms, '
      'CASE WHEN st.failed_generation IS st.generation THEN st.failures ELSE 0 END AS failures '
      'FROM cards c JOIN card_people_state st ON st.card_id = c.id WHERE c.record_date=? AND $_wanted ORDER BY c.input_utc_ms, c.id',
      [date],
    );

/// 这一天活动中的认人任务（最多一个）。
Future<Row?> activeDayPeopleJob(Store s, String date) async =>
    (await dayPeopleQueue(s).jobsFor(date)).where((j) => _active.contains(j['state'])).firstOrNull;

/// 下一批：没失败过的按顺序最多 10 张、8000 字（第一张再长也单独成批）；都失败过的每次一张，不让一张卡拖累整批。
List<Row> nextDayPeopleBatch(List<Row> cards) {
  final fresh = [for (final c in cards) if (c['failures'] == 0) c];
  if (fresh.isEmpty) return cards.take(1).toList();
  final batch = <Row>[];
  var chars = 0;
  for (final c in fresh) {
    final length = (c['content'] as String).length;
    if (batch.isNotEmpty && (batch.length == dayPeopleBatchCards || chars + length > dayPeopleBatchChars)) break;
    batch.add(c);
    chars += length;
  }
  return batch;
}

Future<void> _start(Store s, String date, List<Row> cards) async {
  final id = await dayPeopleQueue(s).enqueue(date, idempotencyKey: '$dayPeopleKind:$date');
  for (final (i, c) in nextDayPeopleBatch(cards).indexed) {
    await s.x('INSERT INTO day_people_batch (job_id, ordinal, card_id, card_revision, generation) VALUES (?, ?, ?, ?, ?)',
        [id, i + 1, c['id'], c['revision'], c['generation']]);
  }
}

/// 到期：有手动提出的（0）就马上；否则看最晚一次提出的时刻。到期后这一天要认的卡一起排。
bool _due(Store s, String date, List<Row> cards) {
  final asked = [for (final c in cards) c['requested_utc_ms'] as int];
  if (asked.contains(0)) return true;
  final last = asked.reduce((a, b) => a > b ? a : b);
  return dueAfterChange(last, s.now, delayMs: dayPeopleDelayMs,
      checkpointsMs: wallCheckpoints(date, cards.last['input_tz'] as String, dayPeopleCheckpointHours));
}

/// 自动入口：到期、没有活动任务的日期各排一个任务。返回新排的个数。
Future<int> enqueueDayPeople(Store s) => s.tx(() async {
      var n = 0;
      for (final d in await s.q('SELECT DISTINCT c.record_date FROM cards c JOIN card_people_state st ON st.card_id = c.id WHERE $_wanted ORDER BY c.record_date')) {
        final date = d['record_date'] as String;
        if (await activeDayPeopleJob(s, date) != null) continue;
        final cards = await dayPeopleCards(s, date);
        if (cards.isEmpty || !_due(s, date, cards)) continue;
        await _start(s, date, cards);
        n++;
      }
      return n;
    });

/// 马上认这一天（全天整理在等、"现在整理"）：没有任务就排上，退避中的提前到现在；等凭据、等额度的不提前。
/// 返回 true = 这一天还有认人要等（任务在排或在跑）。
Future<bool> startDayPeople(Store s, String date) => s.tx(() async {
      final job = await activeDayPeopleJob(s, date);
      if (job != null) {
        if (job['last_error_class'] != 'quota') await dayPeopleQueue(s).retryNow(job['id'] as String);
        return true;
      }
      final cards = await dayPeopleCards(s, date);
      if (cards.isEmpty) return false;
      await _start(s, date, cards);
      return true;
    });
