// 每天读一遍的调度（docs/autobiography-plan.md §7.2 N1，2026-12-14 起的按天关系抽取改来）：卡片变了、或那一天认人结束时标改动；
// 等那一天认人和"他 / 她"都做完、内容指纹与上次成功不同才排任务，不另等时间（认人自己已有 1 小时 / 检查点的防抖）。
// 每个日期同时最多一个活动任务。每晚的画像批次前再全面核对一遍（catchUpNoteDays），漏标的、确认新人物后人变了的日期都会补上。
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../pipeline/day_people_jobs.dart' show activeDayPeopleJob, dayPeopleCards;
import '../pronouns/pronoun_jobs.dart' show pronounsPending;
import 'notes_input.dart';

/// 任务种类沿用 0.7 以前的名字（改名要重建整张任务表）；那时排着的任务指纹对不上，跑到时自己取消。
const dayNotesKind = 'day_relations';
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};
const emptyNotesHash = 'empty'; // 这一天没有有字的卡片

KindJobQueue dayNotesQueue(Store s) => KindJobQueue(s, kind: dayNotesKind);

/// 那一天的卡片或认出的人变了，要重读。在调用方的事务里。
Future<void> markNoteDayDirty(Store s, String date) => s.x(
      'INSERT INTO relation_days (logical_date, dirty_utc_ms) VALUES (?, ?) ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=excluded.dirty_utc_ms',
      [date, s.now],
    );

/// 这一天已经没有有字的卡片：删掉那一天记下的（用户划掉的留着），记成"空"。
Future<void> clearNoteDay(Store s, String date) async {
  final q = dayNotesQueue(s);
  for (final j in await q.jobsFor(date)) {
    await q.cancelWaiting(j['id'] as String, reason: 'no_cards');
  }
  await s.x('DELETE FROM notes WHERE logical_date=? AND revoked_utc_ms IS NULL', [date]);
  await s.x(
    'INSERT INTO relation_days (logical_date, dirty_utc_ms, done_hash, done_utc_ms) VALUES (?, NULL, ?, ?) '
    'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms',
    [date, emptyNotesHash, s.now],
  );
}

/// 自动入口：标过改动、那一天认人已做完、内容与上次成功不同的日期排任务。返回新排的个数。
Future<int> enqueueDayNotes(Store s) => s.tx(() async {
      var n = 0;
      for (final d in await s.q('SELECT logical_date, done_hash FROM relation_days WHERE dirty_utc_ms IS NOT NULL ORDER BY logical_date')) {
        final date = d['logical_date'] as String;
        if (await activeDayPeopleJob(s, date) != null || (await dayPeopleCards(s, date)).isNotEmpty) continue; // 先等这一天认完人
        if (await pronounsPending(s, date)) continue; // 再等这一天的"他 / 她"看完（原文带上指代标注，docs/person-views-plan.md §3）
        final input = await readNotesInput(s, date);
        if (input == null) {
          await clearNoteDay(s, date);
          continue;
        }
        if (input.hash == d['done_hash']) {
          await s.x('UPDATE relation_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          continue;
        }
        final q = dayNotesQueue(s), jobs = await q.jobsFor(date);
        var queued = false;
        for (final j in jobs.where((j) => _active.contains(j['state']))) {
          if (j['state'] == 'running' || j['stage'] == input.hash) {
            queued = true;
            continue;
          }
          await q.cancelWaiting(j['id'] as String, reason: 'content_changed');
        }
        if (queued || jobs.any((j) => j['state'] == 'dead' && j['stage'] == input.hash)) continue;
        await q.enqueue(date, idempotencyKey: '$dayNotesKind:$date', stage: input.hash);
        n++;
      }
      return n;
    });

/// 全面核对：有字的日子里指纹和上次成功不同的，以及以前读过、现在已经没有字的，都标改动。返回标了几天。
/// 提示词版本进了指纹，升级后所有日子都会重读。
Future<int> catchUpNoteDays(Store s) => s.tx(() async {
      final done = {for (final r in await s.q('SELECT logical_date, done_hash FROM relation_days')) r['logical_date'] as String: r['done_hash'] as String?};
      final dates = {
        for (final r in await s.q("SELECT DISTINCT record_date FROM cards WHERE deleted_utc_ms IS NULL AND TRIM(content) <> ''")) r['record_date'] as String,
        for (final MapEntry(:key, :value) in done.entries) if (value != null && value != emptyNotesHash) key,
      };
      var n = 0;
      for (final date in dates) {
        final input = await readNotesInput(s, date);
        if ((input?.hash ?? emptyNotesHash) == done[date]) continue;
        await markNoteDayDirty(s, date);
        n++;
      }
      return n;
    });

/// 还有几天没读完（关系网页上说"还剩几天"用）。
Future<int> noteDaysLeft(Store s) async =>
    (await s.q('SELECT COUNT(*) AS n FROM relation_days WHERE dirty_utc_ms IS NOT NULL')).single['n'] as int;
