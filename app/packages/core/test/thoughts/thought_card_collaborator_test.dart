// 想法对卡片变更的反应（docs/thoughts-plan.md §4 第一条、§5 T3）：标记那一天、open 候选跟着卡片走。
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
import 'package:zizhuan_core/people/src/people_card_collaborator.dart' show recognizeCardPeople;

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 4).millisecondsSinceEpoch); // 上海 12:00
    s = assembledStore(db, clock, newId: sequentialIds('c'));
    cards = cardCommands(s);
  });
  tearDown(() => db.close());

  Future<Row> card(String id) async => (await s.q('SELECT * FROM cards WHERE id=?', [id])).single;
  Future<Row> cand(String id) async => (await s.q('SELECT * FROM thought_candidates WHERE id=?', [id])).single;
  Future<Map<String, Object?>> dirty() async =>
      {for (final r in await s.q('SELECT logical_date, dirty_utc_ms FROM thought_days ORDER BY logical_date')) r['logical_date'] as String: r['dirty_utc_ms']};

  Future<String> candidate(String cardId, String text, {int nth = 0, String state = 'open'}) async {
    final c = await card(cardId), content = c['content'] as String;
    var at = -1;
    for (var i = 0; i <= nth; i++) {
      at = content.indexOf(text, at + 1);
    }
    final id = s.newId();
    await s.x(
      'INSERT INTO thought_candidates (id,logical_date,card_id,card_revision,span_start,span_end,text_hash,state,first_seen_utc_ms,resolved_utc_ms,job_hash) '
      "VALUES (?,?,?,?,?,?,?,?,?,?,'j')",
      [id, c['record_date'], cardId, c['revision'], at, at + text.length, thoughtTextHash(text), state, 7, state == 'open' ? null : 8],
    );
    return id;
  }

  test('新写卡片标记那一天；重新认人、没有实际改动不再标', () async {
    final c = await cards.writeCard('今天。', autoAnalyze: false);
    final date = (await card(c))['record_date'] as String;
    expect(await dirty(), {date: s.now});
    clock.advance(const Duration(minutes: 5));
    await recognizeCardPeople(s, c);
    await cards.editCard(c, '今天。', expectedRevision: 1);
    expect(await dirty(), {date: s.now - 300000});
  });

  test('改正文：前面插字时候选搬到新位置（id 与 first_seen 不变），片段改了的失效；终态候选不动', () async {
    final c = await cards.writeCard('想通了。又累又烦。别硬撑。', autoAnalyze: false);
    final kept = await candidate(c, '想通了。'), changed = await candidate(c, '别硬撑。'), done = await candidate(c, '又累又烦。', state: 'rejected');
    await cards.editCard(c, '早上。想通了。又累又烦。别再硬撑。', expectedRevision: 1);
    final k = await cand(kept), content = (await card(c))['content'] as String;
    expect(k, allOf(containsPair('state', 'open'), containsPair('card_revision', 2), containsPair('revision', 2), containsPair('first_seen_utc_ms', 7)));
    expect(content.substring(k['span_start'] as int, k['span_end'] as int), '想通了。');
    expect(await cand(changed), allOf(containsPair('state', 'invalidated'), containsPair('invalid_reason', 'edited')));
    expect(await cand(done), allOf(containsPair('state', 'rejected'), containsPair('card_revision', 1), containsPair('revision', 1)));
  });

  test('紧挨的两条候选、开头插字：都搬过去，不在中间状态撞上另一条的旧位置（改卡不失败）', () async {
    final c = await cards.writeCard('甲。乙。', autoAnalyze: false);
    final a = await candidate(c, '甲。'), b = await candidate(c, '乙。');
    await cards.editCard(c, '丙。甲。乙。', expectedRevision: 1);
    expect([for (final id in [a, b]) ((await cand(id))['state'], (await cand(id))['span_start'], (await cand(id))['span_end'], (await cand(id))['card_revision'])],
        [('open', 2, 4, 2), ('open', 4, 6, 2)]);
  });

  test('整卡候选：后面追加文字后不再算整张，删回去又算整张', () async {
    final c = await cards.writeCard('慢慢来。', autoAnalyze: false);
    final k = await candidate(c, '慢慢来。');
    await s.x('UPDATE thought_candidates SET whole_card=1 WHERE id=?', [k]);
    await cards.editCard(c, '慢慢来。晚上散步。', expectedRevision: 1);
    expect((await cand(k)), allOf(containsPair('state', 'open'), containsPair('whole_card', 0)));
    await cards.editCard(c, '慢慢来。', expectedRevision: 2);
    expect((await cand(k)), allOf(containsPair('state', 'open'), containsPair('whole_card', 1)));
  });

  test('重复文字靠位置区分：删掉第一句后，第二句的候选还对得上第二句', () async {
    final c = await cards.writeCard('别急。中间。别急。', autoAnalyze: false);
    final first = await candidate(c, '别急。'), second = await candidate(c, '别急。', nth: 1);
    await cards.editCard(c, '中间。别急。', expectedRevision: 1);
    expect((await cand(first))['state'], 'invalidated');
    expect(await cand(second), allOf(containsPair('state', 'open'), containsPair('span_start', 3), containsPair('span_end', 6)));
  });

  test('改输入时间：同一天只换来源版本；跨到前一天两天都标、候选失效', () async {
    final c = await cards.writeCard('一段想法。', autoAnalyze: false);
    final k = await candidate(c, '一段想法。');
    final input = (await card(c))['input_utc_ms'] as int, date = (await card(c))['record_date'] as String;
    await cards.editInputTime(c, input - 3600000, expectedRevision: 1);
    expect(await cand(k), allOf(containsPair('state', 'open'), containsPair('card_revision', 2)));
    await cards.editInputTime(c, input - 2 * 86400000, expectedRevision: 2);
    final moved = (await card(c))['record_date'] as String;
    expect(moved, isNot(date));
    expect((await dirty()).keys, containsAll([date, moved]));
    expect(await cand(k), allOf(containsPair('state', 'invalidated'), containsPair('invalid_reason', 'moved')));
  });

  test('删除让 open 候选失效；恢复后合法的重开（同一指纹也能再操作）；彻底删除不标、候选随卡删除', () async {
    final c = await cards.writeCard('先放一放。', autoAnalyze: false);
    final k = await candidate(c, '先放一放。'), r = await candidate(c, '先放一放', state: 'rejected');
    await cards.deleteCard(c);
    expect(await cand(k), allOf(containsPair('state', 'invalidated'), containsPair('invalid_reason', 'deleted')));
    await cards.restoreCard(c);
    expect(await cand(k), allOf(containsPair('state', 'open'), containsPair('invalid_reason', null), containsPair('resolved_utc_ms', null)));
    expect((await cand(r))['state'], 'rejected');
    final (_, _) = await ThoughtCommands(s).accept(k, expectedRevision: 3);
    await cards.deleteCard(c);
    final before = await dirty();
    clock.advance(const Duration(minutes: 1));
    await cards.purgeCard(c);
    expect(await dirty(), before);
    expect(await s.q('SELECT 1 FROM thought_candidates'), isEmpty);
    expect((await s.q('SELECT card_id, origin_card_id FROM thoughts')).single, {'card_id': null, 'origin_card_id': c});
  });

  test('已收的想法不随卡片变：正文、日期、原始片段都不动', () async {
    final c = await cards.writeCard('慢慢来。', autoAnalyze: false);
    final k = await candidate(c, '慢慢来。');
    final (id, _) = await ThoughtCommands(s).accept(k, expectedRevision: 1);
    final before = (await s.q('SELECT * FROM thoughts WHERE id=?', [id])).single;
    await cards.editCard(c, '慢慢来，比较快。', expectedRevision: 1);
    await cards.editInputTime(c, (await card(c))['input_utc_ms'] as int, expectedRevision: 2); // 没变，不算改动
    expect((await s.q('SELECT * FROM thoughts WHERE id=?', [id])).single, before);
  });
}
