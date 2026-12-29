// 自画像和一路走来（docs/autobiography-plan.md §7.3 B–D）：材料；核对（每条 trait 要有不同日子的两处、别人的话一字不差、认识的人）；第一次够了才写、
// 以后每周日写、每月留一版；定稿的阶段再跑一字不变，最后一段续写、转段时定稿；用户改名、改开头、合并能撤销，AI 续写过就撤销不了；
// 请求期间用户改过阶段就不发布、重新排；彻底删卡把原话去掉；聊聊自己。人物和经历全部虚构。
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/people/src/chat/chat_session.dart';
import 'package:zizhuan_core/people/src/chat/person_chat.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_jobs.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_read.dart';
import 'package:zizhuan_core/people/src/portrait/portrait_runner.dart';
import 'package:zizhuan_core/people/src/self/chapters.dart';
import 'package:zizhuan_core/people/src/self/self_check.dart';
import 'package:zizhuan_core/people/src/self/self_input.dart';
import 'package:zizhuan_core/people/src/self/self_read.dart';

import '../support/fake_task_model.dart';

const tz = 'Asia/Shanghai';

Map<String, Object?> trait(String title, String text, List<String> ids, {String lens = 'look'}) => {'lens': lens, 'title': title, 'text': text, 'ids': ids};
Map<String, Object?> chapter(String title, String from, String to, {String text = '那阵子的事。', List<String> people = const [], List<String> ids = const ['m1']}) =>
    {'title': title, 'from': from, 'to': to, 'text': text, 'people': people, 'ids': ids};

ModelReply self({List<Map<String, Object?>>? traits, List<Map<String, Object?>> heavy = const [], List<Map<String, Object?>> chapters = const [], List<Map<String, Object?>> voices = const [], String now = '你在等开张。'}) => (
      error: null,
      raw: {
        'now': {'text': now, 'ids': ['m1']},
        'heavy': heavy,
        'traits': traits ?? [trait('话在回来路上才想好', '开会时你没争，回来才想好怎么说（m1、m4）。', ['m1', 'm4'])],
        'with': [
          {'person': '程野', 'text': '在他面前你敢说想。', 'ids': ['m2']},
          {'person': '路人', 'text': '不认识。', 'ids': ['m2']},
        ],
        'voices': voices,
        'change': [{'from': '什么都不说', 'to': '开口了', 'turn': '12 月 3 日那次谈话', 'ids': ['m1']}],
        'chapters': chapters,
        'unsure': ['家里怎么看'],
      },
    );

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late FakeTaskModel fake;
  late PersonPortraitRunner runner;
  var heavyDay = ''; // 这一天那条分量是 5

  setUp(() async {
    heavyDay = '';
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 11, 28, 1).millisecondsSinceEpoch); // 上海 11-28（周六）09:00
    s = assembledStore(db, clock, newId: sequentialIds('r'));
    fake = FakeTaskModel('fable');
    runner = personPortraitRunner(s, null, selfModel: fake, tzName: tz);
    await s.x("INSERT INTO people (id, display_name, palette_id, is_self, confirmed_utc_ms) VALUES ('me','我',0,1,1), ('pa','程野',1,0,1)");
  });
  tearDown(() => db.close());

  /// 每天一张卡、账上一条和"我"有关的（从 [from] 起 [n] 天；第三天那条是师父说的）。返回卡片 id。
  Future<List<String>> days(String from, int n) async {
    final out = <String>[];
    for (var i = 0; i < n; i++) {
      final d = dayAfter(from, i), c = await cardCommands(s).writeCard('$d 的原话，师父说你看稿子最细。', autoAnalyze: false, inputUtcMs: DateTime.parse('${d}T04:00:00Z').millisecondsSinceEpoch);
      await s.x("INSERT INTO notes (id,logical_date,card_id,about,kind,text,quote,with_json,weight,detail_json,created_utc_ms) VALUES (?,?,?,'event',?,?,?,'[\"pa\"]',?,?,1)", ['n$d', d, c, i == 2 ? 'said' : 'happen', '$d 你有点累', '$d 的原话，师父说你看稿子最细', d == heavyDay ? 5 : 2, jsonEncode({'who': i == 2 ? ['师父'] : ['me'], 'to': i == 2 ? ['me'] : ['pa'], if (d == heavyDay) 'guess': '师父是客气'})]);
      out.add(c);
    }
    await s.x('DELETE FROM relation_days');
    return out;
  }

  Future<JobRunResult?> write(ModelReply r) async {
    fake.replies.add(r);
    expect(await enqueueSelfPortrait(s, tzName: tz, force: true), isTrue);
    return runner.runNext();
  }

  Future<List<String>> road() async => [for (final c in await readChapters(s)) '${c.from}~${c.to ?? ''}|${c.title}|${c.sealed ? '定' : '续'}'];

  test('材料：逐日条目、涉及的人、大事、说过的、说不对的；条目太少不写；指纹只随条目和你说的变', () async {
    await days('2026-11-01', 2);
    expect((await readSelfInput(s, tzName: tz))!.enough, isFalse);
    expect(await enqueueSelfPortrait(s, tzName: tz, force: true), isFalse);
    await days('2026-11-03', 10);
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','关系','高中同学',0,1)");
    final x = (await readSelfInput(s, tzName: tz))!;
    expect(x.message, startsWith('认识的人：\n- 程野：高中同学\n\n大事：没有\n\n账（12 天、12 件，2026-11-01 到 2026-11-12）：\n'
        '[m1] 2026-11-01 分量2 亲历｜你 → 程野｜2026-11-01 你有点累｜原话：「2026-11-01 的原话，师父说你看稿子最细」\n'));
    expect([x.enough, x.start, x.last], [true, '2026-11-01', '2026-11-12']);
    await PersonChatCommands(s).appendTurn('me', user: '最先知道的是许念', ai: '好', model: 'm', notes: ['最先知道你要走的是许念']);
    await revokePortraitItem(s, 'me', '你很懒');
    final y = (await readSelfInput(s, tzName: tz))!;
    expect(y.message, allOf(contains('你亲口说过的：\n[u1] 2026-11-28 最先知道你要走的是许念'), contains('不要换个说法再写）：\n- 你很懒')));
    expect([y.hash == x.hash, y.own == x.own], [false, false]);
  });

  test('核对：trait 要两处不同日子；别人的话要真是别人说的、一字不差；人要认识；划掉的不要；正文清编号；没有合格的要返修', () async {
    await days('2026-11-01', 12);
    final x = (await readSelfInput(s, tzName: tz))!;
    final r = checkSelf(self(traits: [
      trait('话在回来路上才想好', '开会时你没争（m1、m4）。', ['m1', 'm4']),
      trait('只有一天', '就一次。', ['m1', 'm1']),
      trait('划掉过', '说过不对的。', ['m1', 'm2']),
    ], voices: [
      {'who': '师父', 'quote': '师父说你看稿子最细', 'id': 'm3'},
      {'who': '师父', 'quote': '你最棒', 'id': 'm3'},
      {'who': '师父', 'quote': '看稿子最细', 'id': 'm3'}, // 没说到你
      {'who': '自己', 'quote': '师父说你看稿子最细', 'id': 'm4'}, // 是你自己说的，不算别人说你
    ], chapters: [
      chapter('后来', '2026-11-08', '2026-11-12', people: ['程野', '路人']),
      chapter('起头', '2026-11-03', '2026-11-05'),
      chapter('还没到的日子', '2026-12-08', '2026-12-12'),
    ]).raw, x, struck: {'说过不对的。'});
    expect(r.structural, isEmpty);
    final p = r.draft!.portrait;
    expect(p['traits'], [{'kind': 'look', 'title': '话在回来路上才想好', 'text': '开会时你没争。', 'basis': [
      for (final d in ['2026-11-01', '2026-11-04']) {'card': x.lines[d == '2026-11-01' ? 'm1' : 'm4']!.card, 'date': d, 'quote': '$d 的原话，师父说你看稿子最细'},
    ]}]);
    expect([for (final w in p['with'] as List) (w as Map)['person']], ['pa']);
    expect([for (final v in p['voices'] as List) (v as Map)['text']], ['师父说你看稿子最细']);
    // 第一段从起点开始，还没到的日子不要
    expect([for (final c in r.draft!.chapters) '${c.from}|${c.title}|${c.people}'], ['2026-11-01|起头|[]', '2026-11-08|后来|[pa]']);
    expect(checkSelf(self(traits: [trait('只有一天', '就一次。', ['m1'])], now: '').raw, x).structural, hasLength(2));
  });

  test('一直放在心上的事：带上后来连着它的、只是你猜的（账上有猜测才留）；★ 的没写到就说', () async {
    heavyDay = '2026-11-05';
    await days('2026-11-01', 12);
    final x = (await readSelfInput(s, tzName: tz))!;
    Map<String, Object?> heavy(String title, List<String> ids) => {'title': title, 'text': '那天的事（m5）。', 'touches': '后来你不太说话', 'guess': '他是客气', 'ids': ids};
    expect(checkSelf(self().raw, x).wants.single, contains('m5（2026-11-05 你有点累）'));
    final r = checkSelf(self(heavy: [heavy('师父那句话', ['m5']), heavy('别的', ['m6']), heavy('没依据', [])]).raw, x);
    expect(r.wants, isEmpty);
    expect([for (final h in r.draft!.portrait['heavy'] as List) [(h as Map)['title'], h['text'], h['touches'], h['guess']]], [['师父那句话', '那天的事。', '后来你不太说话', '他是客气'], ['别的', '那天的事。', '后来你不太说话', null]]);
    await write(self(heavy: [heavy('师父那句话', ['m5'])]));
    expect((await readSelfPortrait(s))!.heavy.single.guess, '他是客气');
    expect((await readSelfInput(s, tzName: tz))!.message, contains('"heavy":[{"title":"师父那句话"'));
    // 依据的账重记过了：旧的那几条不带，免得改对了又被抄错
    await s.x("UPDATE notes SET quote='重记过的原话' WHERE logical_date='2026-11-05'");
    expect((await readSelfInput(s, tzName: tz))!.message, contains('"heavy":[]'));
  });

  test('一路走来写了别的日子的事：程序认得出来，校对时告诉它；认识的人带上性别', () async {
    await days('2026-11-01', 12);
    await s.x("INSERT INTO person_fields (id,person_id,label,value,position,created_utc_ms) VALUES ('f1','pa','性别','女',0,1)");
    final input = (await readSelfInput(s, tzName: tz))!, c = checkSelf(self(chapters: [
      chapter('搬进来', '2026-11-01', '2026-11-05', ids: ['m1', 'm9']),
      chapter('开始开店', '2026-11-06', '2026-11-12', ids: ['m6']),
    ]).raw, input);
    expect(c.dropped, contains('一路走来「搬进来」是 2026-11-01 到 2026-11-05，却写了 2026-11-09 的事'));
    expect([for (final b in c.draft!.chapters.first.basis) b.date], ['2026-11-01']);
    expect(c.dropped.where((d) => d.contains('开始开店')), isEmpty);
    expect(input.message, contains('- 程野（女）'));
  });

  test('写一版：存成当月的；定稿的阶段再写一次一字不变，最后一段续写、转进新的一段时定稿；你起的名字不动；下个月另起一版', () async {
    await days('2026-11-01', 12);
    expect(await write(self(chapters: [chapter('没说出口的想', '2026-11-01', '2026-11-05'), chapter('三万块', '2026-11-06', '2026-11-12')])), JobRunResult.done);
    expect(fake.calls.single.single['content'], isNot(contains('上一版自画像')));
    expect(await road(), ['2026-11-01~2026-11-05|没说出口的想|定', '2026-11-06~|三万块|续']);
    final me = (await readSelfPortrait(s))!;
    expect([me.month, me.now!.text, me.traits.single.title, me.withPeople.single.title, me.changes.single.turn, me.unsure], ['2026-11', '你在等开张。', '话在回来路上才想好', '程野', '12 月 3 日那次谈话', ['家里怎么看']]);
    await ChapterCommands(s).rename((await readChapters(s)).last.id, '钱的事');
    await days('2026-11-13', 10);
    clock.advance(const Duration(days: 5)); // 12-03
    expect(await write(self(chapters: [
      chapter('又写了一遍旧的', '2026-11-01', '2026-11-05'),
      chapter('模型起的名字', '2026-11-06', '2026-11-15', text: '续写完整了。'),
      chapter('说了那句话', '2026-11-16', '2026-11-22'),
    ])), JobRunResult.done);
    expect(fake.calls.last.single['content'], allOf(contains('已经写好的阶段（不要重写，也不要再输出）：\n- 2026-11-01 到 2026-11-05「没说出口的想」：那阵子的事。'),
        contains('接着写的起点：2026-11-06。没写完的这一段现在是「钱的事」'), contains('"title":"话在回来路上才想好"')));
    expect(await road(), ['2026-11-01~2026-11-05|没说出口的想|定', '2026-11-06~2026-11-15|钱的事|定', '2026-11-16~|说了那句话|续']);
    expect((await readChapters(s))[1].text, '续写完整了。');
    expect(await selfPortraitMonths(s), ['2026-12', '2026-11']);
    expect((await readSelfPortrait(s, month: '2026-11'))!.atUtcMs, lessThan((await readSelfPortrait(s))!.atUtcMs));
  });

  test('改名、改开头、合并都能撤销；改到界外不行；AI 续写过以后再撤销会说变了，不会重叠', () async {
    await days('2026-11-01', 12);
    await write(self(chapters: [chapter('一', '2026-11-01', '2026-11-04'), chapter('二', '2026-11-05', '2026-11-08'), chapter('三', '2026-11-09', '2026-11-12')]));
    final c = ChapterCommands(s), undo = undoCommands(s), before = await road();
    Future<String> id(int i) async => (await readChapters(s))[i].id;
    final moved = await c.moveStart(await id(1), '2026-11-03');
    expect(await road(), ['2026-11-01~2026-11-02|一|定', '2026-11-03~2026-11-08|二|定', '2026-11-09~|三|续']);
    await undo.undo(moved);
    final merged = await c.mergeIntoPrevious(await id(1));
    expect(await road(), ['2026-11-01~2026-11-08|一|定', '2026-11-09~|三|续']);
    expect((await readChapters(s)).first.text, '那阵子的事。\n那阵子的事。');
    await undo.undo(merged);
    expect(await road(), before);
    for (final (i, d) in [(0, '2026-11-02'), (1, '2026-11-01'), (1, '2026-11-09')]) {
      await expectLater(c.moveStart(await id(i), d), throwsA(isA<CommandRejected>()));
    }
    await expectLater(c.mergeIntoPrevious(await id(0)), throwsA(isA<CommandRejected>()));
    final named = await c.rename(await id(2), '最后');
    await days('2026-11-13', 2);
    await write(self(chapters: [chapter('模型的', '2026-11-09', '2026-11-14')]));
    expect((await road()).last, '2026-11-09~|最后|续');
    await expectLater(undo.undo(named), throwsA(isA<CommandRejected>()));
    expect((await road()).length, 3);
  });

  test('请求期间你改过阶段：这次不发布，重新排上', () async {
    await days('2026-11-01', 12);
    await write(self(chapters: [chapter('一', '2026-11-01', '2026-11-12')]));
    await days('2026-11-13', 2);
    expect(await enqueueSelfPortrait(s, tzName: tz, force: true), isTrue);
    final late = _Renaming(fake..replies.addAll([self(chapters: [chapter('模型的', '2026-11-01', '2026-11-14')]), self()]), () async => ChapterCommands(s).rename((await readChapters(s)).single.id, '我起的'));
    final r = personPortraitRunner(s, null, selfModel: late, tzName: tz);
    expect(await r.runNext(), JobRunResult.superseded);
    expect(await road(), ['2026-11-01~|我起的|续']);
    expect(await r.runNext(), JobRunResult.done);
  });

  test('什么时候写：第一次够了就写；以后到周日 23 点那次、内容变了才写', () async {
    Future<bool> due() async => selfPortraitDue(s, (await readSelfInput(s, tzName: tz))!, tzName: tz);
    await days('2026-11-01', 12);
    expect(await due(), isTrue);
    await write(self());
    await days('2026-11-13', 3);
    expect(await due(), isFalse); // 周六，还没到周日
    clock.advance(const Duration(days: 1, hours: 13, minutes: 59)); // 周日 22:59
    expect(await due(), isFalse);
    clock.advance(const Duration(minutes: 2)); // 23:01
    expect(await due(), isTrue);
    await write(self());
    clock.advance(const Duration(days: 7));
    expect(await due(), isFalse); // 没有新的
    await days('2026-11-20', 1);
    expect(await due(), isTrue);
  });

  test('划掉的不再显示；依据：卡片删了不列，正文改了给开头几句；彻底删卡把原话去掉', () async {
    final cards = await days('2026-11-01', 12);
    await write(self(chapters: [chapter('一', '2026-11-01', '2026-11-12')]));
    final basis = (await readSelfPortrait(s))!.traits.single.basis;
    expect([for (final b in await shownBasis(s, basis)) b.quote], ['2026-11-01 的原话，师父说你看稿子最细', '2026-11-04 的原话，师父说你看稿子最细']);
    await cardCommands(s).editCard(cards[0], '改过的正文。', expectedRevision: 1);
    await cardCommands(s).deleteCard(cards[3]);
    expect([for (final b in await shownBasis(s, basis)) b.quote], ['改过的正文。']);
    await cardCommands(s).purgeCard(cards[3]);
    expect((await readSelfPortrait(s))!.traits.single.basis, hasLength(1));
    await cardCommands(s).deleteCard(cards[0]);
    await cardCommands(s).purgeCard(cards[0]);
    expect((await readChapters(s)).single.basis, isEmpty);
    await revokePortraitItem(s, 'me', '开会时你没争，回来才想好怎么说。');
    expect((await readSelfPortrait(s))!.traits, isEmpty);
  });

  test('聊聊自己：材料是条目和自画像，记下的进下一版；没有资料建议；"我"不会混进别人的画像名单', () async {
    await days('2026-11-01', 12);
    await write(self());
    final talk = FakeTaskModel('chat')..replies.add((error: null, raw: {'reply': '你先告诉了许念。', 'remember': ['最先知道你要走的是许念'], 'fields': [{'label': '关系', 'value': '自己'}]}));
    final r = await askPersonChat(s, 'me', '最先知道的其实是许念', chat: talk, tzName: tz);
    expect([r.reply, r.notes, r.fields], ['你先告诉了许念。', ['最先知道你要走的是许念'], isEmpty]);
    expect(talk.calls.single.single['content'], allOf(contains('账（12 天、12 件'), contains('现在的自画像'), contains('- 话在回来路上才想好：'), contains('我刚说：最先知道的其实是许念')));
    expect((await readSelfInput(s, tzName: tz))!.message, contains('[u1] 2026-11-28 最先知道你要走的是许念'));
    expect(await portraitCandidates(s), ['pa']);
    expect(jsonDecode((await s.q('SELECT portrait_json FROM self_portraits')).single['portrait_json'] as String), containsPair('v', 2));
  });
}

/// 收到请求时先做一件事（模拟用户在请求期间动手）。
class _Renaming implements FakeTaskModel {
  _Renaming(this.inner, this.meanwhile);
  final FakeTaskModel inner;
  Future<Object?> Function()? meanwhile;
  @override
  Future<ModelReply> request(List<Map<String, Object?>> messages, {required Future<void> Function() beforeRequest}) async {
    final m = meanwhile;
    meanwhile = null;
    await m?.call();
    return inner.request(messages, beforeRequest: beforeRequest);
  }

  @override
  bool get hasCredentials => true;
  @override
  String get model => inner.model;
  @override
  dynamic noSuchMethod(Invocation i) => super.noSuchMethod(i);
}
