// 逐卡识别对卡片变更的反应（architecture §2.5 第 1 条）：排 / 取消识别任务、改正文后重映射锚点、删除时让待确认过期、恢复时重建投影。
// 代码由原 cards/src/cards.dart 搬来，SQL 与顺序不变；第三段删除逐卡识别时整体删除。
import '../../../../base/src/text/text_mapping.dart';
import '../../../../cards/src/card_collaboration.dart';
import '../../../../infra/src/db/confirmations.dart';
import '../../../../infra/src/db/store.dart';
import '../projection/rebuild.dart';
import 'queue.dart';

class ExtractionCardCollaborator extends CardCollaborator {
  ExtractionCardCollaborator(this.s) : queue = JobQueue(s);
  final Store s;
  final JobQueue queue;

  @override
  Future<void> apply(CardChange change, Object? prepared) async {
    switch (change.kind) {
      case CardChangeKind.create:
        final id = change.cardIds.single;
        if (change.after.single['analysis_state'] == 'queued') await queue.enqueueAnalyze(id); // 关闭自动识别时卡片是 paused，不排任务
      case CardChangeKind.editText:
        final id = change.cardIds.single;
        await _remapAnchors(s, id, change.before.single['content'] as String, change.after.single['content'] as String,
            change.after.single['revision'] as int);
        await queue.enqueueAnalyze(id);
      case CardChangeKind.editInputTime || CardChangeKind.reanalyze:
        await queue.enqueueAnalyze(change.cardIds.single);
      case CardChangeKind.delete:
        final id = change.cardIds.single;
        await queue.cancelForCard(id);
        await expireOpenConfirmations(s, id);
      case CardChangeKind.restore:
        final id = change.cardIds.single;
        // 卡片命令已按当前版本是否有已发布的轮次恢复了识别状态：没有 → queued，重新排队；有 → 直接重建。
        if (change.after.single['analysis_state'] == 'queued') {
          await queue.enqueueAnalyze(id);
        } else {
          await rebuildProjection(s, id); // B3：expired 待确认按 dedupe_key 复用旧行并重开。
        }
      case CardChangeKind.purge:
        break; // 识别结果随卡片外键级联删除
    }
  }
}

/// 编辑正文：事件身份锚点按位置搬到新正文；带锚点的覆盖重映射；只针对整件事的覆盖在文字改变后转 needs_review。
/// 旧投影保留（I-5：source_revision 落后，界面据此不画标注）。
Future<void> _remapAnchors(Store s, String id, String old, String text, int rev) async {
  final m = TextMapping(old, text);
  await s.x(
    "UPDATE user_overrides SET remap_state='needs_review' WHERE card_id=? AND target_kind='segmentation' "
    "AND revoked_utc_ms IS NULL AND remap_state IN ('ok','remapped')",
    [id],
  );
  for (final r in await s.q(
    "SELECT event_key, anchor_start, anchor_end, anchor_text FROM event_identities WHERE card_id=? AND state='active'",
    [id],
  )) {
    final range = m.mapRange(
      r['anchor_start'] as int,
      r['anchor_end'] as int,
    );
    final a = range == null ? null : TextAnchor.at(text, range.$1, range.$2);
    // 这件事的文字变了（哪怕只改了几个字，例如"明天面试"→"面试取消了"）或整段被删：
    // 身份可以沿用，但只针对整件事的覆盖（时间、时态、摘要、事件线归属）不能再自动套用（06 §2.2）
    if (a == null || a.text != r['anchor_text']) {
      await s.x(
        "UPDATE user_overrides SET remap_state='needs_review' WHERE card_id=? AND event_key=? AND revoked_utc_ms IS NULL "
        "AND remap_state IN ('ok','remapped') AND target_kind IN ('event_time','event_tense','event_summary','thread_link')",
        [id, r['event_key']],
      );
    }
    if (a == null) {
      await s.x(
        "UPDATE event_identities SET state='retired' WHERE event_key=?",
        [r['event_key']],
      ); // 整段被纯删除
    } else {
      await s.x(
        'UPDATE event_identities SET anchor_revision=?, anchor_start=?, anchor_end=?, anchor_text=?, anchor_before=?, anchor_after=? WHERE event_key=?',
        [rev, a.start, a.end, a.text, a.before, a.after, r['event_key']],
      );
    }
  }
  for (final r in await s.q(
    'SELECT id, anchor_start, anchor_end, anchor_text, anchor_before, anchor_after FROM user_overrides '
    "WHERE card_id=? AND revoked_utc_ms IS NULL AND anchor_start IS NOT NULL AND remap_state IN ('ok','remapped')",
    [id],
  )) {
    final a = m.remap(
      TextAnchor(
        r['anchor_start'] as int,
        r['anchor_end'] as int,
        r['anchor_text'] as String,
        r['anchor_before'] as String,
        r['anchor_after'] as String,
      ),
    );
    if (a == null) {
      await s.x(
        "UPDATE user_overrides SET remap_state='needs_review' WHERE id=?",
        [r['id']],
      );
    } else {
      await s.x(
        "UPDATE user_overrides SET remap_state='remapped', anchor_start=?, anchor_end=?, anchor_before=?, anchor_after=? WHERE id=?",
        [a.start, a.end, a.before, a.after, r['id']],
      );
    }
  }
}
