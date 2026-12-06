// 卡片图片（docs/card-images-plan.md §2）：只有图片的卡片、改文字时图片带到新版本、换图、改记录时间、去重、草稿、不再被引用的图片清理。
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/cards/src/images.dart';
import 'package:zizhuan_core/infra/src/commands/command_log.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late FakeClock clock;
  late CardCommands cards;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    clock = FakeClock(DateTime.utc(2026, 12, 7, 4).millisecondsSinceEpoch);
    s = assembledStore(db, clock);
    cards = cardCommands(s);
  });
  tearDown(() => db.close());

  Future<String> image(int seed) => putImage(s, (bytes: Uint8List.fromList([seed, 1, 2, 3]), thumb: Uint8List.fromList([seed]), width: 4, height: 3,
      takenUtcMs: 1, lat: 31.2, lon: 121.4));
  Future<List<String>> shas(String card, int revision) async => [for (final i in await cardImagesOf(s, card, revision)) i.sha256];
  Future<int> stored() async => (await s.q('SELECT count(*) AS n FROM images')).single['n'] as int;
  Matcher rejected(String reason) => throwsA(isA<CommandRejected>().having((e) => e.reason, 'reason', reason));

  test('只有图片也能记下（文字存空串）；没文字也没图、超过 9 张、图没存好都拒绝；同一张图只存一份', () async {
    final a = await image(1), b = await image(2);
    expect(await image(1), a);
    expect(await stored(), 2);
    final id = await cards.writeCard('  ', images: [a, b]);
    expect((await s.q('SELECT content, revision FROM cards WHERE id=?', [id])).single, {'content': '', 'revision': 1});
    expect(await shas(id, 1), [a, b]);
    await expectLater(cards.writeCard(' '), rejected('empty'));
    await expectLater(cards.writeCard('十张', images: List.filled(10, a)), rejected('too_many_images'));
    await expectLater(cards.writeCard('没存', images: ['nope']), rejected('image_missing'));
  });

  test('改文字：图片带到新版本；换图：新版本是新图、旧版本的行保留；改记录时间也带上；删光文字但留图可以，两样都没了拒绝', () async {
    final a = await image(1), b = await image(2), c = await image(3);
    final id = await cards.writeCard('吃了火锅', images: [a, b]);
    await cards.editCard(id, '吃了火锅，很辣', expectedRevision: 1);
    expect(await shas(id, 2), [a, b]);
    await cards.editCard(id, '吃了火锅，很辣', expectedRevision: 2, images: [c]);
    expect([await shas(id, 1), await shas(id, 2), await shas(id, 3)], [[a, b], [a, b], [c]]);
    await cards.editCard(id, '吃了火锅，很辣', expectedRevision: 3, images: [c]); // 没变化：不产生新版本
    expect((await s.q('SELECT revision FROM cards WHERE id=?', [id])).single['revision'], 3);
    await cards.editInputTime(id, clock.ms - 3600000, expectedRevision: 3);
    expect(await shas(id, 4), [c]);
    await cards.editCard(id, '', expectedRevision: 4);
    expect((await s.q('SELECT content FROM cards WHERE id=?', [id])).single['content'], '');
    await expectLater(cards.editCard(id, '', expectedRevision: 5, images: []), rejected('empty'));
  });

  test('彻底删除卡片后，别处不用的图片（连同说明）一起删；草稿里的图片不删，放弃草稿后才删', () async {
    final a = await image(1), b = await image(2), d = await image(4);
    final keep = await cards.writeCard('留着', images: [a]), gone = await cards.writeCard('要删', images: [a, b]);
    await s.x("INSERT INTO image_captions (image_sha256, model, prompt_version, caption, visible_text, created_utc_ms) VALUES (?, 'm', 'v1', '火锅', '', 1)", [b]);
    await setDraftImages(s, [d]);
    expect(await draftImages(s), [d]);
    await cards.deleteCard(gone);
    await cards.purgeCard(gone);
    expect([for (final r in await s.q('SELECT sha256 FROM images ORDER BY sha256')) r['sha256']], ([a, d]..sort()));
    expect(await s.q('SELECT * FROM image_captions'), isEmpty);
    await setDraftImages(s, []);
    expect([for (final r in await s.q('SELECT sha256 FROM images')) r['sha256']], [a]);
    expect(await shas(keep, 1), [a]);
  });
}
