// 看图任务（docs/card-images-plan.md §3）：请求里的图片块与说明行、按图缓存（别的卡写过就不再请求）、看不了图、返修、服务暂停。
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:timezone/data/latest.dart' as tzdata;
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/cards/src/ai/image_caption_model.dart';
import 'package:zizhuan_core/cards/src/cards.dart';
import 'package:zizhuan_core/cards/src/images.dart';
import 'package:zizhuan_core/cards/src/jobs/image_caption_runner.dart';
import 'package:zizhuan_core/day/src/day_summary_context.dart';
import 'package:zizhuan_core/day/src/day_summary_jobs.dart' show dayDirtyPrefix;
import 'package:zizhuan_core/infra/src/ai/clients.dart';
import 'package:zizhuan_core/infra/src/ai/envelope.dart';
import 'package:zizhuan_core/infra/src/ai/model_call.dart';
import 'package:zizhuan_core/infra/src/ai/model_config.dart';
import 'package:zizhuan_core/infra/src/db/database.dart';
import 'package:zizhuan_core/infra/src/db/store.dart';
import 'package:zizhuan_core/infra/src/jobs/job_queue.dart';
import 'package:zizhuan_core/infra/src/jobs/service_pause.dart';
import 'package:zizhuan_core/search/src/search.dart';
import 'package:zizhuan_core/time/src/jobs/day_events_input.dart';

class FakeCaptionModel implements ImageCaptionModel {
  FakeCaptionModel([this.model = 'fake-model']);
  final replies = <ModelReply>[];
  final calls = <(List<CaptionImage>, (Object?, List<String>)?)>[];
  @override
  bool hasCredentials = true;
  @override
  final String model;

  @override
  Future<ModelReply> request(List<CaptionImage> images, String tz,
      {(Object?, List<String>)? repair, required Future<void> Function() beforeRequest}) async {
    await beforeRequest();
    calls.add((images, repair));
    return replies.removeAt(0);
  }
}

class _Http extends ModelHttp {
  Object? body;
  @override
  Future<HttpOutcome> postJson(Uri uri, String bearer, Object body,
      {Duration total = const Duration(seconds: 30), Map<String, String> headers = const {}}) async {
    this.body = body;
    return HttpOutcome(200, {'stop_reason': 'tool_use', 'content': [{'type': 'tool_use', 'input': {'images': []}}]}, Duration.zero);
  }
}

ModelReply captions(List<String> texts) =>
    (error: null, raw: {'images': [for (final (i, t) in texts.indexed) {'index': i + 1, 'caption': t, 'visible_text': ''}]});

void main() {
  setUpAll(tzdata.initializeTimeZones);
  late AppDb db;
  late Store s;
  late CardCommands cards;
  late FakeCaptionModel fake;
  setUp(() {
    db = assembledDb(NativeDatabase.memory());
    s = assembledStore(db, FakeClock(DateTime.utc(2026, 12, 7, 4).millisecondsSinceEpoch));
    cards = cardCommands(s);
    fake = FakeCaptionModel();
  });
  tearDown(() => db.close());

  final png = Uint8List.fromList([0x89, 0x50, 0x4e, 0x47, 1, 2]), jpeg = Uint8List.fromList([0xff, 0xd8, 0xff, 3]);
  Future<String> image(Uint8List bytes, {int? taken, double? lat, double? lon}) =>
      putImage(s, (bytes: bytes, thumb: Uint8List(1), width: 4, height: 3, takenUtcMs: taken, lat: lat, lon: lon));
  Future<String> plain(int seed) => image(Uint8List.fromList([0xff, 0xd8, seed]));
  Future<List<Map<String, Object?>>> stored() async => [
        for (final r in await s.q('SELECT image_sha256, model, caption, unsupported FROM image_captions ORDER BY caption, image_sha256')) {...r}
      ];
  Future<List<Row>> jobs() => s.q("SELECT state, last_error_class, repair_used FROM processing_jobs WHERE kind='caption_images' ORDER BY rowid");

  test('请求体：每张图前一行拍摄时间与位置（没有写"未知"），图片按格式放进用户消息', () async {
    final imgs = <CaptionImage>[
      (bytes: png, takenUtcMs: DateTime.utc(2026, 12, 7, 4, 30).millisecondsSinceEpoch, lat: 31.2, lon: -121.4),
      (bytes: jpeg, takenUtcMs: null, lat: null, lon: null),
    ];
    final http = _Http();
    await ModelImageCaption(http, ModelConfig.defaults, key: 'k', model: 'claude-haiku-4-5-20251001').request(imgs, 'Asia/Shanghai', beforeRequest: () async {});
    final body = http.body as Map, content = ((body['messages'] as List).single as Map)['content'] as List;
    expect(body['system'], '$imageCaptionPrompt\n\n完成后调用 submit_extraction 工具提交结果，不要输出其它文字。');
    expect(body['tool_choice'], {'type': 'auto'});
    expect(content, [
      {'type': 'text', 'text': '图1：拍摄于 2026-12-07 12:30；位置 北纬 31.20°，西经 121.40°'},
      {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': base64Encode(png)}},
      {'type': 'text', 'text': '图2：拍摄于 未知；位置 未知'},
      {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/jpeg', 'data': base64Encode(jpeg)}},
      {'type': 'text', 'text': '共 2 张图，请逐张写说明。'},
    ]);
    expect((captionUserMessage(ApiFormat.chat, imgs, 'Asia/Shanghai')['content'] as List)[3],
        {'type': 'image_url', 'image_url': {'url': 'data:image/jpeg;base64,${base64Encode(jpeg)}'}});
    expect((captionUserMessage(ApiFormat.responses, imgs, 'Asia/Shanghai')['content'] as List)[3],
        {'type': 'input_image', 'image_url': 'data:image/jpeg;base64,${base64Encode(jpeg)}'});
  });

  test('写卡后看这一版的图、写缓存；别的卡用到同一张图不再请求，只看新的；没有待看的图不领任务', () async {
    final a = await plain(1), b = await plain(2), c = await plain(3);
    await cards.writeCard('火锅', images: [a, b]);
    await cards.writeCard('没图的卡');
    fake.replies.add(captions(['一锅红油火锅', '桌上两杯饮料']));
    expect(await ImageCaptionRunner(s, fake).runNext(), JobRunResult.done);
    expect(fake.calls.single.$1.map((i) => i.bytes.last), [1, 2]);
    expect(await stored(), [
      {'image_sha256': a, 'model': 'fake-model', 'caption': '一锅红油火锅', 'unsupported': 0},
      {'image_sha256': b, 'model': 'fake-model', 'caption': '桌上两杯饮料', 'unsupported': 0},
    ]);
    expect(await ImageCaptionRunner(s, fake).runNext(), isNull);

    await cards.writeCard('', images: [a, c]); // 只有图片的卡
    fake.replies.add(captions(['街边招牌']));
    expect(await ImageCaptionRunner(s, fake).runNext(), JobRunResult.done);
    expect(fake.calls.last.$1.map((i) => i.bytes.last), [3]);
    expect(await ImageCaptionRunner(s, fake).runNext(), isNull);
    expect(await ImageCaptionRunner(s, FakeCaptionModel('other-model')).runNext(), isNull); // 换模型也不重看已有说明的图
  });

  test('看不了图（badRequest）：记下"看不了"，同一模型不再请求；换了模型重新看', () async {
    final a = await plain(1);
    await cards.writeCard('图', images: [a]);
    fake.replies.add((error: ProviderErrorKind.badRequest, raw: null));
    expect(await ImageCaptionRunner(s, fake).runNext(), JobRunResult.done);
    expect(await stored(), [{'image_sha256': a, 'model': 'fake-model', 'caption': '', 'unsupported': 1}]);
    expect(await ImageCaptionRunner(s, fake).runNext(), isNull);
    final other = FakeCaptionModel('vision-model')..replies.add(captions(['一张图']));
    expect(await ImageCaptionRunner(s, other).runNext(), JobRunResult.done);
    expect((await stored()).last, {'image_sha256': a, 'model': 'vision-model', 'caption': '一张图', 'unsupported': 0});
  });

  test('结构不对返修一次（预算记下）；index 写成字符串、images 写成字符串都认；密钥错误暂停服务、不再领取', () async {
    final a = await plain(1), b = await plain(2);
    await cards.writeCard('两张', images: [a, b]);
    fake.replies
      ..add(captions(['只写了一张']))
      ..add((error: null, raw: {'images': jsonEncode([{'index': '1', 'caption': '甲', 'visible_text': ''}, {'index': 2, 'caption': '乙', 'visible_text': '收据 ¥38'}])}));
    expect(await ImageCaptionRunner(s, fake).runNext(), JobRunResult.done);
    expect(fake.calls.last.$2!.$2, ['缺少图2']);
    expect((await jobs()).single, containsPair('repair_used', 1));
    expect((await s.q('SELECT visible_text FROM image_captions WHERE image_sha256=?', [b])).single['visible_text'], '收据 ¥38');

    await cards.writeCard('又一张', images: [await plain(3)]);
    fake.replies.add((error: ProviderErrorKind.auth, raw: null));
    expect(await ImageCaptionRunner(s, fake).runNext(), JobRunResult.waiting);
    expect(await servicePaused(s), isTrue);
    expect((await jobs()).last, containsPair('state', 'waiting_dependency'));
    expect(await ImageCaptionRunner(s, fake).runNext(), isNull);
    await resumeModelService(s);
    fake.replies.add(captions(['第三张']));
    expect(await ImageCaptionRunner(s, fake).runNext(), JobRunResult.done);
  });

  test('说明用进一天任务（card-images-plan §4）：两个一天任务的输入在原文后附说明行、指纹变；写好说明时那一天标待重跑、卡片能按说明搜到', () async {
    final a = await image(jpeg, taken: DateTime.utc(2026, 12, 7, 4, 30).millisecondsSinceEpoch);
    final id = await cards.writeCard('中午吃饭', images: [a]);
    await cards.writeCard('没图的卡');
    final date = (await s.q('SELECT record_date FROM cards WHERE id=?', [id])).single['record_date'] as String;
    final before = (await readEventDayInput(s, date))!;
    expect(before.userMessage(), contains('c1.1 中午吃饭\n【图1｜拍摄于 12:30｜App 看图写的说明】（还没有说明）'));
    await s.x('UPDATE event_days SET dirty_utc_ms=NULL');
    await s.x("DELETE FROM settings WHERE name LIKE '$dayDirtyPrefix%'");

    fake.replies.add((error: null, raw: {'images': [{'index': 1, 'caption': '一锅红油火锅。', 'visible_text': '合计 ¥128'}]}));
    expect(await imageCaptionRunner(s, fake).runNext(), JobRunResult.done);
    const line = '【图1｜拍摄于 12:30｜App 看图写的说明】一锅红油火锅。图中文字：合计 ¥128';
    final after = (await readEventDayInput(s, date))!;
    expect(after.userMessage(), contains('c1.1 中午吃饭\n$line'));
    expect(after.hash, isNot(before.hash));
    expect((await readDayInput(s, date))!.userMessage(), contains(line));
    expect((await s.q('SELECT dirty_utc_ms FROM event_days WHERE logical_date=?', [date])).single['dirty_utc_ms'], isNotNull);
    expect(await s.q('SELECT 1 FROM settings WHERE name=?', ['$dayDirtyPrefix$date']), hasLength(1));
    expect([for (final c in (await searchAll(s, '红油火锅')).cards) c.id], [id]);
  });
}
