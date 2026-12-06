// 卡片图片（docs/card-images-plan.md §2）：存图（按内容哈希去重）、读某一版的图片、草稿图片、清理不再被引用的图片。
// 压缩、转正、读 EXIF 在 App 里做（原生库），这里只收处理好的字节。
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import '../../infra/src/db/store.dart';

const maxCardImages = 9;

typedef NewImage = ({Uint8List bytes, Uint8List thumb, int width, int height, int? takenUtcMs, double? lat, double? lon});

/// 一张卡某一版的一张图（不含大图字节，列表只用缩略图）。
typedef CardImage = ({int ordinal, String sha256, int width, int height, int? takenUtcMs, double? lat, double? lon});

/// 存一张处理好的图片，返回内容哈希；同一张图只存一份。在调用方的事务里或单独调用都行。
Future<String> putImage(Store s, NewImage img) async {
  final sha = sha256.convert(img.bytes).toString();
  await s.x(
    'INSERT OR IGNORE INTO images (sha256, bytes, thumb, width, height, taken_utc_ms, lat, lon, created_utc_ms) VALUES (?,?,?,?,?,?,?,?,?)',
    [sha, img.bytes, img.thumb, img.width, img.height, img.takenUtcMs, img.lat, img.lon, s.now],
  );
  return sha;
}

/// 卡片 [revision] 这一版的图片，按顺序。
Future<List<CardImage>> cardImagesOf(Store s, String cardId, int revision) async => [
      for (final r in await s.q(
          'SELECT ci.ordinal, i.sha256, i.width, i.height, i.taken_utc_ms, i.lat, i.lon FROM card_images ci JOIN images i ON i.sha256 = ci.image_sha256 '
          'WHERE ci.card_id=? AND ci.revision=? ORDER BY ci.ordinal', [cardId, revision]))
        (ordinal: r['ordinal'] as int, sha256: r['sha256'] as String, width: r['width'] as int, height: r['height'] as int,
            takenUtcMs: r['taken_utc_ms'] as int?, lat: r['lat'] as double?, lon: r['lon'] as double?),
    ];

/// 写卡片某一版的图片（按给定顺序）。调用方已在事务里，并已核对过数量与哈希都存在。
Future<void> writeCardImages(Store s, String cardId, int revision, List<String> shas) async {
  for (final (i, sha) in shas.indexed) {
    await s.x('INSERT INTO card_images (card_id, revision, ordinal, image_sha256) VALUES (?,?,?,?)', [cardId, revision, i + 1, sha]);
  }
}

/// 一张图的大图或缩略图字节；没有返回 null。
Future<Uint8List?> imageBytes(Store s, String sha, {bool thumb = false}) async =>
    (await s.q('SELECT ${thumb ? 'thumb' : 'bytes'} AS b FROM images WHERE sha256=?', [sha])).firstOrNull?['b'] as Uint8List?;

/// 草稿里的图片（按顺序）。
Future<List<String>> draftImages(Store s) async =>
    [for (final r in await s.q('SELECT image_sha256 FROM draft_images ORDER BY ordinal')) r['image_sha256'] as String];

/// 换掉草稿里的图片（空 = 清空），顺带清理不再被引用的图片。
Future<void> setDraftImages(Store s, List<String> shas) => s.tx(() async {
      await s.x('DELETE FROM draft_images');
      for (final (i, sha) in shas.take(maxCardImages).indexed) {
        await s.x('INSERT INTO draft_images (ordinal, image_sha256) VALUES (?,?)', [i + 1, sha]);
      }
      await purgeOrphanImages(s);
    });

/// 删掉不再被任何卡片版本或草稿引用的图片（说明随之级联），返回删掉的张数。
Future<int> purgeOrphanImages(Store s) => s.x(
    'DELETE FROM images WHERE sha256 NOT IN (SELECT image_sha256 FROM card_images) AND sha256 NOT IN (SELECT image_sha256 FROM draft_images)');
