// 大事页"跟 AI 说"（ai-roles §6.3）：发给模型的上下文、模型输出的校验、按用户的意思挂上 / 移出与整轮撤销。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/time/src/ai/event_link_chat.dart';
import 'package:zizhuan_core/time/src/commands/big_events.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 12, 6).millisecondsSinceEpoch));
    await s.x("INSERT INTO big_events (id,name,note,status,started_date,color_argb,sort_order,created_utc_ms,updated_utc_ms) VALUES "
        "('ev','写毕业论文','硕士论文','active','2026-11-02',4283215696,0,0,0)");
    for (final (id, date, hour, text) in [
      ('old', '2026-10-20', 2, '十月就开始想论文题目了。'), // 大事开始之前，但已挂着
      ('a', '2026-11-02', 13, '晚上改论文第三章。'),
      ('b', '2026-11-04', 1, '上午帮小陈调了一上午设备。'),
      ('c', '2026-11-05', 2, '第三章重写了一半。'),
      ('pre', '2026-10-25', 2, '和许岚吃饭。'), // 大事开始之前，没挂：不发
    ]) {
      final at = DateTime.parse('${date}T00:00:00Z').add(Duration(hours: hour)).millisecondsSinceEpoch;
      await s.x("INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, analysis_state, "
          "created_utc_ms, updated_utc_ms) VALUES (?, ?, ?, 'Asia/Shanghai', 480, ?, 240, 'done', 0, 0)", [id, text, at, date]);
    }
    Future<void> link(String card, String source, String state) => s.x(
        'INSERT INTO card_event_links (card_id,big_event_id,source,state,basis_card_revision,created_utc_ms,updated_utc_ms) VALUES (?,?,?,?,1,0,0)',
        [card, 'ev', source, state]);
    await link('old', 'migrated', 'linked');
    await link('b', 'ai', 'linked');
    await link('c', 'ai', 'removed');
  });
  tearDown(() => db.close());

  Future<Map<String, String>> links() async => {
        for (final r in await s.q("SELECT card_id, source, state FROM card_event_links WHERE big_event_id='ev' ORDER BY card_id"))
          r['card_id'] as String: '${r['source']} ${r['state']}',
      };

  test('上下文：大事、它期间的卡片和已挂着的（按时间，标明挂没挂）、对话记录', () async {
    final ctx = (await readEventChatContext(s, 'ev', today: '2026-12-06', tz: 'Asia/Shanghai'))!;
    expect(ctx.userMessage([(true, '帮别人调设备的不算'), (false, '好的，移出了 11 月 4 日那张。'), (true, '11 月 5 日那张其实算')]), '''大事：写毕业论文（进行中，2026-11-02 开始；说明：硕士论文）
卡片（编号 日期 时间 · 挂没挂：原文）：
[k1] 10月20日 10:00 · 已挂：十月就开始想论文题目了。
[k2] 11月2日 21:00 · 没挂：晚上改论文第三章。
[k3] 11月4日 9:00 · 已挂：上午帮小陈调了一上午设备。
[k4] 11月5日 10:00 · 没挂：第三章重写了一半。
对话：
我：帮别人调设备的不算
你：好的，移出了 11 月 4 日那张。
我：11 月 5 日那张其实算''');
  });

  test('模型输出：编号不对的丢掉，已挂的不再挂、没挂的不用移出；数组被写成字符串先解开；结构不对返回 null', () async {
    final ctx = (await readEventChatContext(s, 'ev', today: '2026-12-06', tz: 'Asia/Shanghai'))!;
    final t = resolveEventChat({'reply': ' 改好了 ', 'link': ['k2', 'k1', 'k9'], 'unlink': '["k3","k4"]'}, ctx)!;
    expect({'reply': t.reply, 'link': t.link, 'unlink': t.unlink}, {'reply': '改好了', 'link': ['a'], 'unlink': ['b']});
    expect(resolveEventChat({'reply': '你指的是哪几天？'}, ctx), isNull);
  });

  test('挂上（新建、移出过的改回）与移出记为用户的结果；一轮一次撤销；没有变化不记', () async {
    final cmds = BigEventCommands(s);
    final u = (await cmds.applyChatLinks('ev', link: ['a', 'c', 'old'], unlink: ['b']))!;
    expect(await links(), {'a': 'user linked', 'b': 'ai removed', 'c': 'user linked', 'old': 'migrated linked'});
    expect(await cmds.applyChatLinks('ev', link: ['a'], unlink: ['pre']), isNull);
    await cmds.undo(u);
    expect(await links(), {'b': 'ai linked', 'c': 'ai removed', 'old': 'migrated linked'});
  });
}
