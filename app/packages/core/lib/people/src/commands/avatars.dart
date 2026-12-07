// 头像（人物页、"我"页上传；裁剪在 App 里做）：换上、去掉。不进命令日志——换错了重新选一张，不需要撤销。
import 'dart:typed_data';

import '../../../infra/src/db/store.dart';

/// "我"的头像的 owner（"我"不是人物行）。
const meAvatarOwner = 'me';

/// 换上头像（[jpeg] 是裁好的正方形图）；已有就替换。
Future<void> setAvatar(Store s, String owner, Uint8List jpeg) => s.x(
      'INSERT INTO avatars (owner, image, updated_utc_ms) VALUES (?,?,?) '
      'ON CONFLICT(owner) DO UPDATE SET image=excluded.image, updated_utc_ms=excluded.updated_utc_ms',
      [owner, jpeg, s.now],
    );

/// 去掉头像（回到显示名字的第一个字）。
Future<void> removeAvatar(Store s, String owner) => s.x('DELETE FROM avatars WHERE owner=?', [owner]);
