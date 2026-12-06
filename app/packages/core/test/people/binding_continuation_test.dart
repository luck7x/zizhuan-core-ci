// 整卡一段的来源上：绑定延续（docs/extraction-retire-plan.md §3.5）与只针对一段的旧纠正（§7）；逐卡识别不受影响。全部虚构。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/domain/identity.dart';
import 'package:zizhuan_core/people/src/projection/card_people_source.dart';
import 'package:zizhuan_core/people/src/projection/people.dart';
import 'package:zizhuan_core/people/src/projection/person_input.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late String card;
  var time = 0;
  const text = '早上小郝来了。晚上小郝和若溪吃饭，小郝买单。'; // 小郝：2-4、9-11、17-19；若溪：12-14
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 30, 4).millisecondsSinceEpoch), newId: sequentialIds('bind'));
    card = await cardCommands(s).writeCard(text, autoAnalyze: false);
    for (final p in ['a', 'b', 'c']) {
      await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES (?, ?, 1, 0, 1)", [p, '人物$p']);
    }
  });
  tearDown(() => db.close());

  List<(int, int)> spansOf(String name) => [for (final m in name.allMatches(text)) (m.start, m.end)];
  // 这次认出的人：（称呼, 说明[, 位置]）
  CardPersonInput input(List<(String, String, List<(int, int)>?)> people) => CardPersonInput(
        segmentTexts: const [text],
        refs: [for (final (i, p) in people.indexed) PersonRef('p$i', p.$1, p.$2)],
        occurrences: [for (final (i, p) in people.indexed) PersonOccurrence.mention('p$i', 0, 'participant', p.$3 ?? spansOf(p.$1))],
      );
  CardPeopleSource source(List<(String, String, List<(int, int)>?)> people, {bool wholeCard = true}) => (
        content: (input: input(people), evidenceKeys: ['card:$card'], segments: const [(0, text.length)]),
        version: (revision: 1, observationId: 'obs', generation: 1),
        wholeCard: wholeCard,
      );
  Future<void> rebuild(List<(String, String, List<(int, int)>?)> people, {bool wholeCard = true, bool persist = true}) async {
    await s.tx(() => rebuildPeople(s, card, source(people, wholeCard: wholeCard), persist: persist));
  }

  // 用户当时的确认：绑定行 + 一直保留的待确认记录（[pending] = false 时没有这条记录）
  Future<String> bind(String alias, String descriptor, String person,
      {(int, int)? at, bool noAnchor = false, String operation = 'set', bool pending = true, String state = 'ok'}) async {
    final key = pendingPersonKey(card, alias, descriptor), id = s.newId(), span = at ?? spansOf(alias).first;
    await s.x('INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, '
        "target_signature, operation, value_json, remap_state, created_utc_ms) VALUES (?, ?, 1, 'person_binding', ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)", [
      id, card,
      if (noAnchor) ...[null, null, null, null, null] else ...[span.$1, span.$2, text.substring(span.$1, span.$2), '', ''],
      'pending:$key', operation, operation == 'set' ? jsonEncode({'person_id': person}) : null, state, ++time,
    ]);
    if (pending) {
      await s.x("INSERT OR IGNORE INTO pending_confirmations (id, kind, dedupe_key, card_id, payload_json, state, created_utc_ms, resolved_utc_ms) "
          "VALUES (?, 'new_person', ?, ?, ?, 'accepted', 1, 2)", [s.newId(), 'person:$key', card, jsonEncode({'alias': alias, 'descriptor': descriptor})]);
    }
    return id;
  }

  Future<List<String>> people() async => [
        for (final r in await s.q('SELECT person_id, surface, source FROM card_people WHERE card_id=? ORDER BY rowid', [card]))
          '${r['surface']}→${r['person_id'] ?? '待确认'}${r['person_id'] == null ? '' : '（${r['source']}）'}',
      ];
  Future<List<String>> states() async => [for (final r in await s.q('SELECT remap_state FROM card_person_overrides ORDER BY created_utc_ms')) r['remap_state'] as String];
  Future<List<String>> open() async =>
      [for (final r in await s.q("SELECT payload_json FROM pending_confirmations WHERE state='open' ORDER BY rowid")) (jsonDecode(r['payload_json'] as String) as Map)['alias'] as String];

  group('绑定延续', () {
    test('说明变了：同称呼、锚点正好是它的一处位置 → 沿用，不再问；逐卡识别不启用', () async {
      await bind('小郝', '', 'a');
      final before = await s.q('SELECT * FROM card_person_overrides');
      await rebuild([('小郝', '同事', null)], wholeCard: false);
      expect([await people(), await open()], [['小郝→待确认'], ['小郝']]);
      await rebuild([('小郝', '同事', null)]);
      expect([await people(), await open()], [['小郝→a（user）'], isEmpty]);
      expect(await s.q('SELECT * FROM card_person_overrides'), before, reason: '用户的行一个字都没改');
    });

    test('键对得上时照旧；候选自己有绑定（包括清除过）时不抢', () async {
      await bind('小郝', '同事', 'b');
      await bind('小郝', '', 'a');
      await rebuild([('小郝', '同事', null)]);
      expect([await people(), await states()], [['小郝→b（user）'], ['ok', 'ok']]);
      await bind('小郝', '同事', 'b', operation: 'reset');
      await rebuild([('小郝', '同事', null)]);
      expect([await people(), await states()], [['小郝→待确认'], ['ok', 'ok', 'ok']]);
    });

    test('多条绑定指向不同的人：不猜，都待复核；合并后是同一个人就沿用', () async {
      await bind('小郝', '朋友', 'a', at: (2, 4));
      await bind('小郝', '同学', 'b', at: (9, 11));
      await s.x("UPDATE people SET merged_into='b' WHERE id='a'");
      await rebuild([('小郝', '', null)]);
      expect([await people(), await states()], [['小郝→b（user）'], ['ok', 'ok']]);
      await s.x("UPDATE people SET merged_into=NULL WHERE id='a'");
      await rebuild([('小郝', '', null)]);
      expect([await people(), await states(), await open()], [['小郝→待确认'], ['needs_review', 'needs_review'], ['小郝']]);
    });

    test('两个候选都有这处位置：不猜', () async {
      await bind('小郝', '', 'a');
      await rebuild([('小郝', '朋友', null), ('小郝', '同学', null)]);
      expect([await people(), await states()], [['小郝→待确认', '小郝→待确认'], ['needs_review']]);
    });

    test('这次没认出来：绑定保留、不生效；以后又认出来就生效', () async {
      await bind('小郝', '', 'a');
      await rebuild([('若溪', '', null)]);
      expect([await people(), await states()], [['若溪→待确认'], ['ok']]);
      await rebuild([('小郝', '邻居', null)]);
      expect(await people(), ['小郝→a（user）']);
    });

    test('锚点不是候选的位置（比如已被更长的称呼盖住）：不沿用，绑定保留', () async {
      await bind('小郝', '', 'a', at: (2, 4));
      await rebuild([('小郝', '同事', const [(9, 11), (17, 19)])]);
      expect([await people(), await states()], [['小郝→待确认'], ['ok']]);
    });

    test('整段锚点、没有锚点、找不到当时的称呼：键对不上就待复核；键对得上照常生效', () async {
      await bind('小郝', '', 'a', at: (0, 7)); // 历史迁移补的整段锚点
      await bind('若溪', '', 'b', pending: false);
      await rebuild([('小郝', '', null), ('若溪', '', null)]);
      expect([await people(), await states()], [['小郝→a（user）', '若溪→b（user）'], ['ok', 'ok']]);
      await rebuild([('小郝', '同事', null), ('若溪', '室友', null)]);
      expect([await people(), await states()], [['小郝→待确认', '若溪→待确认'], ['needs_review', 'needs_review']]);
      await db.customStatement('PRAGMA ignore_check_constraints=ON'); // 没有锚点的行只会是 orphaned；这里确认真有也不会出错
      await bind('小郝', '朋友', 'a', noAnchor: true);
      await rebuild([('小郝', '同事', null)]);
      expect((await states()).last, 'needs_review');
    });

    test('已经待复核、找不到位置（orphaned）、作废的绑定不参加', () async {
      await bind('小郝', '', 'a', state: 'needs_review');
      await bind('小郝', '朋友', 'b', state: 'orphaned');
      final revoked = await bind('小郝', '同学', 'c');
      await s.x('UPDATE card_person_overrides SET revoked_utc_ms=9 WHERE id=?', [revoked]);
      await rebuild([('小郝', '同事', null)]);
      expect([await people(), await states()], [['小郝→待确认'], ['needs_review', 'orphaned', 'ok']]);
    });

    test('先按原来的键折叠：后绑的人生效，清除后不再延续', () async {
      await bind('小郝', '', 'a');
      await bind('小郝', '', 'b');
      await rebuild([('小郝', '同事', null)]);
      expect(await people(), ['小郝→b（user）']);
      await bind('小郝', '', 'b', operation: 'delete');
      await rebuild([('小郝', '同事', null)]);
      expect([await people(), await states()], [['小郝→待确认'], ['ok', 'ok', 'ok']]);
    });

    test('待复核时同一个键的行一起标：不会退回更早的绑定', () async {
      await bind('小郝', '', 'a', at: (0, 7));
      await bind('小郝', '', 'b', at: (0, 7));
      await rebuild([('小郝', '同事', null)]);
      expect(await states(), ['needs_review', 'needs_review']);
      await rebuild([('小郝', '', null)]);
      expect(await people(), ['小郝→待确认'], reason: '原来的键又出现了，也不能翻出 a 或 b');
    });

    test('只求值时不写任何东西', () async {
      await bind('小郝', '', 'a', at: (0, 7));
      await rebuild([('小郝', '同事', null)], persist: false);
      expect([await people(), await states(), await open()], [isEmpty, ['ok'], isEmpty]);
    });
  });

  group('只针对一段的旧纠正', () {
    Future<String> remove({required int local}) async {
      final id = s.newId();
      await s.x('INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, '
          "target_signature, operation, created_utc_ms, segment_local) VALUES (?, ?, 1, 'mention', 2, 4, '小郝', '', '', 'alias:小郝', 'delete', ?, ?)",
          [id, card, ++time, local]);
      return id;
    }

    test('整卡一段：不套用，标成待复核；撤销把它恢复成有效后，重建仍会挡住', () async {
      final id = await remove(local: 1);
      await rebuild([('小郝', '', null), ('若溪', '', null)]);
      expect([await people(), await states()], [['小郝→待确认', '若溪→待确认'], ['needs_review']]);
      await s.x("UPDATE card_person_overrides SET remap_state='ok' WHERE id=?", [id]);
      await rebuild([('小郝', '', null)]);
      expect([await people(), await states()], [['小郝→待确认'], ['needs_review']]);
    });

    test('只求值时也不套用，但不改状态', () async {
      await remove(local: 1);
      final drafts = await s.tx(() => rebuildPeople(s, card, source([('小郝', '', null)]), persist: false));
      expect([drafts.single.exists, await states()], [true, ['ok']]);
    });

    test('本来就是整卡范围的纠正照常套用；老卡（来源仍是分段的）按段套用，不看这个标记', () async {
      await remove(local: 0);
      await rebuild([('小郝', '', null), ('若溪', '', null)]);
      expect([await people(), await states()], [['若溪→待确认'], ['ok']]);
      await s.x('UPDATE card_person_overrides SET segment_local=1');
      await rebuild([('小郝', '', null), ('若溪', '', null)], wholeCard: false);
      expect([await people(), await states()], [['若溪→待确认'], ['ok']]);
    });

    test('补人按锚点归属，不受影响', () async {
      await s.x('INSERT INTO card_person_overrides (id, card_id, base_revision, target_kind, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after, '
          "target_signature, operation, value_json, created_utc_ms, segment_local) VALUES ('add', ?, 1, 'mention_add', 0, 7, '早上小郝来了。', '', '', 'person:c', 'add', '{}', ?, 1)",
          [card, ++time]);
      await rebuild([('若溪', '', null)]);
      expect([(await people()).toSet(), await states()], [{'若溪→待确认', '人物c→c（user）'}, ['ok']]);
    });
  });
}
