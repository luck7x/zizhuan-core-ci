// 合并同一个人的两份人物（docs/autobiography-plan.md §7.1 A8）：多半是名字听错过，当时建成了两个人。
// 被并的人的资料、标签、看法、分组、聊天、关系实际搬到留下的人名下（记下搬了哪些行，撤销时搬回去），再设 merged_into、重建相关卡片；
// 读取方不用改。和留下的人重复的（同名的分组、同一项资料、同一个别名）不搬，留在原处，撤销后照旧。
import 'dart:convert';

import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../domain/identity.dart';
import '../domain/sounds_like.dart';
import '../knowledge/archive.dart' show pairKeyOf;
import '../projection/card_people_rebuild.dart';
import '../proof/proof_commands.dart' show fixWritten;
import '../proof/respell.dart' show ProofText;
import 'person_profiles.dart' show genderLabel, relationLabel;

const mergeCommandKind = 'mergePeople';

/// 用户说过"不是同一个人"的对子（两人 id 按序连接），不再提示。
const notSamePeopleSetting = 'not_same_people';

/// 直接改归属的表：条件是"和留下的人没有重复"（f = 被并的人的一行，?1 = 留下的人）。
const _owned = {
  'person_tags': 'NOT EXISTS (SELECT 1 FROM person_tags t WHERE t.person_id=?1 AND t.tag=f.tag AND t.revoked_utc_ms IS NULL)',
  'person_notes': '1',
  'person_chats': '1',
  'person_chat_turns': '1',
  'person_chat_notes': '1',
  'portrait_revocations': '1',
  'person_group_members': 'NOT EXISTS (SELECT 1 FROM person_group_members t WHERE t.person_id=?1 AND t.group_id=f.group_id AND t.revoked_utc_ms IS NULL)',
  'person_aliases': "NOT EXISTS (SELECT 1 FROM person_aliases t WHERE t.person_id=?1 AND t.alias_norm=f.alias_norm AND t.scope=f.scope "
      "AND IFNULL(t.context_person_id,'')=IFNULL(f.context_person_id,'') AND t.revoked_utc_ms IS NULL)",
};

class PersonMergeCommands {
  PersonMergeCommands(this.s, this.proofText);
  final Store s;
  final ProofText proofText;

  /// 把 [from] 并进 [into]（留下 [into] 的名字）。两个名字听起来像时，[from] 的名字是听错写成的：写着它的卡片正文一起改过来；
  /// 否则记成 [into] 的别名。返回命令 ID（可撤销）。
  Future<String> mergePeople(String from, String into) => s.tx(() async {
        final people = {
          for (final r in await s.q('SELECT * FROM people WHERE id IN (?, ?) AND is_self=0 AND merged_into IS NULL AND archived_utc_ms IS NULL', [from, into])) r['id'] as String: r,
        };
        if (from == into || people.length != 2) throw CommandRejected('no_person');
        final old = people[from]!['display_name'] as String, name = people[into]!['display_name'] as String, norm = normalizePersonText(old);
        final log = CommandJournal(s), command = await log.record(mergeCommandKind, args: {'from': from, 'into': into});
        final moved = <String, List<String>>{};

        for (final MapEntry(key: table, value: fresh) in _owned.entries) {
          final live = table == 'portrait_revocations' ? '' : 'f.revoked_utc_ms IS NULL AND ';
          final ids = [for (final r in await s.q('SELECT f.id FROM $table f WHERE f.person_id=?2 AND $live$fresh', [into, from])) r['id'] as String];
          await _own(table, ids, into);
          if (ids.isNotEmpty) moved[table] = ids;
        }
        // 资料：性别留下的人已经填了就不搬；关系里已经有更细的（高中同学）就不搬粗的（同学）；别的同一项同一个值不重复
        final has = {for (final r in await s.q('SELECT label, value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL', [into])) (r['label'] as String, r['value'] as String)};
        final fields = [
          for (final r in await s.q('SELECT id, label, value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL', [from]))
            if (switch (r['label']) {
              genderLabel => !has.any((h) => h.$1 == genderLabel && h.$2.isNotEmpty),
              relationLabel => !has.any((h) => h.$1 == relationLabel && h.$2.contains(r['value'] as String)),
              _ => !has.contains((r['label'], r['value'])),
            })
              r['id'] as String,
        ];
        await _own('person_fields', fields, into);
        if (fields.isNotEmpty) moved['person_fields'] = fields;
        final relations = await _moveRelations(from, into, command, log);
        if ((await s.q('SELECT 1 FROM avatars WHERE owner=?', [into])).isEmpty && await s.x('UPDATE avatars SET owner=? WHERE owner=?', [into, from]) > 0) moved['avatars'] = [from];

        await s.x('UPDATE people SET merged_into=? WHERE id=?', [into, from]);
        final heard = [for (final r in await s.q('SELECT heard, times FROM heard_forms WHERE person_id=?', [from])) {'heard': r['heard'], 'times': r['times']}];
        for (final h in heard) {
          await s.x('INSERT INTO heard_forms (person_id, heard, times, last_utc_ms) VALUES (?1, ?2, ?3, ?4) ON CONFLICT(person_id, heard) DO UPDATE SET times=times+?3', [into, h['heard'], h['times'], s.now]);
        }
        await s.x('DELETE FROM heard_forms WHERE person_id=?', [from]);
        final marks = [for (final r in await s.q('SELECT id FROM card_fixes WHERE person_id=?', [from])) r['id'] as String];
        await _own('card_fixes', marks, into);
        if (marks.isNotEmpty) moved['card_fixes'] = marks;

        final cards = {for (final r in await s.q('SELECT DISTINCT card_id FROM card_people WHERE person_id=?', [from])) r['card_id'] as String};
        for (final card in cards) {
          await rebuildCardPeople(s, card);
        }
        final fixes = <Map<String, Object?>>[];
        if (misheardOf(old, name)) {
          for (final card in cards.intersection(await personSourceCards(s, {norm}))) {
            fixes.addAll(await fixWritten(s, proofText, card, heardNorm: norm, written: name, personId: into));
          }
        } else if (norm != normalizePersonText(name) && (await s.q('SELECT 1 FROM person_aliases WHERE person_id=? AND alias_norm=? AND scope=\'global\' AND revoked_utc_ms IS NULL', [into, norm])).isEmpty) {
          await log.insertOwned('person_aliases', command, {
            'id': s.newId(), 'person_id': into, 'alias': old, 'alias_norm': norm, 'scope': 'global', 'source': 'user', 'created_utc_ms': s.now,
          });
        }
        final changes = {'moved': moved, 'relations': relations, 'heard': heard};
        await s.x('INSERT INTO merge_log (id, from_person_id, into_person_id, changes_json, merged_utc_ms) VALUES (?, ?, ?, ?, ?)', [command, from, into, jsonEncode(changes), s.now]);
        await log.updateArgs(command, {'from': from, 'into': into, 'fixes': fixes});
        return command;
      });

  Future<void> _own(String table, List<String> ids, String person) async {
    for (final id in ids) {
      await s.x('UPDATE $table SET person_id=? WHERE id=?', [person, id]);
    }
  }

  /// 用户标的关系：换成留下的人（没有方向的要求 a < b，必要时对调）；两个人之间的、和留下的人已有的重复的作废。返回改动前的样子。
  Future<List<Map<String, Object?>>> _moveRelations(String from, String into, String command, CommandJournal log) async {
    final before = <Map<String, Object?>>[], active = await s.q("SELECT * FROM user_relations WHERE state='active'");
    String key(String a, String b, Row r) => '${pairKeyOf(a, b)}|${r['kind']}|${r['label'] ?? ''}'; // 一对人可以有几个说法：说法也一样才算重复
    final taken = {for (final r in active) if (r['a_person_id'] == into || r['b_person_id'] == into) key(r['a_person_id'] as String, r['b_person_id'] as String, r)};
    for (final r in active) {
      if (r['a_person_id'] != from && r['b_person_id'] != from) continue;
      var a = r['a_person_id'] == from ? into : r['a_person_id'] as String, b = r['b_person_id'] == from ? into : r['b_person_id'] as String;
      if (a == b || !taken.add(key(a, b, r))) {
        await log.revoke('user_relations', r['relation_key'] as String, command);
        continue;
      }
      if (r['directed'] == 0 && a.compareTo(b) > 0) (a, b) = (b, a);
      before.add({'key': r['relation_key'], 'a': r['a_person_id'], 'b': r['b_person_id']});
      await s.x('UPDATE user_relations SET a_person_id=?, b_person_id=? WHERE relation_key=?', [a, b, r['relation_key']]);
    }
    return before;
  }

  /// "不是同一个人"：这一对以后不再提示。
  Future<void> notSame(String x, String y) => s.tx(() async => writeSetting(s, notSamePeopleSetting, jsonEncode({...await _notSame(s), pairKeyOf(x, y)}.toList())));
}

Future<Set<String>> _notSame(Store s) async => {
      if (await readSetting(s, notSamePeopleSetting) case final String v) ...(jsonDecode(v) as List).cast<String>(),
    };

/// 撤销合并：搬过的行搬回去。在撤销的事务里，在作废的行恢复之后、重建之前调用；返回要重建的卡片。
Future<Set<String>> unmergePeople(Store s, String command, Map<String, Object?> args) async {
  final from = args['from'] as String, into = args['into'] as String;
  final row = (await s.q('SELECT changes_json FROM merge_log WHERE id=? AND undone_utc_ms IS NULL', [command])).firstOrNull;
  if (row == null || (await s.q('SELECT 1 FROM people WHERE id=? AND merged_into=?', [from, into])).isEmpty) throw CommandRejected('stale');
  final changes = jsonDecode(row['changes_json'] as String) as Map;
  await s.x('UPDATE people SET merged_into=NULL WHERE id=?', [from]);
  for (final MapEntry(key: table, value: ids) in (changes['moved'] as Map).entries) {
    if (table == 'avatars') {
      await s.x('UPDATE avatars SET owner=? WHERE owner=?', [from, into]);
      continue;
    }
    if (table != 'card_fixes' && table != 'person_fields' && !_owned.containsKey(table)) throw StateError('合并记录里有不认识的表：$table');
    for (final id in (ids as List).cast<String>()) {
      await s.x('UPDATE $table SET person_id=? WHERE id=?', [from, id]);
    }
  }
  for (final r in (changes['relations'] as List).cast<Map>()) {
    await s.x('UPDATE user_relations SET a_person_id=?, b_person_id=? WHERE relation_key=?', [r['a'], r['b'], r['key']]);
  }
  for (final h in (changes['heard'] as List).cast<Map>()) {
    await s.x('UPDATE heard_forms SET times=times-? WHERE person_id=? AND heard=?', [h['times'], into, h['heard']]);
    await s.x('INSERT OR REPLACE INTO heard_forms (person_id, heard, times, last_utc_ms) VALUES (?, ?, ?, ?)', [from, h['heard'], h['times'], s.now]);
  }
  await s.x('DELETE FROM heard_forms WHERE person_id=? AND times<=0', [into]);
  await s.x('UPDATE merge_log SET undone_utc_ms=? WHERE id=?', [s.now, command]);
  return {for (final r in await s.q('SELECT DISTINCT card_id FROM card_people WHERE person_id=?', [into])) r['card_id'] as String};
}

/// 名字一样、或听起来像的两个人（多半是同一个人记了两份）：卡片多的在前，当作留下的那个。用户说过不是的不列。
typedef SamePeople = ({String keep, String keepName, String other, String otherName});
Future<List<SamePeople>> readSamePeople(Store s) async {
  final rows = await s.q('SELECT p.id, p.display_name AS name, (SELECT COUNT(DISTINCT m.card_id) FROM card_people m WHERE m.person_id=p.id) AS n FROM people p '
      'WHERE p.is_self=0 AND p.merged_into IS NULL AND p.archived_utc_ms IS NULL ORDER BY n DESC, p.confirmed_utc_ms');
  final no = await _notSame(s);
  return [
    for (final (i, a) in rows.indexed)
      for (final b in rows.skip(i + 1))
        if (!no.contains(pairKeyOf(a['id'] as String, b['id'] as String)) &&
            (misheardOf(a['name'] as String, b['name'] as String) || misheardOf(b['name'] as String, a['name'] as String) ||
                normalizePersonText(a['name'] as String) == normalizePersonText(b['name'] as String)))
          (keep: a['id'] as String, keepName: a['name'] as String, other: b['id'] as String, otherName: b['name'] as String),
  ];
}
