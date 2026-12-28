// "他 / 她"标注与资料线索的读取（docs/person-views-plan.md §2、§3）：下游（关系证据、全天整理、画像、聊天）给模型的原文加标注；
// 卡片详情页显示每个代词指谁；资料线索对到现在的人，成为人物资料建议（等用户确认）。只用卡片当前版本的标注。
import '../../../infra/src/db/store.dart';
import '../commands/person_profiles.dart' show genderLabel, relationLabel;
import '../domain/pronouns.dart';
import '../network/person_network.dart' show canonicalPeople;
import '../read/current_people.dart';

/// 一个代词的指代：[name] 是现在的名字（新人物确认后换成人物的名字，还没确认就是写法）；[personId] 是现在的人（合并后），还没确认是 null；
/// [mismatch] = 写的字和这个人填的性别对不上（多半是语音输入写错了）；[unsure] = AI 认不清，可以问用户；
/// [nobody] = 指的不是认识的人（AI、博主、泛指）。
typedef CardPronounNote = ({int at, String written, String name, String? personId, bool mismatch, bool unsure, bool nobody, String note});


Future<Map<String, List<CardPronounNote>>> readCardPronouns(Store s, Iterable<String> cardIds) async {
  final ids = cardIds.toSet().toList();
  if (ids.isEmpty) return const {};
  final rows = await s.q(
      'SELECT p.card_id, p.at, p.written, p.person_id, p.name, p.note, c.record_date FROM card_pronouns p '
      'JOIN cards c ON c.id = p.card_id AND c.revision = p.card_revision AND c.deleted_utc_ms IS NULL '
      'WHERE p.card_id IN (${List.filled(ids.length, '?').join(',')}) ORDER BY p.card_id, p.at',
      ids);
  if (rows.isEmpty) return const {};
  final canon = await canonicalPeople(s);
  final people = {
    for (final r in await s.q('SELECT id, display_name FROM people WHERE merged_into IS NULL AND archived_utc_ms IS NULL AND is_self = 0'))
      r['id'] as String: r['display_name'] as String,
  };
  final gender = {
    for (final r in await s.q("SELECT person_id, value FROM person_fields WHERE label=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms", [genderLabel]))
      r['person_id'] as String: r['value'] as String,
  };
  // 新人物（写法）：同一天哪张卡里这个写法已经对到了人，就是那个人
  final fresh = <String, String>{};
  final dates = {for (final r in rows) if ((r['name'] as String).isNotEmpty) r['record_date'] as String};
  if (dates.isNotEmpty) {
    for (final m in await s.q('SELECT c.record_date, m.surface, m.person_id FROM $currentPeopleSql WHERE m.person_id IS NOT NULL '
        'AND c.record_date IN (${List.filled(dates.length, '?').join(',')})', dates.toList())) {
      fresh.putIfAbsent('${m['record_date']}|${m['surface']}', () => canon[m['person_id']] ?? m['person_id'] as String);
    }
  }
  final out = <String, List<CardPronounNote>>{};
  for (final r in rows) {
    final raw = r['person_id'] as String?, name = r['name'] as String;
    final id = raw != null ? canon[raw] ?? raw : fresh['${r['record_date']}|$name'];
    if (raw != null && !people.containsKey(id)) continue; // 人删掉了、归档了
    final shown = id != null && people.containsKey(id) ? people[id]! : switch (name) { pronounNobody => '不是认识的人', pronounUnsure => '不确定是谁', _ => name };
    final written = r['written'] as String;
    (out[r['card_id'] as String] ??= []).add((
      at: r['at'] as int,
      written: written,
      name: shown,
      personId: id != null && people.containsKey(id) ? id : null,
      mismatch: id != null && pronounMismatch(written, gender[id] ?? ''),
      unsure: raw == null && name == pronounUnsure,
      nobody: raw == null && name == pronounNobody,
      note: r['note'] as String,
    ));
  }
  return out;
}

/// 给一批卡片原文加指代标注（[texts]：卡片 id → 当前版本的原文）。没有标注的原样返回。
Future<Map<String, String>> annotatedCardTexts(Store s, Map<String, String> texts) async {
  final refs = await readCardPronouns(s, texts.keys);
  return {
    for (final MapEntry(:key, :value) in texts.entries)
      key: annotatePronouns(value, {for (final p in refs[key] ?? const <CardPronounNote>[]) if (p.at < value.length && value[p.at] == p.written) p.at: p.name}),
  };
}

/// 资料线索 → 人物资料建议（等用户确认，docs/person-views-plan.md §2）：线索在卡片当前版本、写法现在对到了人，这个人还没填这一项、
/// 同一项没有别的待定建议、同一个值没建议过（包括被"不用"的）才建。返回新建几条。在自己的事务里。
Future<int> syncProfileSuggestions(Store s) => s.tx(() async {
      final rows = await s.q('SELECT h.card_id, h.field, h.value, h.quote, m.person_id FROM $currentPeopleSql '
          'JOIN card_person_profile h ON h.card_id = m.card_id AND h.surface = m.surface AND h.card_revision = c.revision '
          'WHERE m.person_id IS NOT NULL ORDER BY c.input_utc_ms, h.ordinal');
      if (rows.isEmpty) return 0;
      final canon = await canonicalPeople(s);
      var n = 0;
      for (final r in rows) {
        final person = canon[r['person_id']] ?? r['person_id'] as String, label = r['field'] == 'gender' ? genderLabel : relationLabel;
        final value = r['value'] as String;
        if ((await s.q('SELECT 1 FROM people WHERE id=? AND is_self=0 AND archived_utc_ms IS NULL AND merged_into IS NULL', [person])).isEmpty) continue;
        if ((await s.q("SELECT 1 FROM person_fields WHERE person_id=? AND label=? AND value<>'' AND revoked_utc_ms IS NULL", [person, label])).isNotEmpty) continue;
        if ((await s.q("SELECT 1 FROM person_field_suggestions WHERE person_id=? AND label=? AND revoked_utc_ms IS NULL AND (value=? OR state='open')",
            [person, label, value])).isNotEmpty) {
          continue;
        }
        await s.x("INSERT INTO person_field_suggestions(id,person_id,label,value,card_id,quote,state,created_utc_ms) VALUES (?,?,?,?,?,?,'open',?)",
            [s.newId(), person, label, value, r['card_id'], r['quote'], s.now]);
        n++;
      }
      return n;
    });

/// 待确认的新人物在所在卡片里的资料线索（确认面板显示，docs/person-views-plan.md §2）：标签（性别 / 关系）、值、原文依据。
Future<List<({String label, String value, String quote})>> readPendingProfileHints(Store s, String pendingId) async {
  final rows = await s.q("SELECT card_id, json_extract(payload_json, '\$.alias') AS alias FROM pending_confirmations WHERE id=?", [pendingId]);
  if (rows.isEmpty || rows.single['alias'] is! String) return const [];
  return [
    for (final r in await s.q('SELECT h.field, h.value, h.quote FROM card_person_profile h JOIN cards c ON c.id = h.card_id AND c.revision = h.card_revision '
        'WHERE h.card_id=? AND h.surface=? ORDER BY h.ordinal', [rows.single['card_id'], rows.single['alias']]))
      (label: r['field'] == 'gender' ? genderLabel : relationLabel, value: r['value'] as String, quote: r['quote'] as String),
  ];
}
