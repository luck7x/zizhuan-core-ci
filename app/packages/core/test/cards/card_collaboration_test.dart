// 卡片协作接口（architecture §2.5 第 1 条）：执行顺序、准备在写卡之前、没有实际改动不通知、任何一步失败整笔回滚。
import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/base/src/ids.dart';
import 'package:zizhuan_core/cards/src/card_collaboration.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/assembly/assembly.dart';

class _Recorder extends CardCollaborator {
  _Recorder(this.name, this.log, this.s, {this.failOn});
  final String name;
  final List<String> log;
  final Store s;
  final CardChangeKind? failOn;

  @override
  Future<Object?> prepare(CardChange change) async {
    // 准备阶段看到的是变更前的卡片
    final rows = await s.q('SELECT revision, deleted_utc_ms FROM cards WHERE id IN (${change.cardIds.map((_) => '?').join(',')})', change.cardIds);
    log.add('$name.prepare ${change.kind.name} ${rows.map((r) => 'r${r['revision']}${r['deleted_utc_ms'] == null ? '' : 'd'}').join(',')}');
    return '$name-token';
  }

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    log.add('$name.apply ${change.kind.name} $prepared before=${change.before.length} after=${change.after.map((r) => 'r${r['revision']}').join(',')}');
    await s.x("INSERT INTO settings(name,value_json) VALUES (?, '1') ON CONFLICT(name) DO UPDATE SET value_json=excluded.value_json",
        ['test:$name:${change.kind.name}']);
    if (change.kind == failOn) throw StateError('$name 失败');
  }
}

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late List<String> log;

  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 11, 17, 12).millisecondsSinceEpoch), newId: sequentialIds('cc'));
    log = [];
  });
  tearDown(() => db.close());

  CardCommands cards({CardChangeKind? failOn}) =>
      CardCommands(s, collaborators: [_Recorder('a', log, s), _Recorder('b', log, s, failOn: failOn)]);

  test('按注入顺序：先全部准备，再写卡片，再全部应用；准备结果原样交回', () async {
    final c = cards();
    final id = await c.writeCard('第一句。');
    expect(log, [
      'a.prepare create ',
      'b.prepare create ',
      'a.apply create a-token before=0 after=r1',
      'b.apply create b-token before=0 after=r1',
    ]);
    log.clear();
    await c.editCard(id, '改过的第一句。', expectedRevision: 1);
    expect(log, [
      'a.prepare editText r1',
      'b.prepare editText r1',
      'a.apply editText a-token before=1 after=r2',
      'b.apply editText b-token before=1 after=r2',
    ]);
    log.clear();
    await c.deleteCard(id);
    await c.purgeCard(id);
    expect(log, [
      'a.prepare delete r2',
      'b.prepare delete r2',
      'a.apply delete a-token before=1 after=r2',
      'b.apply delete b-token before=1 after=r2',
      'a.prepare purge r2d',
      'b.prepare purge r2d',
      'a.apply purge a-token before=1 after=',
      'b.apply purge b-token before=1 after=',
    ]);
  });

  test('没有实际改动不通知：正文没变、记录时间没变、重复删除、未删除的卡恢复', () async {
    final c = cards();
    final id = await c.writeCard('原文。');
    final input = (await s.q('SELECT input_utc_ms FROM cards WHERE id=?', [id])).single['input_utc_ms'] as int;
    log.clear();
    await c.editCard(id, '原文。', expectedRevision: 1);
    await c.editInputTime(id, input, expectedRevision: 1);
    await c.restoreCard(id);
    expect(log, isEmpty);
    await c.deleteCard(id);
    log.clear();
    await c.deleteCard(id);
    expect(log, isEmpty);
    expect(await c.purgeExpired(), 0);
    expect(log, isEmpty);
  });

  test('任何一个协作者失败，整个命令回滚：卡片与前面协作者的写入都不留下', () async {
    final ok = cards();
    final id = await ok.writeCard('原文。');
    final failing = cards(failOn: CardChangeKind.editText);
    await expectLater(failing.editCard(id, '新文。', expectedRevision: 1), throwsStateError);
    final card = (await s.q('SELECT content, revision FROM cards WHERE id=?', [id])).single;
    expect(card, {'content': '原文。', 'revision': 1});
    expect(await s.q('SELECT 1 FROM card_revisions WHERE card_id=?', [id]), isEmpty);
    expect(await s.q("SELECT name FROM settings WHERE name LIKE 'test:%:editText'"), isEmpty);
    await expectLater(cards(failOn: CardChangeKind.create).writeCard('不该留下。'), throwsStateError);
    expect((await s.q('SELECT COUNT(*) AS n FROM cards')).single['n'], 1);
  });

  test('批量清除到期卡片：一次变更带上全部卡片，准备时卡片都还在', () async {
    final c = cards();
    final a = await c.writeCard('甲。'), b = await c.writeCard('乙。');
    await c.deleteCard(a);
    await c.deleteCard(b);
    await s.x('UPDATE cards SET purge_after_utc_ms=0');
    log.clear();
    expect(await c.purgeExpired(), 2);
    expect(log.first, 'a.prepare purge r1d,r1d');
    expect(log.last, 'b.apply purge b-token before=2 after=');
  });
}
