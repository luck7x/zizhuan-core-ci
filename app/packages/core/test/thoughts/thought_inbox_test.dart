// 待看的想法（docs/thoughts-plan.md §5 T5）：待收列表只要 7 天内首次出现的 open 候选；满 7 天收起但当天页仍有；
// 来源卡改过、删了的不出现；处理过的不出现；顺序。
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
import 'package:zizhuan_core/thoughts/src/read/inbox.dart';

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

  Future<String> candidate(String cardId, String text) async {
    final c = (await s.q('SELECT * FROM cards WHERE id=?', [cardId])).single, at = (c['content'] as String).indexOf(text);
    final id = s.newId();
    await s.x(
      'INSERT INTO thought_candidates (id,logical_date,card_id,card_revision,span_start,span_end,text_hash,state,first_seen_utc_ms,job_hash) '
      "VALUES (?,?,?,?,?,?,?,'open',?,'j')",
      [id, c['record_date'], cardId, c['revision'], at, at + text.length, thoughtTextHash(text), s.now],
    );
    return id;
  }

  Future<List<String>> inbox() async => [for (final c in await readOpenCandidates(s, inboxAt: s.now)) c.text];

  test('7 天内首次出现的进待收；满 7 天收起，当天页仍显示；处理过的不出现', () async {
    final a = await cards.writeCard('很多事其实只要开始做，就没有想的那么难。', autoAnalyze: false);
    await candidate(a, '很多事其实只要开始做，就没有想的那么难。');
    final date = (await s.q('SELECT record_date FROM cards WHERE id=?', [a])).single['record_date'] as String;
    clock.advance(const Duration(days: 3));
    final b = await cards.writeCard('与其担心投不上，不如把每次面试当练习。', autoAnalyze: false);
    final cb = await candidate(b, '不如把每次面试当练习。');
    expect(await inbox(), ['不如把每次面试当练习。', '很多事其实只要开始做，就没有想的那么难。']);

    clock.advance(const Duration(days: 4)); // a 满 7 天
    expect(await inbox(), ['不如把每次面试当练习。']);
    final day = await readOpenCandidates(s, logicalDate: date);
    expect([for (final c in day) c.text], ['很多事其实只要开始做，就没有想的那么难。']);
    expect(day.single.collapsedAt(s.now), isTrue);
    expect(day.single.wholeCard, isFalse);

    await t.reject(cb, expectedRevision: 1);
    expect(await inbox(), isEmpty);
  });

  test('来源卡改了或删了的不出现', () async {
    final a = await cards.writeCard('推倒重来没有我想的那么可怕。', autoAnalyze: false);
    await candidate(a, '推倒重来没有我想的那么可怕。');
    expect(await inbox(), hasLength(1));
    await cards.deleteCard(a); // 协作者让候选失效
    expect(await inbox(), isEmpty);
    await cards.restoreCard(a); // 因删除失效、片段仍合法的重开
    expect(await inbox(), ['推倒重来没有我想的那么可怕。']);
    // 绕过协作者把卡片版本改掉：对不上的位置也不显示
    await s.x('UPDATE cards SET revision = revision + 1 WHERE id=?', [a]);
    expect(await inbox(), isEmpty);
  });
}
