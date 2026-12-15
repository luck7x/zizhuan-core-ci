// 测试造认人结果：沿用抽取输出的写法（段、人、每段的提及），直接发布成认人来源并重建，不经过模型和任务。
// 只有一段时按"按天认人"的整卡来源发布；多段时按升级来的老卡（legacy）发布，两种来源的行为都能测到。全部虚构。
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/db/card_people_source_migration.dart' show frozenCardInput;
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;
import 'package:zizhuan_core/people/src/projection/card_people_rebuild.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';
import 'package:zizhuan_core/people/src/projection/person_input.dart';

/// [hint]：模型对到的档案里的人（认人 v3 的 known），空 = 没有。
Map person(String ref, String surface, [String descriptor = '', String hint = '']) =>
    {'ref': ref, 'surface': surface, 'descriptor': descriptor, if (hint.isNotEmpty) 'hint': hint};
Map mention(String ref, [String role = 'mentioned']) => {'person': ref, 'role': role};

/// 按"。"分段，每段一组提及（没写位置的按称呼在段里找）。
Map extraction(String text, List<Map> people, List<List<Map>> mentions) {
  final segments = [for (final m in RegExp(r'[^。]*。|[^。]+$').allMatches(text)) m[0]!];
  if (segments.length != mentions.length) throw ArgumentError('有 ${segments.length} 段，却给了 ${mentions.length} 组提及');
  return {
    'segments': [for (final t in segments) {'text': t}],
    'people': people,
    'milestones': <Map>[],
    'relations': <Map>[],
    'events': [for (final (i, m) in mentions.indexed) {'segment': i, 'mentions': m}],
  };
}

/// 抽取输出 → 来源内容。单段的证据标识与按天认人相同，多段的每段一个。
CardPeopleContent contentOf(String cardId, String text, Map raw) {
  final x = frozenCardInput(text, raw, const {}, null), whole = x.segments.length == 1;
  final hints = {for (final p in (raw['people'] as List).cast<Map>()) p['ref']: p['hint'] as String? ?? ''};
  return (
    input: CardPersonInput(
      segmentTexts: [for (final a in x.segments) text.substring(a.$1, a.$2)],
      refs: [for (final r in x.refs) PersonRef(r.ref, r.surface, r.descriptor, hints[r.ref] ?? '')],
      occurrences: [
        for (final o in x.occurrences)
          o.origin == 'fact' ? PersonOccurrence.fact(o.ref, o.segment) : PersonOccurrence.mention(o.ref, o.segment, o.role!, o.spans),
      ],
    ),
    evidenceKeys: whole ? ['card:$cardId'] : [for (var i = 0; i < x.segments.length; i++) '$cardId:$i'],
    segments: x.segments,
  );
}

/// 按卡片当前的版本和代际发布一次认人结果，并在同一事务里重建。返回观察标识。
Future<String> publishSource(Store s, String cardId, Map raw) => s.tx(() async {
      final card = (await s.q('SELECT content, revision FROM cards WHERE id=?', [cardId])).single;
      final content = contentOf(cardId, card['content'] as String, raw);
      final observation = await publishCardPeople(s, cardId,
          source: content,
          revision: card['revision'] as int,
          generation: (await cardPeopleState(s, cardId))!['generation'] as int,
          from: content.segments.length == 1 ? 'day_people' : 'legacy');
      await rebuildCardPeople(s, cardId);
      return observation;
    });

/// 手动重新认人，得到 [raw]。
Future<String> republishSource(Store s, String cardId, Map raw) async {
  await recognizeCardPeople(s, cardId);
  return publishSource(s, cardId, raw);
}

/// 命令要核对的版本、观察标识与代际（打开面板时看到的）。
Future<PeopleVersion> versionOf(Store s, String cardId) async =>
    (await currentCardPeople(s, (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single))!.version;

/// 各段的证据标识，按段序。
Future<List<String>> segmentKeys(Store s, String cardId) async => [
      for (final r in await s.q('SELECT evidence_key FROM card_person_segments WHERE card_id=? ORDER BY segment', [cardId])) r['evidence_key'] as String,
    ];

/// 直接写人物结果行的测试用：把这张卡标成"这个版本已认过"（观察标识 obs）。结果行的 observation_id 也要写 obs，才算当前有效。
Future<void> markObserved(Store s, String cardId, {int revision = 1}) => s.x(
    "INSERT INTO card_people_state (card_id, card_revision, observation_id, observed_generation, source) VALUES (?, ?, 'obs', 1, 'day_people') "
    "ON CONFLICT(card_id) DO UPDATE SET card_revision=excluded.card_revision, observation_id='obs', observed_generation=generation, source='day_people'",
    [cardId, revision]);
