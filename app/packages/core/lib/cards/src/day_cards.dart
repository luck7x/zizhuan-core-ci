// 一天的卡片只读快照与内容指纹：全天整理与挂大事两个一天任务共用（docs/thoughts-plan.md §1）。由原 day/src/day_summary_jobs.dart 搬来。
// 图片（card-images-plan §4）：快照带上每张卡当前版本的图片说明（image_notes），指纹加上已有的说明——说明写好后一天任务按新内容重跑。
import 'dart:convert';

import 'package:crypto/crypto.dart';

import '../../infra/src/db/store.dart';
import 'images.dart';

/// 这一天未删除的卡片，按输入时间排序；image_notes 是当前版本的图片说明（`List<ImageNote>`，没有图片为空）。
Future<List<Row>> dayCards(Store s, String date) async {
  final rows = await s.q(
    'SELECT id, revision, content, input_utc_ms, input_tz, day_boundary_min FROM cards '
    'WHERE record_date=? AND deleted_utc_ms IS NULL ORDER BY input_utc_ms, id',
    [date],
  );
  final notes = await imageNotesOf(s, [for (final r in rows) r['id'] as String]);
  return [for (final r in rows) {...r, 'image_notes': notes[r['id']] ?? const <ImageNote>[]}];
}

/// 这张卡的图片说明（快照里的 image_notes）。
List<ImageNote> imageNotesOfRow(Row card) => (card['image_notes'] as List<ImageNote>?) ?? const [];

/// 当天内容指纹：卡片 id:revision，有图片说明的卡片再加上说明（还没说明的图不算，说明写好后指纹才变）。
/// 不含提示词、模型、人物——这些变了不重新跑。没有图片的卡片与加图片之前的指纹相同。
String dayHashOf(List<Row> cards) {
  final xs = [
    for (final c in cards)
      '${c['id']}:${c['revision']}${[for (final n in imageNotesOfRow(c)) if (n.caption != null) '|${n.ordinal}|${n.caption}|${n.visibleText}'].join()}',
  ]..sort();
  return sha256.convert(utf8.encode(xs.join('\n'))).toString();
}
