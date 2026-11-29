// 想法命令（docs/thoughts-plan.md §4、§5 T2）：直接写、改、补充、软删 / 恢复 / 清理、手动划、收下 / 改一下再收 / 不是想法、撤销回执。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/thoughts/src/commands/thoughts.dart';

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

  Matcher rejectedWith(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));
  Future<Row> thought(String id) async => (await s.q('SELECT * FROM thoughts WHERE id=?', [id])).single;
  Future<Row> cand(String id) async => (await s.q('SELECT * FROM thought_candidates WHERE id=?', [id])).single;
  Future<int> count(String table) async => (await s.q('SELECT COUNT(*) AS n FROM $table')).single['n'] as int;
  Future<Row> card(String id) async => (await s.q('SELECT * FROM cards WHERE id=?', [id])).single;

  /// 按原文里第 [nth] 次出现的 [text] 造一条 open 候选。
  Future<String> candidate(String cardId, String text, {int nth = 0, String id = ''}) async {
    final c = await card(cardId), content = c['content'] as String;
    var at = -1;
    for (var i = 0; i <= nth; i++) {
      at = content.indexOf(text, at + 1);
    }
    final cid = id.isEmpty ? s.newId() : id;
    await s.x(
      'INSERT INTO thought_candidates (id,logical_date,card_id,card_revision,span_start,span_end,text_hash,state,first_seen_utc_ms,job_hash) '
      "VALUES (?,?,?,?,?,?,?,'open',?,'j')",
      [cid, c['record_date'], cardId, c['revision'], at, at + text.length, thoughtTextHash(text), s.now],
    );
    return cid;
  }

  group('直接写', () {
    test('不生成卡片；日期按给定的逻辑日、之后可改；撤销删掉这一条', () async {
      final (id, u) = await t.write('  早起其实不难，难的是前一晚放下手机。 ', logicalDate: '2026-11-27', trigger: '又熬夜了', obstacle: ' ');
      final r = await thought(id);
      expect(r, allOf(containsPair('source', 'direct'), containsPair('logical_date', '2026-11-27'), containsPair('body', '早起其实不难，难的是前一晚放下手机。'),
          containsPair('trigger_text', '又熬夜了'), containsPair('obstacle_text', null), containsPair('card_id', null)));
      expect(await count('cards'), 0);
      final u2 = await t.edit(id, expectedRevision: 1, logicalDate: '2026-11-28');
      expect((await thought(id))['logical_date'], '2026-11-28');
      await t.undo(u2);
      expect((await thought(id))['logical_date'], '2026-11-27');
      await expectLater(t.undo(u), rejectedWith('later_changes')); // 撤销改日期也算一次修改
    });

    test('空白、超长、坏日期都拒绝且不写', () async {
      await expectLater(t.write('  \n ', logicalDate: '2026-11-28'), rejectedWith('empty'));
      await expectLater(t.write('字' * (maxThoughtChars + 1), logicalDate: '2026-11-28'), rejectedWith('too_long'));
      await expectLater(t.write('x', logicalDate: '2026-13-40'), rejectedWith('bad_date'));
      await expectLater(t.write('x', logicalDate: '11/28'), rejectedWith('bad_date'));
      await expectLater(t.write('x', logicalDate: '2026-02-30'), rejectedWith('bad_date'));
      await expectLater(t.write('x', logicalDate: '2026-11-28', trigger: '场' * (maxThoughtNoteChars + 1)), rejectedWith('note_too_long'));
      expect(await count('thoughts'), 0);
    });
  });

  group('改、补充、软删、恢复、清理', () {
    test('revision 不一致不写；补充空白 = 清空；撤销还原刚才那一步', () async {
      final (id, _) = await t.write('想法', logicalDate: '2026-11-28');
      await expectLater(t.edit(id, expectedRevision: 2, body: '新'), rejectedWith('revision_conflict'));
      final u = await t.supplement(id, expectedRevision: 1, trigger: '开会时', obstacle: '没时间');
      expect(await thought(id), allOf(containsPair('trigger_text', '开会时'), containsPair('obstacle_text', '没时间'), containsPair('revision', 2)));
      final u2 = await t.supplement(id, expectedRevision: 2, trigger: ' ', obstacle: '没时间');
      expect((await thought(id))['trigger_text'], isNull);
      await t.undo(u2);
      expect(await thought(id), allOf(containsPair('trigger_text', '开会时'), containsPair('revision', 4)));
      await expectLater(t.undo(u), rejectedWith('later_changes')); // 只能撤销刚才那一步
    });

    test('补充面板一次改完正文、日期、触发场景、困难：一张回执；来自卡片的不能改日期', () async {
      final (id, _) = await t.write('想法', logicalDate: '2026-11-28', trigger: '开会时');
      final u = await t.revise(id, expectedRevision: 1, body: ' 新想法 ', logicalDate: '2026-11-27', trigger: '', obstacle: '没时间');
      expect(await thought(id), allOf(containsPair('body', '新想法'), containsPair('logical_date', '2026-11-27'), containsPair('trigger_text', null),
          containsPair('obstacle_text', '没时间'), containsPair('revision', 2)));
      await t.undo(u);
      expect(await thought(id), allOf(containsPair('body', '想法'), containsPair('logical_date', '2026-11-28'), containsPair('trigger_text', '开会时'),
          containsPair('obstacle_text', null)));

      final c = await cards.writeCard('其实一个人吃饭也挺好。', autoAnalyze: false);
      final (fromCard, _) = await t.saveFromCard(c, cardRevision: 1, start: 0, end: 11);
      await expectLater(t.revise(fromCard, expectedRevision: 1, body: '改过', logicalDate: '2026-11-01', trigger: null, obstacle: null),
          rejectedWith('not_direct'));
      await t.revise(fromCard, expectedRevision: 1, body: '改过', trigger: '吃饭时', obstacle: null);
      expect(await thought(fromCard), allOf(containsPair('edited', 1), containsPair('trigger_text', '吃饭时')));
    });

    test('撤销不能嵌在别的事务里（外层回滚时回执不能先作废）；在最外层照常撤销', () async {
      final (id, u) = await t.write('想法', logicalDate: '2026-11-28');
      await expectLater(s.tx(() => t.undo(u)), throwsStateError);
      expect(u.used, isFalse);
      await t.undo(u);
      expect(await count('thoughts'), 0);
      expect(id, isNotEmpty);
    });

    test('软删 30 天后启动清理才删除；恢复与撤销', () async {
      final (id, _) = await t.write('想法', logicalDate: '2026-11-28');
      final del = await t.delete(id, expectedRevision: 1);
      expect((await thought(id))['purge_after_utc_ms'], s.now + thoughtPurgeAfterMs);
      await expectLater(t.edit(id, expectedRevision: 2, body: 'x'), rejectedWith('deleted'));
      await t.undo(del);
      expect((await thought(id))['deleted_utc_ms'], isNull);
      await t.delete(id, expectedRevision: 3);
      clock.advance(const Duration(days: 29));
      expect(await t.purgeExpired(), 0);
      await t.restore(id, expectedRevision: 4);
      await t.delete(id, expectedRevision: 5);
      clock.advance(const Duration(days: 30));
      expect(await t.purgeExpired(), 1);
      expect(await count('thoughts'), 0);
    });
  });

  group('从卡片手动划', () {
    test('UTF-16 位置：emoji 之后的片段、首尾空白收紧、日期与排序取来源卡', () async {
      final c = await cards.writeCard('吃了一碗🍜。  其实一个人吃饭也挺好。\n明天继续。', autoAnalyze: false);
      final content = (await card(c))['content'] as String;
      final a = content.indexOf('。') + 1, b = content.indexOf('\n');
      final (id, _) = await t.saveFromCard(c, cardRevision: 1, start: a, end: b);
      final r = await thought(id);
      expect(r, allOf(containsPair('source', 'card_manual'), containsPair('body', '其实一个人吃饭也挺好。'),
          containsPair('origin_text', '其实一个人吃饭也挺好。'), containsPair('span_start', a + 2), containsPair('span_end', b),
          containsPair('logical_date', (await card(c))['record_date']), containsPair('sort_utc_ms', (await card(c))['input_utc_ms'])));
      await expectLater(t.saveFromCard(c, cardRevision: 1, start: a, end: b), rejectedWith('already_saved'));
    });

    test('越界、空白、切开 emoji、过期版本、来源已删都拒绝且不写', () async {
      final c = await cards.writeCard('一碗🍜很好', autoAnalyze: false);
      final emoji = ((await card(c))['content'] as String).indexOf('🍜');
      await expectLater(t.saveFromCard(c, cardRevision: 1, start: 0, end: 99), rejectedWith('bad_span'));
      await expectLater(t.saveFromCard(c, cardRevision: 1, start: 2, end: 2), rejectedWith('bad_span'));
      await expectLater(t.saveFromCard(c, cardRevision: 1, start: emoji + 1, end: emoji + 3), rejectedWith('bad_span'));
      await expectLater(t.saveFromCard(c, cardRevision: 2, start: 0, end: 2), rejectedWith('source_changed'));
      await cards.deleteCard(c);
      await expectLater(t.saveFromCard(c, cardRevision: 1, start: 0, end: 2), rejectedWith('source_changed'));
      expect(await count('thoughts'), 0);
    });

    test('与 open 候选重叠：候选一起转已收、不再提示；再收这个候选不会重复；撤销都还原', () async {
      final c = await cards.writeCard('今天跑了五公里。坚持比速度重要。', autoAnalyze: false);
      final k = await candidate(c, '坚持比速度重要。');
      final content = (await card(c))['content'] as String, at = content.indexOf('坚持');
      final (id, u) = await t.saveFromCard(c, cardRevision: 1, start: at, end: at + 5);
      expect((await cand(k))['state'], 'accepted');
      await expectLater(t.accept(k, expectedRevision: 2), rejectedWith('already_handled'));
      await t.undo(u);
      expect(await s.q('SELECT 1 FROM thoughts WHERE id=?', [id]), isEmpty);
      expect(await cand(k), allOf(containsPair('state', 'open'), containsPair('resolved_utc_ms', null), containsPair('revision', 3)));
    });
  });

  group('候选：收下 / 改一下再收 / 不是想法', () {
    test('双击只生效一次；想法跟候选的来源卡与片段走，不串卡', () async {
      final c1 = await cards.writeCard('第一张。想通了一件事。', autoAnalyze: false);
      await cards.writeCard('第二张。想通了一件事。', autoAnalyze: false);
      final k = await candidate(c1, '想通了一件事。');
      final (id, _) = await t.accept(k, expectedRevision: 1);
      await expectLater(t.accept(k, expectedRevision: 1), rejectedWith('already_handled'));
      final r = await thought(id);
      expect(r, allOf(containsPair('source', 'ai'), containsPair('card_id', c1), containsPair('origin_card_id', c1), containsPair('candidate_id', k),
          containsPair('body', '想通了一件事。'), containsPair('edited', 0)));
      expect(await count('thoughts'), 1);
    });

    test('改一下再收：存改后的正文、保留原始片段；改回原文不算改过', () async {
      final c = await cards.writeCard('总结：慢一点反而更快。', autoAnalyze: false);
      final k = await candidate(c, '慢一点反而更快。');
      final (id, _) = await t.accept(k, expectedRevision: 1, editedBody: '慢一点，反而更快', trigger: ' 赶工返工之后 ', obstacle: '');
      expect(await thought(id), allOf(containsPair('body', '慢一点，反而更快'), containsPair('origin_text', '慢一点反而更快。'), containsPair('edited', 1),
          containsPair('trigger_text', '赶工返工之后'), containsPair('obstacle_text', null)));
      await t.edit(id, expectedRevision: 1, body: '慢一点反而更快。');
      expect((await thought(id))['edited'], 0);
    });

    test('候选跟着卡片走：改卡后旧版本号收不了（要刷新）；来源版本对不上的候选不收，提示重新看，什么都不写', () async {
      final c = await cards.writeCard('想法在这里。', autoAnalyze: false);
      final k = await candidate(c, '想法在这里。');
      await cards.editCard(c, '想法在这里。后来又补了一句。', expectedRevision: 1);
      await expectLater(t.accept(k, expectedRevision: 1), rejectedWith('revision_conflict'));
      await s.x('UPDATE thought_candidates SET card_revision=1 WHERE id=?', [k]); // 模拟一条没跟上卡片版本的旧候选
      await expectLater(t.accept(k, expectedRevision: 2), rejectedWith('source_changed'));
      expect(await count('thoughts'), 0);
      expect((await cand(k))['state'], 'open');
    });

    test('不是想法：同卡同文的候选一起拒；撤销只撤本次新建的规则', () async {
      final c = await cards.writeCard('烦死了。烦死了。', autoAnalyze: false);
      final a = await candidate(c, '烦死了。'), b = await candidate(c, '烦死了。', nth: 1);
      final u = await t.reject(a, expectedRevision: 1);
      expect([(await cand(a))['state'], (await cand(b))['state']], ['rejected', 'rejected']);
      expect(await count('thought_rejections'), 1);
      await t.undo(u);
      expect([(await cand(a))['state'], (await cand(b))['state']], ['open', 'open']);
      expect(await s.q('SELECT 1 FROM thought_rejections WHERE revoked_utc_ms IS NULL'), isEmpty);
      // 规则已存在（同卡同文早被拒过）时再拒一条新出现的候选：不新建规则，撤销也不动已有规则
      await t.reject(a, expectedRevision: 3);
      final again = await candidate(c, '烦死了。', id: 'again');
      final u2 = await t.reject(again, expectedRevision: 1);
      expect(u2.createdRejection, isNull);
      await t.undo(u2);
      expect(await s.q('SELECT 1 FROM thought_rejections WHERE revoked_utc_ms IS NULL'), hasLength(1));
      expect((await cand(again))['state'], 'open');
    });
  });

  group('撤销回执', () {
    test('之后又改过：撤销拒绝；来源卡改过后撤销收下：想法删掉，候选不重开为可操作', () async {
      final c = await cards.writeCard('原来如此。', autoAnalyze: false);
      final k = await candidate(c, '原来如此。');
      final (id, u) = await t.accept(k, expectedRevision: 1);
      await t.edit(id, expectedRevision: 1, body: '原来如此！');
      await expectLater(t.undo(u), rejectedWith('later_changes'));
      expect(u.used, isFalse);

      final c2 = await cards.writeCard('学会了拒绝。', autoAnalyze: false);
      final k2 = await candidate(c2, '学会了拒绝。');
      final (id2, u2) = await t.accept(k2, expectedRevision: 1);
      await cards.editCard(c2, '学会了拒绝别人。', expectedRevision: 1);
      await t.undo(u2);
      expect(await s.q('SELECT 1 FROM thoughts WHERE id=?', [id2]), isEmpty);
      expect(await cand(k2), allOf(containsPair('state', 'invalidated'), containsPair('invalid_reason', 'edited')));
      await expectLater(t.undo(u2), rejectedWith('already_undone'));
    });

    test('提交钩子失败：撤销整笔回滚、回执没被消费，之后能再撤销', () async {
      final (id, u) = await t.write('想法', logicalDate: '2026-11-28');
      var fail = true;
      final failing = ThoughtCommands(Store(db, clock, newId: sequentialIds('f'), beforeCommit: [(_) async { if (fail) throw StateError('钩子失败'); }]));
      await expectLater(failing.undo(u), throwsStateError);
      expect(u.used, isFalse);
      expect(await s.q('SELECT 1 FROM thoughts WHERE id=?', [id]), hasLength(1));
      fail = false;
      await failing.undo(u);
      expect(u.used, isTrue);
      expect(await s.q('SELECT 1 FROM thoughts WHERE id=?', [id]), isEmpty);
    });
  });
}
