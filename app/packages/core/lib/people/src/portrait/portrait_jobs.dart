// AI 人物画像的调度（2026-12-14，用户定）：不设每日上限，排队分批做。三种触发：
// 1. 每晚 23 点的批次：先全面核对每天读一遍（catchUpNoteDays），再把该更新的人排上（[portraitDue]）；23 点 App 没开着，下次打开时补做；
// 2. 用户在某个人的画像里点"现在写"：不管指纹变没变都重做；
// 3. 用户在设置里点"全部分析"：所有人都重做。
// 每人同时最多一个活动任务；执行者在每天读一遍还有任务排着或在跑时先等（画像要用最新的关系网）。
import 'dart:convert';

import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../ai/person_network_assets.dart' show personPortraitPromptVersion;
import '../network/person_network.dart';
import '../knowledge/archive.dart' show ensureSelfPerson;
import '../network/notes_jobs.dart' show catchUpNoteDays, enqueueDayNotes;
import '../pronouns/pronoun_jobs.dart' show catchUpPronounDays, enqueueDayPronouns;
import '../self/self_input.dart';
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

/// 该不该更新（docs/autobiography-plan.md §5.5：会长，不会换一张脸）：没写过、旧写法、用户自己说了新的、依据的卡片没了、
/// 多了（或改过正文的）3 张以上、或离上次满 14 天且有这样的卡片。只是关系网变了不重写。[stored]：person_portraits 那一行。
bool portraitDue(Row? stored, PortraitInput input, int nowMs) {
  if (stored == null || stored['prompt_version'] != personPortraitPromptVersion) return true;
  if (stored['source_hash'] == input.hash) return false;
  final j = jsonDecode(stored['portrait_json'] as String) as Map, seen = (j['seen'] as Map?) ?? const {};
  if (input.level == PortraitLevel.card || j['level'] != input.level.name) return true; // 直接列出来的不花钱；够写长一点了就重写
  if (j['own'] != input.own || seen.keys.any((c) => !input.revisions.containsKey(c))) return true;
  final fresh = input.revisions.entries.where((c) => seen[c.key] != c.value).length;
  return fresh >= 3 || fresh > 0 && nowMs - (stored['generated_utc_ms'] as int) >= const Duration(days: 14).inMilliseconds;
}

Future<bool> isSelfPerson(Store s, String personId) async => (await s.q('SELECT 1 FROM people WHERE id=? AND is_self=1', [personId])).isNotEmpty;

/// 自画像该不该写（docs/autobiography-plan.md §7.3 B）：第一次攒够条目就写；以后每周日那次批次，内容变了才写。
Future<bool> selfPortraitDue(Store s, SelfInput input, {required String tzName}) async {
  if (!input.enough) return false;
  final last = (await s.q('SELECT source_hash, generated_utc_ms FROM self_portraits ORDER BY month DESC LIMIT 1')).firstOrNull;
  if (last == null) return true;
  if (last['source_hash'] == input.hash) return false;
  final w = utcMsToWall(tzName, s.now);
  var sunday = wallToUtcMs(tzName, wall(w.year, w.month, w.day - w.weekday % 7, portraitBatchHour)); // 最近一个周日的 23 点
  if (sunday > s.now) sunday = wallToUtcMs(tzName, wall(w.year, w.month, w.day - w.weekday % 7 - 7, portraitBatchHour));
  return (last['generated_utc_ms'] as int) < sunday;
}

/// 排自画像（人物是"我"的那个任务）。[force] = 不看时间都写。返回排上没有（已经在做、材料不够就是 false）。
Future<bool> enqueueSelfPortrait(Store s, {required String tzName, required bool force}) async {
  final selfId = await s.tx(() => ensureSelfPerson(s)), input = await readSelfInput(s, tzName: tzName);
  if (input == null || (force ? !input.enough : !await selfPortraitDue(s, input, tzName: tzName))) return false;
  return s.tx(() => _enqueue(s, selfId, force));
}

/// 同一个人同时只排一个：正在跑的会用最新的内容出结果；排着的自动任务、等着再试的遇到用户点的就换成马上写。
Future<bool> _enqueue(Store s, String id, bool force) async {
  final q = personPortraitQueue(s);
  for (final j in (await q.jobsFor(id)).where((j) => _active.contains(j['state']))) {
    if (j['state'] == 'running' || !force) return false;
    if (j['stage'] == portraitForce && j['state'] != 'retry_wait') return false;
    // 用户又点了一次、上次没写成还在等着：不等了，重新排
    await q.cancelWaiting(j['id'] as String, reason: 'replaced');
  }
  await q.enqueue(id, idempotencyKey: '$personPortraitKind:$id', stage: force ? portraitForce : portraitAuto);
  return true;
}

/// 给 [people]（默认所有可做的人）排画像。[force] = 都重做；否则只排该更新的。返回新排的个数。
Future<int> enqueuePortraits(Store s, {required String tzName, required bool force, List<String>? people}) async {
  final net = await readNetwork(s, today: portraitToday(s, tzName));
  final stored = {for (final r in await s.q('SELECT * FROM person_portraits')) r['person_id'] as String: r};
  var n = 0;
  for (final id in people ?? await portraitCandidates(s)) {
    if (!await portraitEligible(s, id)) continue;
    final input = await readPortraitInput(s, id, net);
    if (input == null) {
      await s.x('DELETE FROM person_portraits WHERE person_id=?', [id]); // 和 TA 有关的卡片一张都没有了：旧画像没有依据，不留
      continue;
    }
    if (!force && !portraitDue(stored[id], input, s.now)) continue;
    if (await s.tx(() => _enqueue(s, id, force))) n++;
  }
  return n;
}

/// 每晚的批次（App 启动、回到前台、定时检查时调用）：到点了才做。返回新排的画像个数；没到点返回 null。
Future<int?> runPortraitBatchIfDue(Store s, {required String tzName}) async {
  final last = await readSetting(s, portraitBatchSetting);
  if (!portraitBatchDue(last == null ? null : int.tryParse(last), s.now, tzName)) return null;
  await _relationsFirst(s);
  await enqueueSelfPortrait(s, tzName: tzName, force: false); // 先写自画像：别人的画像要用它
  final n = await enqueuePortraits(s, tzName: tzName, force: false);
  await writeSetting(s, portraitBatchSetting, '${s.now}');
  return n;
}

/// 用户点"现在写"：这个人马上重做（还有没读完的日子时，先读完再做画像）。返回是否排上（已经在做就是 false）。
Future<bool> requestPortrait(Store s, String personId, {required String tzName}) async {
  await _relationsFirst(s);
  return await enqueuePortraits(s, tzName: tzName, force: true, people: [personId]) > 0;
}

/// 用户在"我"那一页点"更新"、或聊完自己：马上重写自画像。返回是否排上。
Future<bool> requestSelfPortrait(Store s, {required String tzName}) async {
  await _relationsFirst(s);
  return enqueueSelfPortrait(s, tzName: tzName, force: true);
}

/// 用户点"全部分析"：所有人都重做。返回排上的个数。
Future<int> requestAllPortraits(Store s, {required String tzName}) async {
  await _relationsFirst(s);
  await enqueueSelfPortrait(s, tzName: tzName, force: true);
  return enqueuePortraits(s, tzName: tzName, force: true);
}

/// 用户停下重新整理：[sinceMs] 以后要求写、还没开始的都不写了。在调用方的事务里。
Future<void> cancelPortraits(Store s, {required int sinceMs}) async {
  for (final j in await s.q("SELECT id FROM processing_jobs WHERE kind='$personPortraitKind' AND stage='$portraitForce' AND created_utc_ms>=?", [sinceMs])) {
    await personPortraitQueue(s).cancelWaiting(j['id'] as String, reason: 'stopped');
  }
}

/// 先把"他 / 她"和每天读一遍该补的日期排上任务，画像执行者就会等它们做完。
Future<void> _relationsFirst(Store s) async {
  await catchUpPronounDays(s);
  await enqueueDayPronouns(s);
  await catchUpNoteDays(s);
  await enqueueDayNotes(s);
}

/// "他 / 她"、每天读一遍或每一对的来龙去脉还有排着或在跑的任务（画像先等它们）。
Future<bool> relationsPending(Store s) async => (await s.q(
        "SELECT 1 FROM processing_jobs WHERE kind IN ('day_pronouns','day_relations','relation_reconcile') AND state IN ('queued','running') LIMIT 1"))
    .isNotEmpty;

/// 正在写自画像：别人的画像要用它，等它写完（几件一起做时）。
Future<bool> selfWriting(Store s) async => (await s.q(
        "SELECT 1 FROM processing_jobs j JOIN people p ON p.id=j.subject_id WHERE j.kind='$personPortraitKind' AND j.state='running' AND j.lease_until_utc_ms>=? AND p.is_self=1 LIMIT 1",
        [s.now]))
    .isNotEmpty;
