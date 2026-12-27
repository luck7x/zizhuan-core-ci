// 卡片命令（06 §5 生命周期；07 §3）。每个命令一个事务；带 expectedRevision 的命令不一致即拒绝（N4）。
// 别的模块（人物、全天整理、想法）怎样跟着变，由装配注入的协作者决定（card_collaboration.dart）。
import '../../base/src/logical_day.dart';
import '../../infra/src/db/store.dart';
import '../../infra/src/commands/command_log.dart';
import 'card_collaboration.dart';
import 'images.dart';

/// [revision] 那一版以后，用户没再改过这张卡（[card] 是 cards 的当前行）：就是现在的版本，或者之后只被 AI 校对过。
bool untouchedSince(Row card, int revision) {
  final now = card['revision'] as int, heard = card['heard_revision'] as int?;
  return revision == now || (heard != null && revision >= heard && revision < now);
}

class CardCommands {
  CardCommands(this.s, {required List<CardCollaborator> collaborators}) : _collaborators = List.unmodifiable(collaborators);
  final Store s;
  final List<CardCollaborator> _collaborators;

  /// 通知协作者：准备 → [write] 写卡片 → 读回变更后的行 → 应用。调用方已在事务里。
  Future<T> _change<T>(CardChange change, Future<T> Function() write) async {
    final prepared = <Object?>[];
    for (final c in _collaborators) {
      prepared.add(await c.prepare(change));
    }
    final result = await write();
    change.after = [
      for (final id in change.cardIds) ...await s.q('SELECT * FROM cards WHERE id=?', [id]),
    ];
    for (var i = 0; i < _collaborators.length; i++) {
      await _collaborators[i].apply(change, prepared[i]);
    }
    return result;
  }

  Future<Row> _card(String id) async {
    final r = await s.q('SELECT * FROM cards WHERE id=?', [id]);
    if (r.isEmpty) throw CommandRejected('not_found');
    return r.single;
  }

  Future<Row> _editableCard(String id, int revision) async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] != null) throw CommandRejected('deleted');
    if (!untouchedSince(c, revision)) throw CommandRejected('revision_conflict'); // 编辑面板开着的时候 AI 校对落了地：不算冲突，以用户保存的字为准
    return c;
  }

  Future<void> _archiveRevision(Row c) => s.x(
    'INSERT INTO card_revisions (card_id, revision, content, input_utc_ms, input_tz, input_offset_min, edited_utc_ms) VALUES (?,?,?,?,?,?,?)',
    [
      c['id'],
      c['revision'],
      c['content'],
      c['input_utc_ms'],
      c['input_tz'],
      c['input_offset_min'],
      s.now,
    ],
  );

  /// 图片清单：不超过 9 张、每张都已存好（putImage）。
  Future<void> _checkImages(List<String> shas) async {
    if (shas.length > maxCardImages) throw CommandRejected('too_many_images');
    if (shas.isEmpty) return;
    final found = await s.q('SELECT count(*) AS n FROM images WHERE sha256 IN (${List.filled(shas.toSet().length, '?').join(',')})', shas.toSet().toList());
    if (found.single['n'] != shas.toSet().length) throw CommandRejected('image_missing');
  }

  ({int offsetMin, String date}) _inputFields(
    int inputUtcMs,
    String tzName,
    int boundaryMin,
  ) {
    if (inputUtcMs > s.now + 60000) throw CommandRejected('future');
    final wall = utcMsToWall(tzName, inputUtcMs);
    return (
      offsetMin: (wall.millisecondsSinceEpoch - inputUtcMs) ~/ 60000,
      date: logicalDate(wall, boundaryMin).toIso8601String().substring(0, 10),
    );
  }

  /// 写一张卡片：立刻落库；[autoAnalyze] = false 时先只保存原文，不自动认人。归属日按输入地的墙上时间与日界线算（08 §2）。
  /// [images]：已存好的图片（putImage 的哈希，按顺序，≤ 9）；只有图片时文字存空串（U3）。
  Future<String> writeCard(
    String text, {
    String tzName = 'Asia/Shanghai',
    int dayBoundaryMin = 240,
    int? inputUtcMs,
    bool autoAnalyze = true,
    List<String> images = const [],
  }) => s.tx(() async {
    if (text.trim().isEmpty && images.isEmpty) throw CommandRejected('empty');
    if (text.trim().isEmpty) text = '';
    await _checkImages(images);
    final now = s.now, input = inputUtcMs ?? now;
    final fields = _inputFields(input, tzName, dayBoundaryMin), id = s.newId();
    await _change(CardChange(CardChangeKind.create, [id], saveOnly: !autoAnalyze), () async {
      await s.x(
        "INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, created_utc_ms, updated_utc_ms) "
        "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?)",
        [id, text, input, tzName, fields.offsetMin, fields.date, dayBoundaryMin, now, now],
      );
      await writeCardImages(s, id, 1, images);
    });
    return id;
  });

  /// 编辑正文与图片：新 revision。[images] 为 null = 图片不变（带到新版本）。旧的人物结果留着，但版本对不上就不显示，等重新认人。
  Future<void> editCard(
    String id,
    String text, {
    required int expectedRevision,
    List<String>? images,
  }) => s.tx(() async {
    final c = await _editableCard(id, expectedRevision);
    final revision = c['revision'] as int, old = c['content'] as String;
    final oldImages = [for (final i in await cardImagesOf(s, id, revision)) i.sha256], newImages = images ?? oldImages;
    if (text.trim().isEmpty && newImages.isEmpty) throw CommandRejected('empty');
    if (text.trim().isEmpty) text = '';
    await _checkImages(newImages);
    if (text == old && newImages.join(',') == oldImages.join(',')) return;
    await _change(CardChange(CardChangeKind.editText, [id], before: [c]), () async {
      await _archiveRevision(c);
      await s.x(
        "UPDATE cards SET content=?, heard=NULL, heard_revision=NULL, revision=revision+1, updated_utc_ms=? WHERE id=?",
        [text, s.now, id],
      );
      await writeCardImages(s, id, revision + 1, newImages);
    });
    if (images != null) await purgeOrphanImages(s); // 换掉的图片如果别处没用就删（旧版本的行仍引用它们，所以实际只删真正没人用的）
  });

  /// 改记录时间等同一次编辑：新 revision，保留正文及所有位置锚点。
  Future<void> editInputTime(
    String id,
    int inputUtcMs, {
    required int expectedRevision,
  }) => s.tx(() async {
    final c = await _editableCard(id, expectedRevision);
    final fields = _inputFields(
      inputUtcMs,
      c['input_tz'] as String,
      c['day_boundary_min'] as int,
    );
    if (inputUtcMs == c['input_utc_ms']) return;
    await _change(CardChange(CardChangeKind.editInputTime, [id], before: [c]), () async {
      await _archiveRevision(c);
      await s.x(
        "UPDATE cards SET input_utc_ms=?, input_offset_min=?, record_date=?, revision=revision+1, updated_utc_ms=? WHERE id=?",
        [inputUtcMs, fields.offsetMin, fields.date, s.now, id],
      );
      await s.x('INSERT INTO card_images (card_id, revision, ordinal, image_sha256) '
          'SELECT card_id, revision + 1, ordinal, image_sha256 FROM card_images WHERE card_id=? AND revision=?', [id, c['revision']]); // 图片带到新版本
    });
  });

  /// AI 校对（听错的名字、写错的"他 / 她"），或把校对改回去（docs/autobiography-plan.md §7.1 A1）：新版本，但不是用户编辑——不重新认人、
  /// 不改"最后编辑时间"。第一次动时把用户存下的原话和它的版本留在 heard / heard_revision；改回到和原话一样时 heard 清空，版本照留
  /// （[untouchedSince] 靠它知道用户没再动过）。返回新版本号。
  Future<int> proofText(String id, String text, {required int expectedRevision}) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] != null) throw CommandRejected('deleted');
    final revision = c['revision'] as int, old = c['content'] as String;
    if (revision != expectedRevision) throw CommandRejected('revision_conflict');
    if (text == old) return revision;
    final heard = c['heard'] as String? ?? old;
    await _change(CardChange(CardChangeKind.proof, [id], before: [c]), () async {
      await _archiveRevision(c);
      await s.x('UPDATE cards SET content=?, heard=?, heard_revision=?, revision=revision+1 WHERE id=?',
          [text, text == heard ? null : heard, c['heard_revision'] ?? revision, id]);
      await s.x('INSERT INTO card_images (card_id, revision, ordinal, image_sha256) '
          'SELECT card_id, revision + 1, ordinal, image_sha256 FROM card_images WHERE card_id=? AND revision=?', [id, revision]);
    });
    return revision + 1;
  });

  /// 软删除：30 天后清除；该卡仍打开的待确认过期（人物协作者）。人物结果保留，查询一律排除已删除的卡。
  Future<void> deleteCard(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] != null) return;
    await _change(CardChange(CardChangeKind.delete, [id], before: [c]), () => s.x(
      'UPDATE cards SET deleted_utc_ms=?1, purge_after_utc_ms=?1 + 2592000000, updated_utc_ms=?1 WHERE id=?2',
      [s.now, id],
    ));
  });

  /// 恢复软删除卡片；当前版本认过人就直接重建，否则重新认人（人物协作者）。
  Future<void> restoreCard(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] == null) return;
    await _change(CardChange(CardChangeKind.restore, [id], before: [c]), () => s.x(
      'UPDATE cards SET deleted_utc_ms=NULL, purge_after_utc_ms=NULL, updated_utc_ms=? WHERE id=?',
      [s.now, id],
    ));
  });

  /// 立即清除只允许用于已软删除卡片；命令事务与外键级联保证整笔完成。
  Future<void> purgeCard(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] == null) throw CommandRejected('not_deleted');
    // 卡片已软删除、不在当天指纹里，清除不必标记待整理。
    await _change(CardChange(CardChangeKind.purge, [id], before: [c]), () => s.x('DELETE FROM cards WHERE id=?', [id]));
    await purgeOrphanImages(s);
  });

  /// 启动时清除到期回收站卡片，返回直接删除的卡片数。
  Future<int> purgeExpired() => s.tx(() async {
    final due = await s.q(
      'SELECT * FROM cards WHERE deleted_utc_ms IS NOT NULL AND purge_after_utc_ms <= ?',
      [s.now],
    );
    if (due.isEmpty) return 0;
    final n = await _change(
      CardChange(CardChangeKind.purge, [for (final c in due) c['id'] as String], before: due),
      () => s.x('DELETE FROM cards WHERE deleted_utc_ms IS NOT NULL AND purge_after_utc_ms <= ?', [s.now]),
    );
    await purgeOrphanImages(s);
    return n;
  });
}
