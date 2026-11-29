// 想法页读模型（docs/thoughts-plan.md §4 搜索、§5 T5）：时间线顺序、软删排除、搜索按字面匹配、来源卡状态与"一段"。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/thoughts/src/commands/thoughts.dart';
import 'package:zizhuan_core/thoughts/src/read/timeline.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  late ThoughtCommands t;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 4).millisecondsSinceEpoch); // 上海 12:00
    s = assembledStore(db, clock, newId: sequentialIds('t'));
    cards = cardCommands(s);
    t = ThoughtCommands(s);
  });
  tearDown(() => db.close());

  Future<List<String>> bodies([String q = '']) async => [for (final v in await readThoughtTimeline(s, query: q)) v.body];

  test('归属日倒序、同一天按写下时间倒序；软删的不出现', () async {
    await t.write('早', logicalDate: '2026-11-27');
    clock.advance(const Duration(minutes: 1));
    await t.write('晚', logicalDate: '2026-11-27');
    clock.advance(const Duration(minutes: 1));
    final (old, _) = await t.write('更早的一天', logicalDate: '2026-11-20');
    final (gone, _) = await t.write('删了', logicalDate: '2026-11-28');
    await t.delete(gone, expectedRevision: 1);
    expect(await bodies(), ['晚', '早', '更早的一天']);
    expect((await readThoughtTimeline(s)).last, isA<ThoughtView>().having((v) => v.id, 'id', old).having((v) => v.direct, 'direct', true));
  });

  test('搜索正文、触发场景、困难；% _ \\ 按字面；首尾空白不算', () async {
    await t.write('完成率 100%', logicalDate: '2026-11-28');
    await t.write('完成率 1000', logicalDate: '2026-11-27');
    await t.write('a_b 的写法', logicalDate: '2026-11-26');
    await t.write('axb 的写法', logicalDate: '2026-11-25');
    await t.write(r'路径 C:\tmp', logicalDate: '2026-11-24');
    await t.write('正文没有', logicalDate: '2026-11-23', trigger: '开组会时', obstacle: '不知道从哪开始');
    expect(await bodies('0%'), ['完成率 100%']);
    expect(await bodies('a_b'), ['a_b 的写法']);
    expect(await bodies(r':\t'), [r'路径 C:\tmp']);
    expect(await bodies(' 组会 '), ['正文没有']);
    expect(await bodies('哪开始'), ['正文没有']);
    expect(await bodies('找不到的词'), isEmpty);
    expect(await bodies('  '), hasLength(6));
  });

  test('来源行：整卡 / 一段、来源卡进回收站、彻底删除后无跳转', () async {
    final c = await cards.writeCard('  今天想明白了一件事。\n其实慢一点也没关系。 ', autoAnalyze: false);
    final content = (await s.q('SELECT content FROM cards WHERE id=?', [c])).single['content'] as String;
    final a = content.indexOf('其实');
    final (part, _) = await t.saveFromCard(c, cardRevision: 1, start: a, end: content.length);
    final (whole, _) = await t.saveFromCard(c, cardRevision: 1, start: 0, end: content.length);
    Future<ThoughtView> view(String id) async => (await readThoughtTimeline(s)).singleWhere((v) => v.id == id);
    expect((await view(part)).partial, isTrue);
    expect((await view(whole)).partial, isFalse);
    expect((await view(whole)).cardId, c);

    await cards.editCard(c, '$content\n补一句。', expectedRevision: 1);
    expect(await view(whole), isA<ThoughtView>().having((v) => v.sourceChanged, 'sourceChanged', isTrue).having((v) => v.body, 'body', content.trim()));
    final date = (await s.q('SELECT record_date FROM cards WHERE id=?', [c])).single['record_date'] as String;
    await cards.editInputTime(c, s.now - 86400000, expectedRevision: 2);
    final moved = await view(whole);
    expect(moved.logicalDate, date, reason: '想法的日期不跟着来源卡移动');
    expect(moved.cardDate, isNot(date));

    await cards.deleteCard(c);
    expect((await view(whole)).cardDeleted, isTrue);
    expect((await view(whole)).cardContent, contains('补一句。'));
    await cards.purgeCard(c);
    expect(await view(whole), isA<ThoughtView>().having((v) => v.cardId, 'cardId', isNull).having((v) => v.partial, 'partial', isFalse));
  });
}
