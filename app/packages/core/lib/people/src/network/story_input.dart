// 每一对人写一次来龙去脉（docs/autobiography-plan.md §7.2 N2）的输入与输出校验。一对人 = 合并后的两个别人（都还在、没归档）；
// 条目 = 日记里记下的、他们之间没被划掉、卡片还在的全部 notes。输入：两人的名字、和"我"的关系、性别、圈子；同在哪个圈子、用户标的说法、
// 上一次写的说法；全部条目。指纹不含"上一次写的说法"（不然写完一次就又变了）。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../domain/model_refs.dart';
import '../knowledge/archive.dart';
import 'circles.dart';
import 'person_network.dart' show canonicalPeople;

class StoryInput {
  StoryInput(this.pairKey, this.people, this.known, this.items, this.notes)
      : hash = contentHash(jsonEncode([pairStoryPromptVersion, ...people, ...known, ...items, ...notes.values]));
  final String pairKey, hash;
  final List<String> people, known, items; // 两个人；已经知道的；条目
  final Map<String, String> notes; // 编号 b1、b2…… → notes.id
  String get a => pairKey.split('|').first;
  String get b => pairKey.split('|').last;

  /// 给模型的输入。[last]：上一次写的说法（没写过为空）。
  String message({String last = ''}) {
    final k = [...known, if (last.isNotEmpty) '- 上一次写的说法：$last'];
    return ['两个人：', ...people, '已经知道的：${k.isEmpty ? '无' : ''}', ...k, '条目：', ...items].join('\n');
  }
}

/// 现在所有有记录的一对人的输入（[only]：只要这一对）。
Future<Map<String, StoryInput>> readStoryInputs(Store s, {String? only}) async {
  final canon = await canonicalPeople(s);
  final live = {for (final r in await s.q('SELECT id FROM people WHERE merged_into IS NULL AND is_self = 0 AND archived_utc_ms IS NULL')) r['id'] as String};
  final pairs = <String, List<Row>>{};
  for (final r in await s.q("SELECT n.*, c.record_date FROM notes n JOIN cards c ON c.id = n.card_id AND c.deleted_utc_ms IS NULL "
      "WHERE n.about = 'pair' AND n.revoked_utc_ms IS NULL ORDER BY c.record_date, c.input_utc_ms, n.rowid")) {
    final a = canon[r['a_person_id']] ?? r['a_person_id'] as String, b = canon[r['b_person_id']] ?? r['b_person_id'] as String;
    if (a == b || !live.contains(a) || !live.contains(b)) continue;
    final key = pairKeyOf(a, b);
    if (only == null || key == only) pairs.putIfAbsent(key, () => []).add(r);
  }
  if (pairs.isEmpty) return const {};
  final archive = await readArchive(s, include: {for (final k in pairs.keys) ...k.split('|')});
  await addCircles(s, archive);
  final circles = await readCircles(s);
  String person(ArchivePerson p) => '- ${[
        p.name,
        if (p.toMe.isNotEmpty) '和"我"：${p.toMe.join('、')}',
        if (p.gender.isNotEmpty) p.gender,
        if (p.circles.isNotEmpty) '圈子：${p.circles.join('、')}',
      ].join('｜')}';
  return {
    for (final MapEntry(key: pair, value: rows) in pairs.entries)
      pair: StoryInput(
        pair,
        [for (final id in pair.split('|')) person(archive.byId[id]!)],
        [
          for (final c in circles)
            if (pair.split('|').every(c.members.contains)) '- 两人同在圈子「${c.name}」${c.bond.isEmpty ? '' : '，那里的人互相是：${c.bond}'}',
          for (final u in archive.userPairs[pair] ?? const <UserPairRelation>[]) '- "我"标的说法：${u.text((id) => archive.byId[id]!.name)}',
        ],
        [
          for (final (i, r) in rows.indexed)
            '[b${i + 1}] ${r['record_date']} ${r['text']}${(r['label'] as String).isEmpty ? '' : '（关系：${r['label']}）'}｜原话：「${r['quote']}」',
        ],
        {for (final (i, r) in rows.indexed) 'b${i + 1}': r['id'] as String},
      ),
  };
}

/// 写好的一段（依据的编号已换成 notes.id）。[label] 空 = 看不出关系，不画。
typedef PairStory = ({String label, String how, String now, String tone, String story, List<String> notes});

const maxPairLabel = 12;
const _how = {'said', 'event', 'sense'}, _tones = {'good', 'mixed', 'bad', 'plain'};
final _codes = RegExp(r'\s*[（(\[【]?\s*(?<![A-Za-z0-9])b\d{1,3}(?:\s*[、,，]\s*b\d{1,3})*(?![A-Za-z0-9])\s*[）)\]】]?');

/// 说法缺了、太长，来龙去脉没写，依据一条都对不上：返回错误要返修。正文里的条目编号去掉。
({PairStory? story, List<String> structural}) checkStory(Object? raw, StoryInput input) {
  if (raw is! Map) return (story: null, structural: const ['顶层应是一个对象 {"label": ...}']);
  String text(Object? x) => x is String ? withoutRefs(x.replaceAll(_codes, '')) : '';
  final label = text(raw['label']), story = text(raw['story']);
  final ids = {for (final k in raw['ids'] is List ? raw['ids'] as List : const []) ?input.notes[refOf(k, prefix: 'b')]}.toList();
  final errors = [
    if (raw['label'] is! String) 'label 要写（看不出关系就写空字符串）',
    if (label.length > maxPairLabel) 'label 太长，2 到 8 个字',
    if (!_how.contains(raw['how'])) 'how 不是 said / event / sense',
    if (!_tones.contains(raw['tone'])) 'tone 不是 good / mixed / bad / plain',
    if (label.isNotEmpty && story.isEmpty) 'story 不能为空',
    if (label.isNotEmpty && ids.isEmpty) 'ids 里没有一个是输入里的条目编号',
  ];
  if (errors.isNotEmpty) return (story: null, structural: errors);
  final now = text(raw['now']);
  return (
    story: (label: label, how: raw['how'] as String, now: now.length > 16 ? '' : now, tone: raw['tone'] as String, story: story, notes: ids),
    structural: const [],
  );
}
