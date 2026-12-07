// 头像（人物与"我"）：换上、替换、去掉。
import 'dart:typed_data';

import 'package:drift/native.dart';
import 'package:test/test.dart';
import 'package:zizhuan_core/assembly/assembly.dart';
import 'package:zizhuan_core/base/src/clock.dart';
import 'package:zizhuan_core/people/src/commands/avatars.dart';

void main() {
  test('换上、替换（只留一张）、去掉；"我"用固定的 owner', () async {
    final db = assembledDb(NativeDatabase.memory());
    final s = assembledStore(db, FakeClock(1000));
    Future<List<Map<String, Object?>>> rows() => s.q('SELECT owner, image FROM avatars ORDER BY owner');
    await setAvatar(s, 'p1', Uint8List.fromList([1]));
    await setAvatar(s, meAvatarOwner, Uint8List.fromList([2]));
    await setAvatar(s, 'p1', Uint8List.fromList([3]));
    expect(await rows(), [{'owner': 'me', 'image': [2]}, {'owner': 'p1', 'image': [3]}]);
    await removeAvatar(s, 'p1');
    expect(await rows(), [{'owner': 'me', 'image': [2]}]);
    await db.close();
  });
}
