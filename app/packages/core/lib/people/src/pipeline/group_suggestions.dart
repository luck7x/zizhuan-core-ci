import 'dart:convert';

import 'package:characters/characters.dart';

import '../domain/group_candidates.dart';
import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/store.dart';

abstract interface class GroupNamePlanner {
  /// [threadTitles]：这组人共同出现的卡片所属的"事"（现在是大事名，由 [CardTitles] 给出）。
  Future<String?> name(List<String> summaries, List<String> threadTitles);
}

/// 一次大家在一起的经历（全天整理时间线里的一个条目）：[people] 是一起参与的人。
typedef SharedMoment = ({String id, String title, Set<String> cards, Set<String> people});

/// 两个日期（含）之间的共同经历；由装配注入 day 的实现，people 不直接依赖 day（extraction-retire-plan §6）。
typedef SharedMoments = Future<List<SharedMoment>> Function(Store s, String from, String to);

/// 给一组卡片返回它们所属的事的名字（分组起名的候选名，docs/milestones-plan.md §8）；由装配注入 time 的实现，people 不直接依赖 time。
typedef CardTitles = Future<List<String>> Function(Store s, Set<String> cardIds);

class _GroupEvidence {
  _GroupEvidence(this.members, this.summaries, this.titles);
  final List<String> members, summaries, titles; // summaries：共同经历的标题
  String get key => jsonEncode(members);
}

Future<List<_GroupEvidence>> _groupCandidates(Store s, String day, SharedMoments momentsOf, CardTitles? titlesOf) async {
  final from = plusDays(
    DateTime.parse('${day}T00:00:00Z'),
    -179,
  ).toIso8601String().substring(0, 10);
  final known = {
    for (final p in await s.q('SELECT id FROM people WHERE is_self=0 AND archived_utc_ms IS NULL AND merged_into IS NULL')) p['id'] as String,
  };
  final moments = await momentsOf(s, from, day);
  final events = {for (final m in moments) m.id: m.people.intersection(known)};
  final groups = <String, Set<String>>{};
  for (final row in await s.q(
    'SELECT m.group_id,m.person_id FROM person_group_members m JOIN person_groups g ON g.id=m.group_id JOIN people p ON p.id=m.person_id '
    'WHERE m.revoked_utc_ms IS NULL AND g.revoked_utc_ms IS NULL AND p.archived_utc_ms IS NULL AND p.merged_into IS NULL',
  )) {
    (groups[row['group_id'] as String] ??= {}).add(row['person_id'] as String);
  }
  final closed = await s.q(
    "SELECT member_ids_json,state,decided_utc_ms,created_utc_ms FROM group_suggestions WHERE revoked_utc_ms IS NULL AND state IN ('open','dismissed')",
  );
  final result = <_GroupEvidence>[];
  for (final clique in personGroupCliques(events)) {
    final members = clique.toSet(), key = jsonEncode(clique);
    // 以候选人数为分母：已有组覆盖候选至少 80% 时不再推荐；小组中的单人不会屏蔽整个大团。
    if (groups.values.any(
      (g) => members.intersection(g).length / members.length >= .8,
    )) {
      continue;
    }
    if (closed.any(
      (r) =>
          r['member_ids_json'] == key &&
          (r['state'] == 'open' ||
              s.now -
                      (r['decided_utc_ms'] as int? ??
                          r['created_utc_ms'] as int) <=
                  const Duration(days: 90).inMilliseconds),
    )) {
      continue;
    }
    final common = {
      for (final entry in events.entries)
        if (members.every(entry.value.contains)) entry.key,
    };
    result.add(
      _GroupEvidence(
        clique,
        {for (final m in moments) if (common.contains(m.id) && m.title.isNotEmpty) m.title}.toList(),
        titlesOf == null
            ? const []
            : await titlesOf(s, {for (final m in moments) if (common.contains(m.id)) ...m.cards}),
      ),
    );
  }
  return result;
}

/// 启动/回前台入口；不调用抽取模型。名字服务缺失或失败时使用“常一起的人”。
Future<int> enqueueGroupSuggestions(
  Store s, {
  required SharedMoments momentsOf,
  GroupNamePlanner? planner,
  String tzName = 'Asia/Shanghai',
  CardTitles? titlesOf,
}) async {
  final claim = await s.tx(() async {
    final settings = await s.q(
      "SELECT value_json FROM settings WHERE name='day_boundary_min'",
    );
    final boundary = settings.isEmpty
        ? 240
        : jsonDecode(settings.single['value_json'] as String) as int;
    final day = logicalDate(
          utcMsToWall(tzName, s.now),
          boundary,
        ).toIso8601String().substring(0, 10),
        key = 'group_suggestions:$day';
    if ((await s.q('SELECT 1 FROM settings WHERE name=?', [key])).isNotEmpty) {
      return null;
    }
    await s.x('INSERT INTO settings(name,value_json) VALUES (?,?)', [
      key,
      'true',
    ]);
    return (day: day, candidates: await _groupCandidates(s, day, momentsOf, titlesOf));
  });
  if (claim == null) return 0;
  final proposals = <({String members, String name})>[];
  for (final candidate in claim.candidates) {
    var name = '常一起的人';
    if (planner != null) {
      try {
        final value = await planner.name(candidate.summaries, candidate.titles);
        if (value != null && value.trim().isNotEmpty) {
          name = value.trim().characters.take(6).join();
        }
      } catch (_) {
        /* 默认名称 */
      }
    }
    proposals.add((members: candidate.key, name: name));
  }
  return s.tx(() async {
    final current = {
      for (final candidate in await _groupCandidates(s, claim.day, momentsOf, titlesOf))
        candidate.key,
    };
    final open =
        (await s.q(
              "SELECT COUNT(*) AS n FROM group_suggestions WHERE state='open' AND revoked_utc_ms IS NULL",
            )).single['n']
            as int;
    var inserted = 0;
    for (final proposal in proposals) {
      if (inserted + open >= 3) break;
      if (!current.contains(proposal.members)) continue;
      await s.x(
        "INSERT INTO group_suggestions(id,member_ids_json,name,state,created_utc_ms) VALUES (?,?,?,'open',?)",
        [s.newId(), proposal.members, proposal.name, s.now],
      );
      inserted++;
    }
    return inserted;
  });
}
