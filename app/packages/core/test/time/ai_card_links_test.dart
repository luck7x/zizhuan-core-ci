// AI 挂卡的更新规则（ai-roles §6.3；milestones-plan §3）：新挂写 ai；移出的、用户或迁移挂的不动；
// AI 挂的只在卡片改版且这次没再挂时删；已结束的大事不碰。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/time/src/commands/big_events.dart';

void main() {
  late AppDb db;
  late Store s;
  setUp(() async {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 12, 6).millisecondsSinceEpoch));
    for (var i = 1; i <= 5; i++) {
      await s.x("INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, analysis_state, "
          "created_utc_ms, updated_utc_ms) VALUES (?, ?, 0, 'Asia/Shanghai', 480, '2026-12-06', 240, 'done', 0, 0)", ['k$i', '卡片$i']);
    }
    await s.x("INSERT INTO big_events (id,name,status,started_date,color_argb,sort_order,created_utc_ms,updated_utc_ms) VALUES "
        "('a','论文','active','2026-11-01',4283215696,0,0,0), ('b','实习','active','2026-11-01',4283215696,1,0,0)");
    await s.x("INSERT INTO big_events (id,name,status,started_date,ended_date,color_argb,sort_order,created_utc_ms,updated_utc_ms) VALUES "
        "('z','搬宿舍','ended','2026-09-01','2026-09-30',4283215696,2,0,0)");
    Future<void> link(String card, String event, String source, String state, int basis) => s.x(
        'INSERT INTO card_event_links (card_id,big_event_id,source,state,basis_card_revision,created_utc_ms,updated_utc_ms) VALUES (?,?,?,?,?,0,0)',
        [card, event, source, state, basis]);
    await link('k1', 'a', 'ai', 'removed', 1); // 用户移出过
    await link('k2', 'a', 'user', 'linked', 1); // 用户挂的
    await link('k3', 'a', 'ai', 'linked', 1); // AI 挂的，卡片没改版
    await link('k4', 'a', 'ai', 'linked', 1); // AI 挂的，卡片改版了
    await link('k4', 'z', 'ai', 'linked', 1); // 已结束的大事
  });
  tearDown(() => db.close());

  test('这次 AI 只挂了 k1→a、k5→a、k5→z：新挂 k5→a；移出的、用户的、没改版的不动；改版的没再挂就删；已结束的不碰', () async {
    await s.tx(() => applyAiCardLinks(s, {'k1': 1, 'k2': 1, 'k3': 1, 'k4': 2, 'k5': 1}, {('k1', 'a'), ('k5', 'a'), ('k5', 'z')}));
    expect({
      for (final r in await s.q('SELECT * FROM card_event_links ORDER BY card_id, big_event_id'))
        '${r['card_id']}→${r['big_event_id']}': '${r['source']} ${r['state']} ${r['basis_card_revision']}',
    }, {
      'k1→a': 'ai removed 1',
      'k2→a': 'user linked 1',
      'k3→a': 'ai linked 1',
      'k4→z': 'ai linked 1',
      'k5→a': 'ai linked 1',
    });
  });

  test('AI 再挂同一张改版后的卡：依据版本跟上', () async {
    await s.tx(() => applyAiCardLinks(s, {'k4': 2}, {('k4', 'a')}));
    expect((await s.q("SELECT basis_card_revision, revision FROM card_event_links WHERE card_id='k4' AND big_event_id='a'")).single,
        {'basis_card_revision': 2, 'revision': 2});
  });
}
