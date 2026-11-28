// 卡片命令（06 §5 生命周期；07 §3）。每个命令一个事务；带 expectedRevision 的命令不一致即拒绝（N4）。
// 别的模块（识别、全天整理、事件线）怎样跟着变，由装配注入的协作者决定（card_collaboration.dart）。
import '../../base/src/logical_day.dart';
import '../../infra/src/db/store.dart';
import '../../infra/src/commands/command_log.dart';
import 'card_collaboration.dart';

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
    if (c['revision'] != revision) throw CommandRejected('revision_conflict');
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

  /// 写一张卡片：立刻落库；关闭自动识别时暂停且不排任务。归属日按输入地的墙上时间与日界线算（08 §2）。
  Future<String> writeCard(
    String text, {
    String tzName = 'Asia/Shanghai',
    int dayBoundaryMin = 240,
    int? inputUtcMs,
    bool autoAnalyze = true,
  }) => s.tx(() async {
    if (text.trim().isEmpty) throw CommandRejected('empty');
    final now = s.now, input = inputUtcMs ?? now;
    final fields = _inputFields(input, tzName, dayBoundaryMin), id = s.newId();
    await _change(CardChange(CardChangeKind.create, [id]), () => s.x(
      "INSERT INTO cards (id, content, input_utc_ms, input_tz, input_offset_min, record_date, day_boundary_min, analysis_state, created_utc_ms, updated_utc_ms) "
      "VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)",
      [
        id,
        text,
        input,
        tzName,
        fields.offsetMin,
        fields.date,
        dayBoundaryMin,
        autoAnalyze ? 'queued' : 'paused',
        now,
        now,
      ],
    ));
    return id;
  });

  /// 编辑正文：新 revision、新 generation；事件身份锚点按位置搬到新正文；带锚点的覆盖重映射；取消旧任务并排新任务。
  /// 旧投影保留（I-5：source_revision 落后，界面据此不画标注）。
  Future<void> editCard(
    String id,
    String text, {
    required int expectedRevision,
  }) => s.tx(() async {
    final c = await _editableCard(id, expectedRevision);
    if (text.trim().isEmpty) throw CommandRejected('empty');
    final old = c['content'] as String;
    if (text == old) return;
    await _change(CardChange(CardChangeKind.editText, [id], before: [c]), () async {
      await _archiveRevision(c);
      await s.x(
        "UPDATE cards SET content=?, revision=revision+1, analysis_generation=analysis_generation+1, analysis_state='queued', updated_utc_ms=? WHERE id=?",
        [text, s.now, id],
      );
    });
  });

  /// 改记录时间等同一次编辑；保留正文及所有位置锚点，取消旧任务后识别当前版本。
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
    // event_time 现存储绝对 date（YYYY-MM-DD），不依赖记录时间，保持有效；相对 AI 时间由新轮次重算。
    await _change(CardChange(CardChangeKind.editInputTime, [id], before: [c]), () async {
      await _archiveRevision(c);
      await s.x(
        "UPDATE cards SET input_utc_ms=?, input_offset_min=?, record_date=?, revision=revision+1, analysis_generation=analysis_generation+1, analysis_state='queued', updated_utc_ms=? WHERE id=?",
        [inputUtcMs, fields.offsetMin, fields.date, s.now, id],
      );
    });
  });

  /// 手动重新识别：取消旧任务（连同其 run）→ generation+1 → 新任务（首次领取时创建新 run）。已删除的卡不行。
  Future<void> reanalyze(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] != null) throw CommandRejected('deleted');
    await _change(CardChange(CardChangeKind.reanalyze, [id], before: [c]), () => s.x(
      "UPDATE cards SET analysis_generation=analysis_generation+1, analysis_state='queued' WHERE id=?",
      [id],
    ));
  });

  /// 软删除：30 天后清除；取消任务；该卡仍打开的待确认 → expired。投影保留，查询一律排除已删除的卡。
  Future<void> deleteCard(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] != null) return;
    await _change(CardChange(CardChangeKind.delete, [id], before: [c]), () => s.x(
      'UPDATE cards SET deleted_utc_ms=?1, purge_after_utc_ms=?1 + 2592000000, updated_utc_ms=?1 WHERE id=?2',
      [s.now, id],
    ));
  });

  /// 恢复软删除卡片；当前版本已发布的结果直接重建，否则重新排队。
  Future<void> restoreCard(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] == null) return;
    final run = await s.q(
      "SELECT outcome FROM analysis_runs WHERE id=? AND card_id=? AND card_revision=? AND generation=? AND outcome IN ('done','partial','fallback')",
      [c['current_run_id'], id, c['revision'], c['analysis_generation']],
    );
    await _change(CardChange(CardChangeKind.restore, [id], before: [c]), () => s.x(
      'UPDATE cards SET deleted_utc_ms=NULL, purge_after_utc_ms=NULL, analysis_state=?, updated_utc_ms=? WHERE id=?',
      [run.isEmpty ? 'queued' : run.single['outcome'], s.now, id],
    ));
  });

  /// 立即清除只允许用于已软删除卡片；命令事务与外键级联保证整笔完成。
  Future<void> purgeCard(String id) => s.tx(() async {
    final c = await _card(id);
    if (c['deleted_utc_ms'] == null) throw CommandRejected('not_deleted');
    // 卡片已软删除、不在当天指纹里，清除不必标记待整理。
    await _change(CardChange(CardChangeKind.purge, [id], before: [c]), () => s.x('DELETE FROM cards WHERE id=?', [id]));
  });

  /// 启动时清除到期回收站卡片，返回直接删除的卡片数。
  Future<int> purgeExpired() => s.tx(() async {
    final due = await s.q(
      'SELECT * FROM cards WHERE deleted_utc_ms IS NOT NULL AND purge_after_utc_ms <= ?',
      [s.now],
    );
    if (due.isEmpty) return 0;
    return _change(
      CardChange(CardChangeKind.purge, [for (final c in due) c['id'] as String], before: due),
      () => s.x('DELETE FROM cards WHERE deleted_utc_ms IS NOT NULL AND purge_after_utc_ms <= ?', [s.now]),
    );
  });
}
