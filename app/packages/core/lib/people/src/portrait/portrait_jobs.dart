// AI 人物画像的调度（2026-12-14，用户定）：不设每日上限，排队分批做。三种触发：
// 1. 每晚 23 点的批次：先全面核对关系抽取（catchUpRelationDays），再把内容指纹变了的人排上；23 点 App 没开着，下次打开时补做；
// 2. 用户在某个人的画像里点"现在分析"：不管指纹变没变都重做；
// 3. 用户在设置里点"全部分析"：所有人都重做。
// 每人同时最多一个活动任务；执行者在关系抽取还有任务排着或在跑时先等（画像要用最新的关系网）。
import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../network/person_network.dart';
import '../network/relations_jobs.dart' show catchUpRelationDays, enqueueDayRelations;
import '../pronouns/pronoun_jobs.dart' show catchUpPronounDays, enqueueDayPronouns;
import 'portrait_input.dart';

const personPortraitKind = 'person_portrait';
const portraitBatchSetting = 'portrait_batch_last_utc_ms';
const portraitBatchHour = 23;
const portraitForce = 'force', portraitAuto = 'auto'; // 任务的 stage：用户点的（不看指纹）/ 批次排的
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};

KindJobQueue personPortraitQueue(Store s) => KindJobQueue(s, kind: personPortraitKind);

/// 关系网用的"今天"（只影响关系强度的时间衰减）。
String portraitToday(Store s, String tzName) {
  final w = utcMsToWall(tzName, s.now);
  return '${w.year.toString().padLeft(4, '0')}-${w.month.toString().padLeft(2, '0')}-${w.day.toString().padLeft(2, '0')}';
}

/// 上次批次早于最近一个 23 点就该做了（从没做过也算）。
bool portraitBatchDue(int? lastMs, int nowMs, String tzName) {
  final w = utcMsToWall(tzName, nowMs);
  var checkpoint = wallToUtcMs(tzName, wall(w.year, w.month, w.day, portraitBatchHour));
  if (checkpoint > nowMs) checkpoint = wallToUtcMs(tzName, wall(w.year, w.month, w.day - 1, portraitBatchHour));
  return lastMs == null || lastMs < checkpoint;
}

/// 可以做画像的人：不是"我"、没合并进别人、没归档。是否有卡片由快照判断（没有卡片快照为 null）。
Future<List<String>> portraitCandidates(Store s) async => [
      for (final r in await s.q('SELECT id FROM people WHERE is_self=0 AND merged_into IS NULL AND archived_utc_ms IS NULL ORDER BY confirmed_utc_ms'))
        r['id'] as String,
    ];

Future<bool> portraitEligible(Store s, String personId) async =>
    (await s.q('SELECT 1 FROM people WHERE id=? AND is_self=0 AND merged_into IS NULL AND archived_utc_ms IS NULL', [personId])).isNotEmpty;

/// 给 [people]（默认所有可做的人）排画像。[force] = 不看指纹都重做；否则只排指纹和上次画像不同的。返回新排的个数。
Future<int> enqueuePortraits(Store s, {required String tzName, required bool force, List<String>? people}) async {
  final net = await readNetwork(s, today: portraitToday(s, tzName));
  final stored = {for (final r in await s.q('SELECT person_id, source_hash FROM person_portraits')) r['person_id'] as String: r['source_hash'] as String};
  final q = personPortraitQueue(s);
  var n = 0;
  for (final id in people ?? await portraitCandidates(s)) {
    if (!await portraitEligible(s, id)) continue;
    final input = await readPortraitInput(s, id, net);
    if (input == null || (!force && stored[id] == input.hash)) continue;
    final queued = await s.tx(() async {
      for (final j in (await q.jobsFor(id)).where((j) => _active.contains(j['state']))) {
        // 已经在跑的会用最新的内容出结果；排着的自动任务遇到"现在分析"就换成强制的
        if (j['state'] == 'running' || !force || j['stage'] == portraitForce) return false;
        await q.cancelWaiting(j['id'] as String, reason: 'replaced');
      }
      await q.enqueue(id, idempotencyKey: '$personPortraitKind:$id', stage: force ? portraitForce : portraitAuto);
      return true;
    });
    if (queued) n++;
  }
  return n;
}

/// 每晚的批次（App 启动、回到前台、定时检查时调用）：到点了才做。返回新排的画像个数；没到点返回 null。
Future<int?> runPortraitBatchIfDue(Store s, {required String tzName}) async {
  final last = await readSetting(s, portraitBatchSetting);
  if (!portraitBatchDue(last == null ? null : int.tryParse(last), s.now, tzName)) return null;
  await _relationsFirst(s);
  final n = await enqueuePortraits(s, tzName: tzName, force: false);
  await writeSetting(s, portraitBatchSetting, '${s.now}');
  return n;
}

/// 用户点"现在分析"：这个人马上重做（关系抽取还有没做完的日期时，先补做关系再做画像）。返回是否排上（已经在做就是 false）。
Future<bool> requestPortrait(Store s, String personId, {required String tzName}) async {
  await _relationsFirst(s);
  return await enqueuePortraits(s, tzName: tzName, force: true, people: [personId]) > 0;
}

/// 用户点"全部分析"：所有人都重做。返回排上的个数。
Future<int> requestAllPortraits(Store s, {required String tzName}) async {
  await _relationsFirst(s);
  return enqueuePortraits(s, tzName: tzName, force: true);
}

/// 先把"他 / 她"和关系抽取该补的日期排上任务，画像执行者就会等它们做完。
Future<void> _relationsFirst(Store s) async {
  await catchUpPronounDays(s);
  await enqueueDayPronouns(s);
  await catchUpRelationDays(s);
  await enqueueDayRelations(s);
}

/// "他 / 她"、关系抽取或按对核对还有排着或在跑的任务（画像先等它们）。
Future<bool> relationsPending(Store s) async => (await s.q(
        "SELECT 1 FROM processing_jobs WHERE kind IN ('day_pronouns','day_relations','relation_reconcile') AND state IN ('queued','running') LIMIT 1"))
    .isNotEmpty;
