// 圈子（docs/autobiography-plan.md §7.2 N3）= 用户的分组。bond 是成员之间互相叫什么（室友、同事、家人），空 = 不推：
// 同一个圈子又有 bond 的两个人自动有关系，由代码推，不调用模型。
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../commands/person_profiles.dart' show relationLabel;

typedef Circle = ({String id, String name, String bond, Set<String> members});

/// 现在的圈子和里面的人（没归档、没合并进别人的），按用户排的次序。
Future<List<Circle>> readCircles(Store s) async {
  final members = <String, Set<String>>{};
  for (final r in await s.q('SELECT m.group_id, m.person_id FROM person_group_members m JOIN people p ON p.id = m.person_id '
      'WHERE m.revoked_utc_ms IS NULL AND p.archived_utc_ms IS NULL AND p.merged_into IS NULL AND p.is_self = 0 ORDER BY m.position, m.created_utc_ms, m.id')) {
    (members[r['group_id'] as String] ??= {}).add(r['person_id'] as String);
  }
  return [
    for (final r in await s.q('SELECT id, name, bond FROM person_groups WHERE revoked_utc_ms IS NULL ORDER BY position, name, created_utc_ms, id'))
      (id: r['id'] as String, name: r['name'] as String, bond: r['bond'] as String, members: members[r['id']] ?? const <String>{}),
  ];
}

/// 一份分好的圈子，还没建（第一次打开关系网时给用户过目）。
typedef CircleDraft = ({String name, String bond, List<String> members});

// 你填的"和你的关系"→ 哪个圈子、成员互相叫什么。从上往下，先对上哪个算哪个（师弟师妹要在弟弟妹妹前面，大学室友算室友）。
final _kinds = [
  (name: '实验室', bond: '同门', words: RegExp('同门|师[兄姐弟妹]|导师|实验室|课题组')),
  (name: '室友', bond: '室友', words: RegExp('室友|舍友|合租')),
  (name: '家里', bond: '家人', words: RegExp('爸|妈|父亲|母亲|爷爷|奶奶|[外姥][公婆爷]|姥姥|哥哥|姐姐|弟弟|妹妹|[表堂][哥姐弟妹]|舅|小姨|大姨|姨父|姑|叔叔|伯|婶|嫂|姐夫|妹夫|'
      '老公|老婆|丈夫|妻子|儿子|女儿|侄|外甥|家人|亲戚')),
  (name: '单位', bond: '同事', words: RegExp('同事|上级|上司|下属|领导|主管|老板|主编|经理')),
  (name: '高中同学', bond: '高中同学', words: RegExp('高中同学|高中同桌')),
  (name: '大学同学', bond: '大学同学', words: RegExp('大学同学|本科同学')),
];

/// 写的是和别人的关系："对象（苏雨）的导师""女朋友的室友"。
final _others = RegExp('(?:对象|女朋友|男朋友|女友|男友|老婆|老公|妻子|丈夫|朋友|同学|同事|室友|舍友|同门|师[兄姐弟妹]|[爸妈哥姐弟妹])\\s*(?:[（(][^）)]*[）)])?\\s*的.');

/// 分好的圈子，用户点了"不用"：以后不再给。
const circleDraftsOffSetting = 'circle_drafts_off';

/// 按"和你的关系"把人分好；一个圈子至少两个人才列。已有的圈子不动，同名的不重复给。已经在圈子里、但那个圈子没写"互相是什么"的
/// （一个学校放了所有人），照样分：不然他们之间一条线都推不出来。"对象的导师"说的是别人的关系，不算。
Future<List<CircleDraft>> suggestCircles(Store s) async {
  if (await readSetting(s, circleDraftsOffSetting) == '1') return const [];
  final circles = await readCircles(s), placed = {for (final c in circles) if (c.bond.isNotEmpty) ...c.members}, names = {for (final c in circles) c.name};
  final found = <String, List<String>>{};
  for (final r in await s.q('SELECT f.person_id, f.value FROM person_fields f JOIN people p ON p.id = f.person_id AND p.archived_utc_ms IS NULL '
      'AND p.merged_into IS NULL AND p.is_self = 0 WHERE f.label = ? AND f.revoked_utc_ms IS NULL ORDER BY p.confirmed_utc_ms, p.id, f.position, f.created_utc_ms', [relationLabel])) {
    final id = r['person_id'] as String, value = (r['value'] as String).trim();
    final k = placed.contains(id) || _others.hasMatch(value) ? null : _kinds.where((k) => k.words.hasMatch(value)).firstOrNull;
    if (k != null && !(found[k.name] ??= []).contains(id)) found[k.name]!.add(id); // 又是同门又是对象：两边都算
  }
  return [
    for (final k in _kinds)
      if (!names.contains(k.name))
        if (found[k.name] case final m? when m.length > 1) (name: k.name, bond: k.bond, members: m),
  ];
}
