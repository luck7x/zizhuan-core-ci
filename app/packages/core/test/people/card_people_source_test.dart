// 认人来源的读写、认人状态（docs/extraction-retire-plan.md §3.2、§4）：来源逐项读回；要不要认与显示什么分开；
// 代际、发布、失败封顶、服务失败、恢复复用。全部虚构。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';
import 'package:zizhuan_core/people/src/projection/person_input.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late String card;
  const text = '上午和小郝开会。下午若溪来找我。';
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 30, 4).millisecondsSinceEpoch);
    s = assembledStore(db, clock, newId: sequentialIds('src'));
    card = await cardCommands(s).writeCard(text);
    await s.x('DELETE FROM card_people_state'); // 写卡时自动登记的先清掉，各测试自己登记
  });
  tearDown(() => db.close());

  CardPeopleContent whole(List<String> names) => (
        input: CardPersonInput(
          segmentTexts: const [text],
          refs: [for (final n in names) PersonRef('r-$n', n, '')],
          occurrences: [for (final n in names) PersonOccurrence.mention('r-$n', 0, 'participant', [(text.indexOf(n), text.indexOf(n) + n.length)])],
        ),
        evidenceKeys: ['card:$card'],
        segments: [(0, text.length)],
      );
  Future<Row> state() async => (await cardPeopleState(s, card))!;
  Future<bool> matches(String sql) async =>
      (await s.q('SELECT 1 FROM cards c JOIN card_people_state st ON st.card_id=c.id WHERE c.id=? AND $sql', [card])).isNotEmpty;
  Future<String> publish({int revision = 1, int? generation, List<String> names = const ['小郝']}) async {
    final g = generation ?? (await state())['generation'] as int;
    return s.tx(() => publishCardPeople(s, card, source: whole(names), revision: revision, generation: g, from: 'day_people'));
  }

  group('来源', () {
    test('写入后逐项读回：声明（含没出现过的、重复的）与出现（含 fact、空位置、越界的段）都保持原顺序；再写整卡替换', () async {
      final source = (
        input: CardPersonInput(segmentTexts: [text.substring(0, 8), text.substring(8)], refs: const [
          PersonRef('p2', '若溪', '室友'), PersonRef('p1', '小郝', ''), PersonRef('p9', '没出现', ''), PersonRef('p1', '小郝', '同事'),
        ], occurrences: const [
          PersonOccurrence.mention('p1', 0, 'participant', [(3, 5)]),
          PersonOccurrence.fact('p2', 1),
          PersonOccurrence.mention('p2', 1, 'mentioned', []),
          PersonOccurrence.fact('p7', 5),
        ]),
        evidenceKeys: const ['e1', 'e2'],
        segments: [(0, 8), (8, text.length)],
      );
      await s.tx(() => writeCardPeopleContent(s, card, source));
      final back = (await readCardPeopleContent(s, card, text))!;
      Object show(CardPeopleContent x) => [
            x.input.segmentTexts, x.evidenceKeys, x.segments,
            [for (final r in x.input.refs) (r.ref, r.surface, r.descriptor)],
            [for (final o in x.input.occurrences) (o.ref, o.origin, o.segment, o.role, '${o.spans}')],
          ];
      expect(show(back), show(source));

      await s.tx(() => writeCardPeopleContent(s, card, whole(['若溪'])));
      expect(show((await readCardPeopleContent(s, card, text))!), show(whole(['若溪'])));
    });

    test('没认过返回 null；段与证据标识个数不一致时拒绝，不留下半份', () async {
      expect(await readCardPeopleContent(s, card, text), isNull);
      await s.tx(() => writeCardPeopleContent(s, card, whole(['小郝'])));
      final bad = (input: whole(['若溪']).input, evidenceKeys: const <String>[], segments: [(0, text.length)]);
      await expectLater(s.tx(() => writeCardPeopleContent(s, card, bad)), throwsArgumentError);
      expect((await readCardPeopleContent(s, card, text))!.input.refs.single.surface, '小郝');
    });

    test('彻底删除卡片时一起删掉', () async {
      await s.tx(() => requestCardPeople(s, card));
      await publish();
      await db.customStatement('DELETE FROM cards WHERE id=?', [card]);
      for (final t in ['card_people_state', 'card_person_refs', 'card_person_occurrences', 'card_person_segments']) {
        expect(await s.q('SELECT 1 FROM $t'), isEmpty, reason: t);
      }
    });
  });

  group('要不要认', () {
    test('新卡要认；发布后不要；同一版本重新认人又要认，旧观察照常留着，新结果换掉它', () async {
      await s.tx(() => requestCardPeople(s, card));
      expect([(await state())['generation'], await matches(peopleWantedSql)], [1, true]);
      final first = await publish();
      expect([await matches(peopleWantedSql), (await state())['card_revision']], [false, 1]);

      clock.ms += 5;
      await s.tx(() => requestCardPeople(s, card, urgent: true));
      final again = await state();
      expect([again['generation'], again['observation_id'], again['requested_utc_ms'], await matches(peopleWantedSql)], [2, first, 0, true]);
      final second = await publish(names: ['若溪']);
      expect(second, isNot(first));
      expect((await readCardPeopleContent(s, card, text))!.input.refs.single.surface, '若溪');
      expect(await matches(peopleWantedSql), isFalse);
    });

    test('旧代际的结果不能发布，整笔回滚', () async {
      await s.tx(() => requestCardPeople(s, card));
      await publish();
      await s.tx(() => requestCardPeople(s, card));
      final before = await state();
      await expectLater(publish(generation: 1, names: ['若溪']), throwsStateError);
      expect(await state(), before);
      expect((await readCardPeopleContent(s, card, text))!.input.refs.single.surface, '小郝');
    });

    test('用户暂停和恢复都换代际；暂停、在回收站的都不认', () async {
      await s.tx(() => requestCardPeople(s, card, paused: true));
      expect([(await state())['paused'], await matches(peopleWantedSql)], [1, false]);
      await s.tx(() => requestCardPeople(s, card)); // 改正文等：不改变暂停
      expect([(await state())['paused'], (await state())['generation'], await matches(peopleWantedSql)], [1, 2, false]);
      await s.tx(() => requestCardPeople(s, card, urgent: true, paused: false));
      expect([(await state())['paused'], (await state())['generation'], await matches(peopleWantedSql)], [0, 3, true]);
      await cardCommands(s).deleteCard(card);
      expect(await matches(peopleWantedSql), isFalse);
    });

    test('来源只在观察就是当前版本、卡片没删时有效；带上版本、标识、请求的代际，以及是不是整卡一段', () async {
      Future<CardPeopleSource?> current() async => currentCardPeople(s, (await s.q('SELECT * FROM cards WHERE id=?', [card])).single);
      expect(await current(), isNull);
      await s.tx(() => requestCardPeople(s, card));
      expect(await current(), isNull, reason: '还没认过');
      final first = await publish();
      expect(((await current())!.version, (await current())!.wholeCard), ((revision: 1, observationId: first, generation: 1), true));
      await s.tx(() => requestCardPeople(s, card));
      expect((await current())!.version, (revision: 1, observationId: first, generation: 2), reason: '重新认人时旧观察仍有效，但打开着的面板不能再提交');
      await s.x("UPDATE card_people_state SET source='legacy'");
      expect((await current())!.wholeCard, isFalse);
      await cardCommands(s).deleteCard(card);
      expect(await current(), isNull);
      await cardCommands(s).restoreCard(card);
      expect(await current(), isNotNull);
      await cardCommands(s).editCard(card, '$text改了', expectedRevision: 1);
      expect(await current(), isNull, reason: '改过正文立即失效');
    });
  });

  group('失败', () {
    Future<void> fail() async => s.tx(() async => failCardPeople(s, card, generation: (await state())['generation'] as int, error: 'missing'));

    test('同一代际满 3 次封顶；代际一变就作废、从头计；发布成功清零', () async {
      await s.tx(() => requestCardPeople(s, card));
      await fail();
      await fail();
      expect([(await state())['failures'], await matches(peopleGivenUpSql)], [2, false]);
      await fail();
      expect([(await state())['failures'], await matches(peopleGivenUpSql), await matches(peopleWantedSql)], [3, true, true]);

      await s.tx(() => requestCardPeople(s, card, urgent: true));
      expect(await matches(peopleGivenUpSql), isFalse);
      await fail();
      expect([(await state())['failures'], (await state())['failed_generation']], [1, 2]);
      await publish();
      final done = await state();
      expect([done['failures'], done['failed_generation'], done['last_error']], [0, null, null]);
    });

    test('旧代际晚到的失败不记', () async {
      await s.tx(() => requestCardPeople(s, card));
      await s.tx(() => requestCardPeople(s, card));
      await s.tx(() => failCardPeople(s, card, generation: 1, error: 'missing'));
      await s.tx(() => failCardPeopleService(s, card, generation: 1, error: 'timeout'));
      final st = await state();
      expect([st['failures'], st['service_failed'], st['failed_generation']], [0, 0, null]);
    });

    test('服务失败不算认人失败次数；服务恢复只清这个标记；换代际后旧标记也不带过来', () async {
      await s.tx(() => requestCardPeople(s, card));
      await fail();
      await s.tx(() => failCardPeopleService(s, card, generation: 1, error: 'timeout'));
      expect([(await state())['failures'], (await state())['service_failed'], await matches(peopleGivenUpSql)], [1, 1, true]);
      await s.tx(() => clearServiceFailures(s));
      expect([(await state())['failures'], await matches(peopleGivenUpSql)], [1, false]);

      await s.tx(() => failCardPeopleService(s, card, generation: 1, error: 'timeout'));
      await s.tx(() => requestCardPeople(s, card));
      expect(await matches(peopleGivenUpSql), isFalse);
      await fail();
      expect([(await state())['failures'], (await state())['service_failed']], [1, 0], reason: '上个代际的服务失败不带过来');
    });
  });
}
