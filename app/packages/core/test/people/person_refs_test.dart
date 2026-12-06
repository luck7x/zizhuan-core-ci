// 人物引用的解析（docs/day-layer-plan.md §4.8）：拒绝优先、按签名找唯一对象、歧义不任选、找不到不算不是人；v1 引用沿用 v1 规则。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/people/src/read/person_refs.dart';

import '../support/sample.dart';
import '../support/people_source.dart' show markObserved;

void main() {
  late AppDb db;
  late Store s;
  var n = 0;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(1));
    for (final statement in sampleSql.split(';\n').where((x) => x.trim().isNotEmpty)) {
      await db.customStatement(statement);
    }
    await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p2','小王',4,1), ('p3','小张（旧）',5,1)");
    await s.x("UPDATE people SET merged_into='p1' WHERE id='p3'");
    n = 0;
  });
  tearDown(() => db.close());

  Future<void> row(String card, {String? person, String? pending, required String surface, required List<String> selectors, int revision = 1}) async {
    await markObserved(s, card, revision: revision);
    await s.x(
        "INSERT INTO card_people (id,card_id,card_revision,observation_id,segment,person_id,pending_key,role,surface,source,selectors) VALUES (?,?,?,'obs',?,?,?,?,?,?,?)",
        ['m${++n}', card, revision, n, person, pending, 'participant', surface, 'ai', '[${selectors.map((x) => '"$x"').join(',')}]']);
  }
  CardPersonRef ref(String surface, List<String> selectors, {String? person, String? pending, String card = 'c1'}) =>
      CardPersonRef(card: card, cardRevision: 1, selectors: selectors, personId: person, pending: person == null ? (pending ?? 'k') : null, surface: surface);
  CardPersonRef v1(String surface, {String? person, String? pending, String card = 'c1'}) =>
      CardPersonRef(card: card, personId: person, pending: person == null ? pending : null, surface: surface);
  Future<ResolvedPersonRef?> one(CardPersonRef r) async => (await resolvePersonRefGroups(s, [[r]])).single;

  group('新格式', () {
    test('确认后对象换成已确认的人：按签名连到他（引用写下时还是待确认）', () async {
      await row('c1', person: 'p2', surface: '小王', selectors: ['alias:小王']);
      expect(await one(ref('小王', ['alias:小王'], pending: 'k-wang')), (personId: 'p2', text: '小王'));
    });

    test('仍待确认：只显示称呼', () async {
      await row('c1', pending: 'k-wang', surface: '小王', selectors: ['alias:小王']);
      expect(await one(ref('小王', ['alias:小王'], pending: 'k-wang')), (personId: null, text: '小王'));
    });

    test('合并后取合并链最终人物', () async {
      await row('c1', person: 'p3', surface: '小张', selectors: ['alias:小张']);
      expect(await one(ref('小张', ['alias:小张'], person: 'p3')), (personId: 'p1', text: '小张'));
    });

    test('签名指向不同的人（歧义）：不任选，只显示称呼', () async {
      await row('c1', person: 'p1', surface: '小王', selectors: ['alias:小王']);
      await row('c1', person: 'p2', surface: '王', selectors: ['alias:王']);
      expect(await one(ref('小王', ['alias:小王', 'alias:王'], person: 'p2')), (personId: null, text: '小王'));
    });

    test('找不到（重新识别中、正文改了）：不算不是人，只显示称呼', () async {
      expect(await one(ref('小王', ['alias:小王'], person: 'p2')), (personId: null, text: '小王'));
    });

    test('拒绝优先：称呼有有效的"不是人"规则就去掉，即使对象还在', () async {
      await row('c1', person: 'p2', surface: '小王', selectors: ['alias:小王']);
      await s.x("INSERT INTO rejection_rules(id,kind,rule_key,rejected_utc_ms) VALUES ('r1','not_a_person','小王',1)");
      expect(await one(ref('小王', ['alias:小王'], person: 'p2')), isNull);
      await s.x("UPDATE rejection_rules SET revoked_utc_ms=2 WHERE id='r1'");
      expect(await one(ref('小王', ['alias:小王'], person: 'p2')), (personId: 'p2', text: '小王'), reason: '规则撤销后恢复');
    });

    test('只认卡片当前版本、未删除的结果', () async {
      await row('c1', person: 'p2', surface: '小王', selectors: ['alias:小王'], revision: 2);
      expect(await one(ref('小王', ['alias:小王'], person: 'p2')), (personId: null, text: '小王'), reason: '旧版本的行不算');
      await row('c1', person: 'p2', surface: '小王', selectors: ['alias:小王']);
      await s.x("UPDATE cards SET deleted_utc_ms=1, purge_after_utc_ms=2 WHERE id='c1'");
      expect(await one(ref('小王', ['alias:小王'], person: 'p2')), (personId: null, text: '小王'), reason: '删掉的卡不算');
    });

    test('一组里优先取连到人的', () async {
      await row('c1', pending: 'k-wang', surface: '小王', selectors: ['alias:小王']);
      await row('c2', person: 'p2', surface: '小王', selectors: ['alias:小王']);
      final r = await resolvePersonRefGroups(s, [[ref('小王', ['alias:小王'], pending: 'k-wang'), ref('小王', ['alias:小王'], person: 'p2', card: 'c2')]]);
      expect(r.single, (personId: 'p2', text: '小王'));
    });
  });

  group('v1 引用（没有 selectors）', () {
    test('同一个人 → 同一个待确认 → 同称呼且已确认；都找不到不显示', () async {
      await row('c1', person: 'p3', surface: '小张', selectors: ['alias:小张']);
      await row('c1', pending: 'k-li', surface: '小李', selectors: ['alias:小李']);
      await row('c1', person: 'p2', surface: '小王', selectors: ['alias:小王']);
      expect(await one(v1('小张', person: 'p1')), (personId: 'p1', text: '小张'), reason: '合并链两边都取最终人物');
      expect(await one(v1('小李', pending: 'k-li')), (personId: null, text: '小李'));
      expect(await one(v1('小王', pending: 'k-gone')), (personId: 'p2', text: '小王'), reason: '待确认键没了，按同称呼找到已确认的人');
      expect(await one(v1('老周', pending: 'k-zhou')), isNull);
    });

    test('同称呼多人：不任选，只显示称呼', () async {
      await row('c1', person: 'p1', surface: '小王', selectors: ['alias:小王']);
      await row('c1', person: 'p2', surface: '小王', selectors: ['person:p2']);
      expect(await one(v1('小王', pending: 'k-gone')), (personId: null, text: '小王'));
    });

    test('一组里与 v1 相同：取第一个能显示的（待确认的在前就停在待确认）', () async {
      await row('c1', pending: 'k-li', surface: '小李', selectors: ['alias:小李']);
      await row('c2', person: 'p2', surface: '小李', selectors: ['alias:小李']);
      final r = await resolvePersonRefGroups(s, [[v1('小李', pending: 'k-li'), v1('小李', person: 'p2', card: 'c2')]]);
      expect(r.single, (personId: null, text: '小李'));
    });
  });

  test('格式：严格格式要 card_revision 与 selectors；身份二选一', () {
    const ok = {'card': 'c1', 'card_revision': 1, 'selectors': ['b', 'a'], 'pending': 'k', 'surface': '小王'};
    expect(CardPersonRef.parse(ok, strict: true)!.selectors, ['a', 'b']);
    expect(CardPersonRef.parse(ok, strict: true)!.toJson(), {...ok, 'selectors': ['a', 'b']});
    expect(CardPersonRef.parse({'card': 'c1', 'pending': 'k', 'surface': '小王'}), isNotNull, reason: 'v1 形状');
    expect(CardPersonRef.parse({'card': 'c1', 'pending': 'k', 'surface': '小王'}, strict: true), isNull);
    expect(CardPersonRef.parse({...ok, 'person_id': 'p1'}), isNull);
    expect(CardPersonRef.parse({...ok, 'card_revision': 0}), isNull);
    expect(CardPersonRef.parse({...ok, 'surface': ' '}), isNull);
  });
}
