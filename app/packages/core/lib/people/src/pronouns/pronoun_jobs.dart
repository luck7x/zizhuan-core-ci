// "他 / 她和资料线索"的调度（docs/person-views-plan.md §3，照按天抽关系的调度）：那一天认人结束时标改动；等那一天认人做完、
// 内容指纹与上次成功不同才排任务。记账和全天整理都等它做完（docs/understand-once-plan.md ①）。
// 每晚和升级时全面核对一遍（catchUpPronounDays）：确认新人物、填了性别后指纹变了的日期都会补上。
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../pipeline/day_people_jobs.dart' show activeDayPeopleJob, dayPeopleCards;
import '../read/current_people.dart';
import 'pronoun_input.dart';

const dayPronounsKind = 'day_pronouns';
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};
const emptyPronounsHash = 'empty'; // 这一天没有要看的卡

KindJobQueue dayPronounsQueue(Store s) => KindJobQueue(s, kind: dayPronounsKind);

/// 那一天的卡片或认出的人变了，要重新看。在调用方的事务里。
Future<void> markPronounDayDirty(Store s, String date) => s.x(
      'INSERT INTO pronoun_days (logical_date, dirty_utc_ms) VALUES (?, ?) ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=excluded.dirty_utc_ms',
      [date, s.now],
    );

Future<void> _markDone(Store s, String date, String hash, {String? model}) => s.x(
      'INSERT INTO pronoun_days (logical_date, dirty_utc_ms, done_hash, done_utc_ms, model) VALUES (?, NULL, ?, ?, ?) '
      'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms, model=excluded.model',
      [date, hash, s.now, model],
    );

/// 这一天没有要看的卡了：撤掉等着的任务，记成"空"（卡片自己的旧标注随版本失效，不用删）。
Future<void> clearPronounDay(Store s, String date) async {
  final q = dayPronounsQueue(s);
  for (final j in await q.jobsFor(date)) {
    await q.cancelWaiting(j['id'] as String, reason: 'no_cards');
  }
  await _markDone(s, date, emptyPronounsHash);
}

/// 发布成功：记下指纹（执行者在发布事务里调）。
Future<void> pronounDayDone(Store s, String date, String hash, String model) => _markDone(s, date, hash, model: model);

/// 这一天的"他 / 她"还没看完（标了改动或有活动任务）：关系证据先等它。
Future<bool> pronounsPending(Store s, String date) async {
  if ((await s.q('SELECT 1 FROM pronoun_days WHERE logical_date=? AND dirty_utc_ms IS NOT NULL', [date])).isNotEmpty) return true;
  return (await dayPronounsQueue(s).jobsFor(date)).any((j) => _active.contains(j['state']));
}

/// 这一天的"他 / 她"马上就要看、或正在看（整理先等它）；正在出错重试的不算，不耽误整理。
Future<bool> pronounsRunning(Store s, String date) async {
  final input = await readPronounInput(s, date);
  if (input == null || input.spots.isEmpty) return false; // 这一天没写"他""她"
  final active = [for (final j in await dayPronounsQueue(s).jobsFor(date)) if (_active.contains(j['state'])) j];
  if (active.isNotEmpty) return active.any((j) => j['state'] == 'queued' || j['state'] == 'running');
  final d = (await s.q('SELECT done_hash FROM pronoun_days WHERE logical_date=? AND dirty_utc_ms IS NOT NULL', [date])).firstOrNull;
  if (d == null || input.hash == d['done_hash']) return false; // 内容没变
  return !(await dayPronounsQueue(s).jobsFor(date)).any((j) => j['state'] == 'dead' && j['stage'] == input.hash);
}

/// 自动入口：标过改动、那一天认人已做完、内容与上次成功不同的日期排任务。返回新排的个数。
Future<int> enqueueDayPronouns(Store s) => s.tx(() async {
      var n = 0;
      for (final d in await s.q('SELECT logical_date, done_hash FROM pronoun_days WHERE dirty_utc_ms IS NOT NULL ORDER BY logical_date')) {
        final date = d['logical_date'] as String;
        if (await activeDayPeopleJob(s, date) != null || (await dayPeopleCards(s, date)).isNotEmpty) continue; // 先等这一天认完人
        final input = await readPronounInput(s, date);
        if (input == null) {
          await clearPronounDay(s, date);
          continue;
        }
        if (input.hash == d['done_hash']) {
          await s.x('UPDATE pronoun_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          continue;
        }
        final q = dayPronounsQueue(s), jobs = await q.jobsFor(date);
        var queued = false;
        for (final j in jobs.where((j) => _active.contains(j['state']))) {
          if (j['state'] == 'running' || j['stage'] == input.hash) {
            queued = true;
            continue;
          }
          await q.cancelWaiting(j['id'] as String, reason: 'content_changed');
        }
        if (queued) continue;
        if (jobs.any((j) => j['state'] == 'dead' && j['stage'] == input.hash)) {
          // 同样的内容已经放弃过：不再排，也不挡关系证据
          await s.x('UPDATE pronoun_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          continue;
        }
        await q.enqueue(date, idempotencyKey: '$dayPronounsKind:$date', stage: input.hash);
        n++;
      }
      return n;
    });

/// 全面核对：有代词或认出了人的日期里，指纹和上次成功不同的都标改动。返回标了几天。提示词版本进了指纹，升级后所有这样的日期都会重看。
Future<int> catchUpPronounDays(Store s) => s.tx(() async {
      final done = {for (final r in await s.q('SELECT logical_date, done_hash FROM pronoun_days')) r['logical_date'] as String: r['done_hash'] as String?};
      final dates = {
        for (final r in await s.q('SELECT DISTINCT c.record_date FROM $currentPeopleSql')) r['record_date'] as String,
        for (final r in await s.q("SELECT DISTINCT record_date FROM cards WHERE deleted_utc_ms IS NULL AND (content LIKE '%他%' OR content LIKE '%她%')"))
          r['record_date'] as String,
        for (final MapEntry(:key, :value) in done.entries) if (value != null && value != emptyPronounsHash) key,
      };
      var n = 0;
      for (final date in dates) {
        final input = await readPronounInput(s, date);
        if ((input?.hash ?? emptyPronounsHash) == done[date]) continue;
        await markPronounDayDirty(s, date);
        n++;
      }
      return n;
    });
