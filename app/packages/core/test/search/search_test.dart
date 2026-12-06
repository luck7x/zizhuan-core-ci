import 'dart:async';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/time/src/commands/big_events.dart';
import 'package:zizhuan_core/undo/src/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../support/people_source.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/search/src/search_index_store.dart' show searchKinds;

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late UndoCommands undo;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('search'),
    );
    cards = cardCommands(s);
    undo = UndoCommands(s);
  });
  tearDown(() => db.close());

  Future<List<SearchHit>> find(String query, String kind) =>
      searchIndex(s, query, kinds: {kind});

  test('写卡即搜；二字、单字、拉丁、全角与特殊字符均按字面安全查询', () async {
    final id = await cards.writeCard(
      '和乔宁找实习，练习 Guitar42。预算 50%_ "星*号"。',
      autoAnalyze: false,
    );
    for (final query in [
      '乔宁',
      '实习',
      '乔',
      'guitar42',
      'ＧＵＩＴＡＲ４２',
      '%',
      '_',
      '*',
      '"',
    ]) {
      expect(
        (await find(query, 'card')).map((h) => h.id),
        contains(id),
        reason: query,
      );
    }
    expect(await find('不存在', 'card'), isEmpty);
    expect(await searchIndex(s, '实习', kinds: {}), isEmpty);
    expect(await searchIndex(s, '实习', limit: 0), isEmpty);
    expect(await searchIndex(s, '   '), isEmpty);
    await cards.writeCard('普通记录没有特殊标点', autoAnalyze: false);
    expect(await find('%', 'card'), hasLength(1), reason: '% 不成为 LIKE 通配符');
    expect(await find('_', 'card'), hasLength(1), reason: '_ 不成为 LIKE 通配符');
    expect(await find('" OR *', 'card'), isEmpty, reason: '不允许 FTS 运算符注入');
  });

  test('BM25 升序及 kinds / limit；结果分卡片和人物两组', () async {
    final card = await cards.writeCard('投了一封暑期实习的简历。', autoAnalyze: false);
    await cards.writeCard('暑期实习 暑期实习', autoAnalyze: false);
    await s.x("INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p','实习带教',0,1)");
    final hits = await searchIndex(s, '实习');
    expect(hits.map((h) => h.kind), unorderedEquals(['card', 'card', 'person']));
    for (var i = 1; i < hits.length; i++) {
      expect(hits[i].score, greaterThanOrEqualTo(hits[i - 1].score));
    }
    expect(await searchIndex(s, '实习', kinds: {'card'}, limit: 1), hasLength(1));
    final result = await searchAll(s, '暑期');
    expect(result.cards.map((c) => c.id), contains(card));
    expect(result.cards.first.recordDate, '2026-11-19');
    expect(result.people, isEmpty);
  });

  test('编辑、删除、恢复与彻底删除同步卡片文档', () async {
    final card = await cards.writeCard('今天整理资料。');
    expect(await find('资料', 'card'), hasLength(1));
    await cards.editCard(card, '今天练习吉他。', expectedRevision: 1);
    expect(await find('资料', 'card'), isEmpty);
    expect(await find('吉他', 'card'), hasLength(1));
    await cards.deleteCard(card);
    expect(await find('吉他', 'card'), isEmpty);
    await cards.restoreCard(card);
    expect(await find('吉他', 'card'), hasLength(1));
    await cards.deleteCard(card);
    await cards.purgeCard(card);
    expect(await s.q('SELECT 1 FROM search_index'), isEmpty);
  });

  test('退役的文档（事件、事件线）：残留的脏项只清掉索引，不让之后的提交失败', () async {
    for (final kind in ['event', 'thread']) {
      await db.customStatement("INSERT INTO search_dirty(kind,owner_id) VALUES ('$kind','old')");
      final card = await cards.writeCard('写$kind卡片', autoAnalyze: false);
      expect(await find(kind, 'card'), [isA<SearchHit>().having((h) => h.id, 'id', card)]);
      expect(await s.q('SELECT * FROM search_dirty'), isEmpty, reason: kind);
      expect(await s.q('SELECT 1 FROM search_index WHERE kind=?', [kind]), isEmpty);
    }
    expect(searchKinds, {'card', 'person'});
  });

  test('人物名字 / 别名、撤销、归档与合并状态；别名命中也带出提到本人的卡片', () async {
    final card = await cards.writeCard('乔宁来实验室了。');
    await s.tx(() async {
      await s.x(
        "INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p','乔宁',2,?)",
        [s.now],
      );
      await s.x(
        "INSERT INTO person_aliases(id,person_id,alias,alias_norm,source,created_utc_ms) VALUES ('a','p','乔宁','乔宁','user',?)",
        [s.now],
      );
    });
    await publishSource(s, card, extraction('乔宁来实验室了。', [person('p', '乔宁')], [[mention('p')]]));
    final people = peopleCommands(s);
    final edit = await people.editPerson('p', name: '乔宁宁', addAliases: ['阿宁']);
    expect((await searchAll(s, '阿宁')).people.single.name, '乔宁宁');
    expect((await searchAll(s, '阿宁')).cards.single.id, card);
    await cards.editCard(card, '乔宁来实验室聊了聊。', expectedRevision: 1);
    expect((await searchAll(s, '阿宁')).cards, isEmpty, reason: '改过还没重新认人：不按旧结果带出卡片');
    await publishSource(s, card, extraction('乔宁来实验室聊了聊。', [person('p', '乔宁')], [[mention('p')]]));
    expect((await searchAll(s, '阿宁')).cards.single.id, card);
    await undo.undo(edit);
    expect(await find('阿宁', 'person'), isEmpty);
    expect((await searchAll(s, '乔宁')).people.single.name, '乔宁');
    await s.x('UPDATE people SET archived_utc_ms=? WHERE id=?', [s.now, 'p']);
    expect(await find('乔宁', 'person'), isEmpty);
    await s.x('UPDATE people SET archived_utc_ms=NULL WHERE id=?', ['p']);
    expect(await find('乔宁', 'person'), hasLength(1));
    await s.x(
      "INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('keep','陆青',0,1)",
    );
    await s.x("UPDATE people SET merged_into='keep' WHERE id='p'");
    expect(await find('乔宁', 'person'), isEmpty);
  });

  test('大事：按名字和说明搜索（不进索引），软删的不出现；没有触发器再登记事件线', () async {
    final events = BigEventCommands(s);
    final (id, _) = await events.create('课题研究', note: '实验项目', color: 0xFF0F83DE, startedDate: '2026-11-19');
    expect([for (final x in (await searchAll(s, '实验')).bigEvents) x.id], [id]);
    expect([for (final x in (await searchAll(s, '课题')).bigEvents) '${x.name}|${x.status}'], ['课题研究|active']);
    expect((await searchAll(s, '  ')).bigEvents, isEmpty);
    await events.delete(id, expectedRevision: 1);
    expect((await searchAll(s, '课题')).bigEvents, isEmpty);
    expect(await s.q("SELECT name FROM sqlite_master WHERE type='trigger' AND sql LIKE '%thread%'"), isEmpty);
  });

  test('嵌套事务失败不污染索引；外层失败同时回滚源数据与 FTS 文档', () async {
    await s.tx(() async {
      await cards.writeCard('留下这条', autoAnalyze: false);
      try {
        await s.tx(() async {
          await cards.writeCard('不能留下', autoAnalyze: false);
          throw StateError('savepoint');
        });
      } on StateError {
        /* 只回滚子事务 */
      }
    });
    expect(await find('这条', 'card'), hasLength(1));
    expect(await find('不能', 'card'), isEmpty);
    await expectLater(
      s.tx(() async {
        await cards.writeCard('整个回滚', autoAnalyze: false);
        throw StateError('rollback');
      }),
      throwsStateError,
    );
    expect(await find('回滚', 'card'), isEmpty);
  });

  test('FTS 表纳入 Drift watch，提交后才能看到一致的新文档', () async {
    final table = db.allTables.singleWhere(
      (t) => t.actualTableName == 'search_index',
    );
    final values = <int>[];
    final ready = Completer<void>(), updated = Completer<void>();
    final sub = db
        .customSelect(
          'SELECT count(*) AS n FROM search_index',
          readsFrom: {table},
        )
        .watch()
        .listen((rows) {
          final count = rows.single.data['n'] as int;
          values.add(count);
          if (count == 0 && !ready.isCompleted) ready.complete();
          if (count == 1 && !updated.isCompleted) updated.complete();
        });
    addTearDown(sub.cancel);
    await ready.future.timeout(const Duration(seconds: 3));
    await cards.writeCard('实时搜索', autoAnalyze: false);
    await updated.future.timeout(const Duration(seconds: 3));
    expect(values.last, 1);
  });
}
