import 'dart:async';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/legacy/extraction/src/ai/extract_v3_assets.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/corrections.dart';
import 'package:zizhuan_core/legacy/threads/src/commands/threads.dart';
import 'package:zizhuan_core/legacy/extraction/src/corrections/undo.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/search/src/search.dart';
import 'package:zizhuan_core/legacy/extraction/src/pipeline/runner.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

import '../legacy/extraction/pipeline_test.dart' show FakeExtractor, fakeV3;
import 'package:zizhuan_core/assembly/assembly.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late ThreadCommands threads;
  late CorrectionCommands corrections;
  late UndoCommands undo;
  late FakeExtractor extractor;
  late Runner runner;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(
      db,
      FakeClock(DateTime.utc(2026, 11, 19, 12).millisecondsSinceEpoch),
      newId: sequentialIds('search'),
    );
    cards = cardCommands(s);
    threads = ThreadCommands(s);
    corrections = CorrectionCommands(s);
    undo = UndoCommands(s);
    extractor = FakeExtractor();
    runner = Runner(s, extractor, extractV3Schema);
  });
  tearDown(() => db.close());

  Future<String> publish(
    String text, {
    String? summary,
    bool one = false,
  }) async {
    final card = await cards.writeCard(text);
    extractor.script.add((content) {
      final raw = fakeV3(content);
      if (one) {
        raw['segments'] = [
          {'text': content},
        ];
        raw['events'] = [(raw['events'] as List).first];
      }
      if (summary != null) {
        ((raw['events'] as List).first as Map)['summary'] = summary;
      }
      return (error: null, raw: raw);
    });
    expect(await runner.runNext(), RunResult.done);
    return card;
  }

  Future<String> key(String card) async =>
      (await s.q(
            'SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal',
            [card],
          )).first['event_key']
          as String;
  Future<List<SearchHit>> find(String query, String kind) =>
      searchIndex(s, query, kinds: {kind});
  Future<String> threadBody(String thread) async =>
      (await s.q(
            "SELECT body_raw FROM search_index WHERE kind='thread' AND owner_id=?",
            [thread],
          )).single['body_raw']
          as String;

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

  test('BM25 升序及 kinds / limit；摘要命中合并回卡片组', () async {
    final card = await publish('投了一封简历。', summary: '暑期实习');
    await cards.writeCard('暑期实习 暑期实习', autoAnalyze: false);
    final hits = await searchIndex(s, '实习');
    expect(hits.map((h) => h.kind), containsAll(['card', 'event']));
    for (var i = 1; i < hits.length; i++) {
      expect(hits[i].score, greaterThanOrEqualTo(hits[i - 1].score));
    }
    expect(
      await searchIndex(s, '实习', kinds: {'event'}, limit: 1),
      hasLength(1),
    );
    final result = await searchAll(s, '暑期');
    expect(result.cards.map((c) => c.id), contains(card));
    expect(result.cards.first.recordDate, '2026-11-19');
  });

  test('发布后索引摘要；编辑立即移除旧事件，重识别、删除恢复与彻底删除同步', () async {
    final card = await publish('今天整理资料。', summary: '准备论文');
    expect(await find('论文', 'event'), hasLength(1));
    await cards.editCard(card, '今天练习吉他。', expectedRevision: 1);
    expect(await find('论文', 'event'), isEmpty);
    expect(await find('吉他', 'card'), hasLength(1));
    extractor.script.add((text) {
      final raw = fakeV3(text);
      ((raw['events'] as List).single as Map)['summary'] = '学习乐理';
      return (error: null, raw: raw);
    });
    expect(await runner.runNext(), RunResult.done);
    expect(await find('乐理', 'event'), hasLength(1));
    await cards.deleteCard(card);
    expect(await find('吉他', 'card'), isEmpty);
    expect(await find('乐理', 'event'), isEmpty);
    await cards.restoreCard(card);
    expect(await find('吉他', 'card'), hasLength(1));
    expect(await find('乐理', 'event'), hasLength(1));
    await cards.deleteCard(card);
    await cards.purgeCard(card);
    expect(
      await s.q("SELECT 1 FROM search_index WHERE kind IN ('card','event')"),
      isEmpty,
    );
  });

  test('拆合、改摘要与每次撤销都同步事件及所归事件线文档', () async {
    const text = '准备开题，寻找实习。';
    final card = await publish(text, summary: '准备开题和找工作', one: true);
    final event = await key(card), thread = await threads.createThread('长期事项');
    await threads.linkThread(event, thread);
    final split = await corrections.splitEvent(card, event, text.indexOf('寻找'));
    expect(await find('寻找', 'event'), hasLength(1));
    final rows = await s.q(
      'SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal',
      [card],
    );
    final right = rows.last['event_key'] as String;
    final summary = await corrections.overrideSummary(card, right, '企业招聘');
    expect(await find('企业', 'event'), hasLength(1));
    expect(await find('寻找', 'event'), isEmpty);
    await undo.undo(summary);
    expect(await find('寻找', 'event'), hasLength(1));
    final merge = await corrections.mergeWithNext(card, event);
    expect(await find('寻找', 'event'), isEmpty);
    await undo.undo(merge);
    expect(await find('寻找', 'event'), hasLength(1));
    await undo.undo(split);
    expect(await find('寻找', 'event'), isEmpty);
    expect(await threadBody(thread), contains('准备开题和找工作'));
    final change = await corrections.overrideSummary(card, event, '科研申请');
    expect(await threadBody(thread), contains('科研申请'));
    expect(await threadBody(thread), isNot(contains('准备开题和找工作')));
    await undo.undo(change);
    expect(await threadBody(thread), contains('准备开题和找工作'));
  });

  test('人物名字 / 别名、撤销、归档与合并状态；别名命中也带出提到本人的卡片', () async {
    final card = await publish('乔宁来实验室了。');
    // 补已确认人物与提及，和确认命令写入同样的源表；后续编辑走公开命令。
    await s.tx(() async {
      await s.x(
        "INSERT INTO people(id,display_name,palette_id,confirmed_utc_ms) VALUES ('p','乔宁',2,?)",
        [s.now],
      );
      await s.x(
        "INSERT INTO card_people(id,card_id,card_revision,run_id,segment,evidence_key,person_id,surface,descriptor,role,source) "
        "SELECT 'm',card_id,source_revision,source_run_id,ordinal,event_key,'p','乔宁','','participant','user' FROM events WHERE event_key=?",
        [await key(card)],
      );
    });
    final people = peopleCommands(s);
    final edit = await people.editPerson('p', name: '乔宁宁', addAliases: ['阿宁']);
    expect((await searchAll(s, '阿宁')).people.single.name, '乔宁宁');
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

  test('事件线别名、归入 / 移出、归档及撤销同步', () async {
    final thread = await threads.createThread('课题研究', aliases: ['实验项目']);
    expect((await searchAll(s, '实验项目')).threads.single.id, thread);
    final edit = await threads.editThread(
      thread,
      name: '科研项目',
      addAliases: ['量子工程'],
    );
    expect(await find('研究', 'thread'), isEmpty);
    expect(await find('量子', 'thread'), hasLength(1));
    await undo.undo(edit);
    expect(await find('量子', 'thread'), isEmpty);
    final card = await publish('整理仪器。', summary: '光谱测量');
    final link = await threads.linkThread(await key(card), thread);
    expect(await threadBody(thread), contains('光谱测量'));
    final unlink = await threads.unlinkThread(await key(card), thread);
    expect(await threadBody(thread), isNot(contains('光谱测量')));
    await undo.undo(unlink);
    expect(await threadBody(thread), contains('光谱测量'));
    await cards.deleteCard(card);
    expect(await threadBody(thread), isNot(contains('光谱测量')));
    await cards.restoreCard(card);
    expect(await threadBody(thread), contains('光谱测量'));
    await undo.undo(link);
    final archive = await threads.archiveThread(thread);
    expect(await find('实验项目', 'thread'), isEmpty);
    await undo.undo(archive);
    expect(await find('实验项目', 'thread'), hasLength(1));
  });

  test('事件线文档恰好保留最近20件有效归入事件的摘要', () async {
    final thread = await threads.createThread('连续记录');
    for (var chunk = 0; chunk < 2; chunk++) {
      final start = chunk == 0 ? 0 : 11, count = chunk == 0 ? 11 : 10;
      final text = List.generate(count, (i) => '记录第${start + i}件。').join();
      final card = await cards.writeCard(
        text,
        inputUtcMs: s.now - (chunk == 0 ? 1000 : 0),
      );
      extractor.script.add((content) {
        final raw = fakeV3(content);
        final events = (raw['events'] as List).cast<Map>();
        for (var i = 0; i < events.length; i++) {
          events[i]['summary'] = start + i == 0
              ? '最早的特殊内容'
              : '近期事项${start + i}';
        }
        return (error: null, raw: raw);
      });
      expect(await runner.runNext(), RunResult.done);
      final keys = (await s.q(
        'SELECT event_key FROM events WHERE card_id=? ORDER BY ordinal',
        [card],
      )).map((e) => e['event_key'] as String).toList();
      await threads.linkThreadMany(keys, thread, expectedRevision: 1);
    }
    final body = await threadBody(thread);
    expect(body.split('\n'), hasLength(20));
    expect(body, isNot(contains('最早的特殊内容')));
    expect(body, contains('近期事项20'));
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
