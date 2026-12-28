// 看图任务（docs/card-images-plan.md §3）：每张卡一个任务，按卡片当前版本。领取 → 读这一版还没说明的图 → 预占额度、一次请求 →
// 校验（不对返修一次，预算持久化）→ 写说明缓存、任务完成。说明按（图、模型、提示词版本）缓存，同一张图别的卡已经写过就不再请求。
// 模型看不了图（badRequest）→ 记"看不了"，同一模型不再请求；换了模型会重新看。密钥 / 余额问题按服务暂停（与想法任务同一个服务）。
// 执行者的写法照挂大事任务（time/src/jobs/day_events_runner.dart）。
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/redo.dart';
import '../../../infra/src/jobs/request_quota.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/image_caption_model.dart';

const captionImagesKind = 'caption_images';
const captionDailyRequests = 100; // 每天最多实际请求数（主请求与返修都算；一次最多 9 张图；等额度不算失败）
const _active = {'queued', 'running', 'retry_wait', 'waiting_dependency'};
const _captionMax = 100, _visibleMax = 500; // 超长截断，不为长度返修

KindJobQueue captionQueue(Store s) => KindJobQueue(s, kind: captionImagesKind);

/// 这张图对 [model] 来说还要看：当前提示词版本下没有说明，也没有这个模型记下的"看不了"。
const _uncaptioned = 'NOT EXISTS (SELECT 1 FROM image_captions ic WHERE ic.image_sha256=ci.image_sha256 AND ic.prompt_version=? '
    'AND (ic.unsupported=0 OR ic.model=?))';

/// 未删卡片当前版本里还没说明的图（去重、按顺序）。
Future<List<({String sha, CaptionImage img})>> _pending(Store s, String cardId, String model) async {
  final seen = <String>{};
  return [
    for (final r in await s.q(
        'SELECT i.sha256, i.bytes, i.taken_utc_ms, i.lat, i.lon FROM cards c JOIN card_images ci ON ci.card_id=c.id AND ci.revision=c.revision '
        'JOIN images i ON i.sha256=ci.image_sha256 WHERE c.id=? AND c.deleted_utc_ms IS NULL AND $_uncaptioned ORDER BY ci.ordinal',
        [cardId, imageCaptionPromptVersion, model]))
      if (seen.add(r['sha256'] as String))
        (sha: r['sha256'] as String, img: (bytes: r['bytes'] as Uint8List, takenUtcMs: r['taken_utc_ms'] as int?, lat: r['lat'] as double?, lon: r['lon'] as double?)),
  ];
}

/// 给有没说明图片的卡排任务：已有活动任务的不动（执行时按当时的内容取图）；同一组图已失败到底的不反复新建。返回新排的个数。
Future<int> enqueueCaptions(Store s, String model) => s.tx(() async {
      final byCard = <String, List<String>>{};
      for (final r in await s.q(
          'SELECT c.id, ci.image_sha256 FROM cards c JOIN card_images ci ON ci.card_id=c.id AND ci.revision=c.revision '
          'WHERE c.deleted_utc_ms IS NULL AND $_uncaptioned ORDER BY c.id, ci.ordinal',
          [imageCaptionPromptVersion, model])) {
        byCard.putIfAbsent(r['id'] as String, () => []).add(r['image_sha256'] as String);
      }
      final q = captionQueue(s);
      var n = 0;
      for (final MapEntry(key: card, value: shas) in byCard.entries) {
        final stage = shas.join(','), jobs = await q.jobsFor(card);
        if (jobs.any((j) => _active.contains(j['state']) || (j['state'] == 'dead' && j['stage'] == stage))) continue;
        await q.enqueue(card, idempotencyKey: '$captionImagesKind:$card', stage: stage);
        n++;
      }
      return n;
    });

// —— 重新整理某一天的图（docs/control-plan.md §4）：旧说明先改成 [_old] 这个版本，照样显示；写好新的再删。都在调用方的事务里。
const _old = 'redo';
const _dayImages = '(SELECT ci.image_sha256 FROM cards c JOIN card_images ci ON ci.card_id=c.id AND ci.revision=c.revision WHERE c.record_date=? AND c.deleted_utc_ms IS NULL)';

Future<List<String>> _dayCards(Store s, String date) async =>
    [for (final r in await s.q('SELECT id FROM cards WHERE record_date=? AND deleted_utc_ms IS NULL', [date])) r['id'] as String];

Future<void> recaptionDay(Store s, String date) async {
  await s.x('DELETE FROM image_captions WHERE unsupported=1 AND image_sha256 IN $_dayImages', [date]); // 上次的模型看不了：换了模型再试
  await s.x("UPDATE OR REPLACE image_captions SET prompt_version='$_old' WHERE image_sha256 IN $_dayImages", [date]);
  await captionQueue(s).forget(await _dayCards(s, date), reason: 'redo');
}

/// 新说明都写好了没有（那天没有图也算）；写好了就删掉旧的，模型这次看不了的留着旧的。
Future<bool> recaptionDone(Store s, String date) async {
  const fresh = 'SELECT 1 FROM image_captions n WHERE n.image_sha256=o.image_sha256 AND n.prompt_version=?';
  if ((await s.q("SELECT 1 FROM image_captions o WHERE o.prompt_version='$_old' AND o.image_sha256 IN $_dayImages AND NOT EXISTS ($fresh) LIMIT 1",
      [date, imageCaptionPromptVersion])).isNotEmpty) {
    return false;
  }
  await s.x("DELETE FROM image_captions AS o WHERE o.prompt_version='$_old' AND o.image_sha256 IN $_dayImages AND EXISTS ($fresh AND n.unsupported=0)", [date, imageCaptionPromptVersion]);
  return true;
}

/// 停下：没重写的用回旧说明。
Future<void> keepOldCaptions(Store s, String date) async {
  await captionQueue(s).forget(await _dayCards(s, date), reason: 'stopped');
  await s.x("UPDATE OR IGNORE image_captions SET prompt_version=? WHERE prompt_version='$_old' AND image_sha256 IN $_dayImages", [imageCaptionPromptVersion, date]);
  await s.x("DELETE FROM image_captions WHERE prompt_version='$_old' AND image_sha256 IN $_dayImages", [date]);
}

/// 校验模型输出：每张图（1..n）恰好一条，说明非空。返回（按图顺序的说明，结构错误）。
(List<(String, String)>, List<String>) checkCaptions(Object? raw, int n) {
  Object? unstring(Object? v) {
    if (v is! String) return v;
    try {
      return jsonDecode(v);
    } on FormatException {
      return v;
    }
  }

  final list = raw is Map ? unstring(raw['images']) : null;
  if (list is! List) return (const [], ['缺少 images 数组']);
  final got = <int, (String, String)>{}, errors = <String>[];
  for (final item in list) {
    final index = item is Map ? (item['index'] is String ? int.tryParse(item['index'] as String) : item['index']) : null;
    if (item is! Map || index is! int || index < 1 || index > n) {
      errors.add('index 必须是 1 到 $n 之间的整数：${jsonEncode(item)}');
      continue;
    }
    final caption = item['caption'], visible = item['visible_text'] ?? '';
    if (caption is! String || caption.trim().isEmpty || visible is! String) {
      errors.add('图$index 的 caption 必须是非空字符串、visible_text 必须是字符串');
      continue;
    }
    if (got.containsKey(index)) errors.add('图$index 出现了不止一次');
    String cut(String t, int max) => t.length > max ? t.substring(0, max) : t;
    got[index] = (cut(caption.trim(), _captionMax), cut(visible.trim(), _visibleMax));
  }
  for (var i = 1; i <= n; i++) {
    if (!got.containsKey(i)) errors.add('缺少图$i');
  }
  return errors.isEmpty ? ([for (var i = 1; i <= n; i++) got[i]!], const []) : (const [], errors);
}

class _Lost implements Exception {}

class _Quota implements Exception {}

/// 说明写好后，用到这些图的未删卡片（id、归日）怎样跟着变（全天整理、想法标待重跑，搜索重新索引；装配注入）。在写说明的事务里调用。
typedef OnCaptioned = Future<void> Function(Store s, List<({String id, String date})> cards);

class ImageCaptionRunner {
  ImageCaptionRunner(this.s, this.model, {this.renewEvery = const Duration(seconds: 20), this.onCaptioned}) : queue = captionQueue(s);
  final Store s;
  final ImageCaptionModel? model;
  final OnCaptioned? onCaptioned;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueCaptions(s, model?.model ?? '');
    if (await servicePaused(s)) return null;
    final job = await queue.claim();
    if (job == null) return null;
    var lost = false, renewing = false;
    final timer = Timer.periodic(renewEvery, (_) async {
      if (lost || renewing) return;
      renewing = true;
      try {
        if (!await queue.renew(job)) lost = true;
      } catch (_) {
        lost = true;
      } finally {
        renewing = false;
      }
    });
    Future<bool> valid() async => !lost && await queue.holds(job);
    Future<JobRunResult> settle(String state, JobRunResult result, {String? error, int? next}) => s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await queue.settle(job, state, error: error, next: next);
          return result;
        });
    try {
      final m = model;
      if (m == null || !m.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');
      final card = job['subject_id'] as String, pending = await _pending(s, card, m.model);
      if (pending.isEmpty) return await settle('done', JobRunResult.done); // 卡删了、图换了，或别的卡已经看过这些图
      final at = (await s.q('SELECT input_tz, record_date FROM cards WHERE id=?', [card])).single, tz = at['input_tz'] as String, date = at['record_date'] as String;
      final images = [for (final p in pending) p.img];

      Future<void> reserve({bool repair = false}) async {
        if (!await valid()) throw _Lost();
        final ok = await s.tx(() async {
          if (!await valid()) throw _Lost();
          if (!await redoing(s, 'images', date) && !await reserveRequest(s, captionImagesKind, limit: captionDailyRequests)) return false;
          if (repair && !await queue.markRepairUsed(job)) throw _Lost(); // 返修预算与这次额度一起消费
          return true;
        });
        if (!ok) throw _Quota();
      }

      Future<JobRunResult?> failed(ProviderErrorKind? error) async {
        if (error == null) return null;
        if (const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(error)) {
          return s.tx(() async {
            if (!await valid()) return JobRunResult.lost;
            await markServicePaused(s, error.name);
            await queue.settle(job, 'waiting_dependency', error: error.name);
            return JobRunResult.waiting;
          });
        }
        if (error == ProviderErrorKind.badRequest) {
          // 中转或模型看不了图：记下来，同一模型不再请求；一天任务只用文字
          return _write(job, m.model, [for (final p in pending) (p.sha, null)], valid);
        }
        return JobRunResult.values.byName(await queue.fail(job, error.name));
      }

      var reply = await m.request(images, tz, beforeRequest: reserve);
      if (await failed(reply.error) case final r?) return r;
      var (captions, errors) = checkCaptions(reply.raw, images.length);
      if (errors.isNotEmpty) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        reply = await m.request(images, tz, repair: (reply.raw, errors), beforeRequest: () => reserve(repair: true));
        if (await failed(reply.error) case final r?) return r;
        (captions, errors) = checkCaptions(reply.raw, images.length);
        if (errors.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      return await _write(job, m.model, [for (final (i, p) in pending.indexed) (p.sha, captions[i])], valid);
    } on _Lost {
      return JobRunResult.lost;
    } on _Quota {
      return await settle('retry_wait', JobRunResult.waiting, error: 'quota', next: nextClefDay(s)); // 不计失败次数，次日继续
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }

  /// 写说明缓存（null = 看不了图）并完成任务。说明跟着图走、与卡片版本无关，请求期间卡片改了也照写；图已被清理的跳过。
  Future<JobRunResult> _write(Row job, String modelName, List<(String, (String, String)?)> rows, Future<bool> Function() valid) => s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        for (final (sha, c) in rows) {
          await s.x(
            'INSERT OR REPLACE INTO image_captions (image_sha256, model, prompt_version, caption, visible_text, unsupported, created_utc_ms) '
            'SELECT ?,?,?,?,?,?,? WHERE EXISTS (SELECT 1 FROM images WHERE sha256=?)',
            [sha, modelName, imageCaptionPromptVersion, c?.$1 ?? '', c?.$2 ?? '', c == null ? 1 : 0, s.now, sha],
          );
        }
        final written = [for (final (sha, c) in rows) if (c != null) sha];
        if (written.isNotEmpty && onCaptioned != null) {
          await onCaptioned!(s, [
            for (final r in await s.q(
                'SELECT DISTINCT c.id, c.record_date FROM cards c JOIN card_images ci ON ci.card_id=c.id AND ci.revision=c.revision '
                'WHERE c.deleted_utc_ms IS NULL AND ci.image_sha256 IN (${List.filled(written.length, '?').join(',')}) ORDER BY c.id', written))
              (id: r['id'] as String, date: r['record_date'] as String),
          ]);
        }
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
}
