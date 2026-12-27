// 人物档案（docs/person-knowledge-plan.md §1，2026-12-15）：AI 分析人和关系之前先读它。用户确认过的人（P1、P2……）、
// 用户自己填的"和你"的关系、性别、其它资料和标签；用户标的和核对过的人与人关系；用户说过"不是人"的写法。
// 2026-12-19 起不带看法（docs/person-views-plan.md §1：看法是一串评价，帮不了认人，只给画像和聊天）。
// 都是只读参考，AI 不改它们。人很多时只放最近出现过的 [archiveMaxPeople] 个（[readArchive] 的 include 里的人一定放）。
import '../../../infra/src/db/store.dart';
import '../domain/belief_votes.dart';
import '../domain/sounds_like.dart';
import '../read/current_people.dart';

const archiveMaxPeople = 300;

class ArchivePerson {
  ArchivePerson({required this.id, required this.key, required this.name});
  final String id, key, name;
  final aliases = <String>[], toMe = <String>[], fields = <String>[], tags = <String>[];
  String gender = '', metOn = '', note = '';

  /// 只有认人这一步用（[readHearingArchive]）：在哪些圈子里、以前被语音听成过什么。不进 [describe]，免得别的任务因为它们变了重跑。
  final circles = <String>[], heard = <String>[];

  /// 不带编号的一行：名字｜也叫：…｜和你：…｜性别：…｜认识于：…｜备注：…｜资料…｜你的标签：…（按对核对的输入与指纹用它）
  String get describe => [
        name,
        if (aliases.isNotEmpty) '也叫：${aliases.join('、')}',
        if (toMe.isNotEmpty) '和你：${toMe.join('、')}',
        if (gender.isNotEmpty) '性别：$gender',
        if (metOn.isNotEmpty) '认识于：$metOn',
        if (note.isNotEmpty) '备注：$note',
        if (fields.isNotEmpty) fields.join('；'),
        if (tags.isNotEmpty) '你的标签：${tags.join('、')}',
      ].join('｜');

  /// 档案里的一行：P1 名字｜……
  String get line => '$key $describe';
}

class PersonArchive {
  PersonArchive(this.people, this.userPairs, this.beliefs, this.rejected, this.selfId);
  final List<ArchivePerson> people;
  final Map<String, List<UserPairRelation>> userPairs; // 用户标的人与人关系：[pairKeyOf] → 这对人的关系
  final List<String> beliefs; // 核对过的人与人关系，一行一条（用编号指人）
  final List<String> rejected;
  final String? selfId; // "我"的人物 id（没有就为空）
  late final byKey = {for (final p in people) p.key: p};
  late final byId = {for (final p in people) p.id: p};

  /// 整份档案（放进模型输入的开头）。
  String get text => _text((p) => p.line);

  /// 认人用的：每个人后面多了圈子和听错过的写法。
  String get hearingText => _text((p) => [p.line, if (p.circles.isNotEmpty) '圈子：${p.circles.join('、')}', if (p.heard.isNotEmpty) '听错过：${p.heard.join('、')}'].join('｜'));

  String _text(String Function(ArchivePerson) line) {
    final known = [for (final r in userPairs.values) for (final u in r) '${u.text((id) => byId[id]!.key)}（你标的）', for (final b in beliefs) '$b（核对过的）'];
    return [
      '人物档案（用户确认过的人；"和你"等资料是用户自己填的，只作参考）：',
      if (people.isEmpty) '（还没有）',
      for (final p in people) line(p),
      '已知的人与人关系：${known.isEmpty ? '无' : ''}',
      for (final r in known) '- $r',
      '用户说过"不是人"的写法：${rejected.isEmpty ? '无' : rejected.join('、')}',
    ].join('\n');
  }
}

/// 用户标的一条人与人关系：有向时 [name] 是 a 一端的身份（"a 是 b 的老师"）。
typedef UserPairRelation = ({String a, String b, String name, bool directed});

extension UserPairText on UserPairRelation {
  String text(String Function(String id) who) => directed ? '${who(a)} 是 ${who(b)} 的$name' : '${who(a)} 与 ${who(b)}：$name';
}

/// 一对人的键：两人 id 按序以 | 连接（relation_beliefs.pair_key 同样）。
String pairKeyOf(String x, String y) => x.compareTo(y) < 0 ? '$x|$y' : '$y|$x';

String _relationName(String kind, bool directed) => switch (kind) {
      'family' => '家人',
      'partner' => '伴侣',
      'friend' => '朋友',
      'classmate' => '同学',
      'colleague' => '同事',
      'acquaintance' => '认识',
      'teacher_student' => directed ? '老师' : '师生',
      'superior_subordinate' => directed ? '上级' : '上下级',
      _ => '有关系',
    };

/// 用户标的关系（user_relations 一行）的说法：有向的是 a 一端的身份（"老师"），period=past 加"以前的"。
String userRelationName(Row r) {
  final l = (r['label'] as String?)?.trim();
  final n = l != null && l.isNotEmpty ? l : _relationName(r['kind'] as String, r['directed'] == 1);
  return r['period'] == 'past' ? '以前的$n' : n;
}

/// "我"的人物 id；没有就建一个（显示名"我"，不进人物列表与搜索）。在调用方的事务里。
Future<String> ensureSelfPerson(Store s) async {
  final rows = await s.q('SELECT id FROM people WHERE is_self=1');
  if (rows.isNotEmpty) return rows.single['id'] as String;
  final id = s.newId();
  await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES (?, '我', 0, 1, ?)", [id, s.now]);
  return id;
}

/// 读人物档案。[include] 里的人（合并后的 id）一定放进来，其余按最近出现排、补到 [archiveMaxPeople] 个；编号按确认先后。
Future<PersonArchive> readArchive(Store s, {Set<String> include = const {}}) async {
  final last = {
    for (final r in await s.q('SELECT m.person_id, MAX(c.record_date) AS d FROM $currentPeopleSql WHERE m.person_id IS NOT NULL GROUP BY m.person_id'))
      r['person_id'] as String: r['d'] as String,
  };
  final rows = await s.q('SELECT id, display_name, confirmed_utc_ms, met_on, note FROM people WHERE is_self = 0 AND merged_into IS NULL AND archived_utc_ms IS NULL');
  rows.sort((x, y) {
    final i = include.contains(x['id']), j = include.contains(y['id']);
    if (i != j) return i ? -1 : 1;
    final a = last[x['id']] ?? '', b = last[y['id']] ?? '';
    return a != b ? b.compareTo(a) : (x['confirmed_utc_ms'] as int).compareTo(y['confirmed_utc_ms'] as int);
  });
  final forced = rows.where((r) => include.contains(r['id'])).length;
  final chosen = rows.take(forced > archiveMaxPeople ? forced : archiveMaxPeople).toList()
    ..sort((x, y) {
      final c = (x['confirmed_utc_ms'] as int).compareTo(y['confirmed_utc_ms'] as int);
      return c != 0 ? c : (x['id'] as String).compareTo(y['id'] as String);
    });
  final people = [
    for (final (i, r) in chosen.indexed)
      ArchivePerson(id: r['id'] as String, key: 'P${i + 1}', name: r['display_name'] as String)
        ..metOn = (r['met_on'] as String? ?? '').trim()
        ..note = (r['note'] as String? ?? '').trim(),
  ];
  final byId = {for (final p in people) p.id: p};
  if (people.isNotEmpty) {
    final ph = List.filled(people.length, '?').join(','), ids = [for (final p in people) p.id];
    for (final r in await s.q("SELECT person_id, alias FROM person_aliases WHERE revoked_utc_ms IS NULL AND scope = 'global' AND person_id IN ($ph) "
        'ORDER BY created_utc_ms, id', ids)) {
      final p = byId[r['person_id']]!, a = r['alias'] as String;
      if (a != p.name && !p.aliases.contains(a)) p.aliases.add(a);
    }
    for (final r in await s.q('SELECT person_id, label, value FROM person_fields WHERE revoked_utc_ms IS NULL AND person_id IN ($ph) '
        'ORDER BY position, created_utc_ms, id', ids)) {
      final p = byId[r['person_id']]!, label = (r['label'] as String).trim(), value = (r['value'] as String).trim();
      if (value.isEmpty) continue;
      if (label == '关系') {
        p.toMe.add(value);
      } else if (label == '性别') {
        p.gender = value;
      } else {
        p.fields.add('$label：$value');
      }
    }
    for (final r in await s.q('SELECT person_id, tag FROM person_tags WHERE revoked_utc_ms IS NULL AND person_id IN ($ph) ORDER BY created_utc_ms, id', ids)) {
      byId[r['person_id']]!.tags.add(r['tag'] as String);
    }
  }
  final selfId = (await s.q('SELECT id FROM people WHERE is_self = 1')).firstOrNull?['id'] as String?;
  // 用户标的关系：和"我"的进"和你"，人与人之间的按对记下
  final userPairs = <String, List<UserPairRelation>>{};
  for (final r in await s.q("SELECT a_person_id, b_person_id, kind, directed, period, label FROM user_relations WHERE state = 'active' ORDER BY created_utc_ms")) {
    final a = r['a_person_id'] as String, b = r['b_person_id'] as String, n = userRelationName(r), directed = r['directed'] == 1;
    if (a == selfId || b == selfId) {
      final other = byId[a == selfId ? b : a];
      if (other != null) other.toMe.add(directed && other.id == b ? '你是 TA 的$n' : n); // 对方是 a："老师"就是 TA 的身份
    } else if (byId[a] != null && byId[b] != null) {
      userPairs.putIfAbsent(pairKeyOf(a, b), () => []).add((a: a, b: b, name: n, directed: directed));
    }
  }
  final beliefs = [
    for (final r in await s.q("SELECT a_person_id, b_person_id, label, votes_json FROM relation_beliefs WHERE confidence <> 'low' AND category <> 'none' "
        'ORDER BY pair_key'))
      if (readVotes(r['votes_json'] as String).settled)
      if (byId[r['a_person_id']] case final a?)
        if (byId[r['b_person_id']] case final b?) '${a.key} 与 ${b.key}：${r['label']}',
  ];
  final rejected = [
    for (final r in await s.q("SELECT rule_key FROM rejection_rules WHERE kind = 'not_a_person' AND revoked_utc_ms IS NULL ORDER BY rejected_utc_ms"))
      r['rule_key'] as String,
  ];
  return PersonArchive(people, userPairs, beliefs, rejected, selfId);
}

/// 认人和校对名字用的档案（docs/autobiography-plan.md §7.1 A2）：在 [readArchive] 上加圈子和"听错过"。以前点"是已有的人"时，听错的写法被记成了别名；
/// 这样的（确认时记下的、听着像 TA 的名字或你填的别名）从"也叫"挪到"听错过"，AI 才知道要改，而不是当成 TA 的另一个名字。
Future<PersonArchive> readHearingArchive(Store s) async {
  final a = await readArchive(s);
  for (final r in await s.q('SELECT person_id, heard FROM heard_forms ORDER BY times DESC, last_utc_ms DESC')) {
    final p = a.byId[r['person_id']];
    if (p != null && p.heard.length < 6) p.heard.add(r['heard'] as String);
  }
  final confirmed = <String, Set<String>>{};
  for (final r in await s.q("SELECT person_id, alias FROM person_aliases WHERE revoked_utc_ms IS NULL AND scope='global' AND source='confirm'")) {
    (confirmed[r['person_id'] as String] ??= {}).add(r['alias'] as String);
  }
  for (final p in a.people) {
    final maybe = confirmed[p.id] ?? const <String>{}, real = [p.name, for (final n in p.aliases) if (!maybe.contains(n)) n];
    final wrong = [for (final n in p.aliases) if (maybe.contains(n) && real.any((r) => misheardOf(n, r))) n];
    p.aliases.removeWhere(wrong.contains);
    p.heard.addAll(wrong.where((n) => !p.heard.contains(n)));
  }
  for (final r in await s.q('SELECT m.person_id, g.name FROM person_group_members m JOIN person_groups g ON g.id = m.group_id '
      'WHERE m.revoked_utc_ms IS NULL AND g.revoked_utc_ms IS NULL ORDER BY g.created_utc_ms, g.id')) {
    a.byId[r['person_id']]?.circles.add(r['name'] as String);
  }
  return a;
}
