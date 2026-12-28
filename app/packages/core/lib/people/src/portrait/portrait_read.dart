// AI 人物画像的读取与"不对"（2026-12-14）：画像页要的内容（画像、划掉的、任务状态）、依据卡片；
// 用户点"不对"：画像里的一句记进 portrait_revocations（下次分析告诉模型、不再显示），可以马上撤回（撤销条）；两个人的关系"不对"见
// network/pair_edit.dart。这些都是 AI 的东西，不进命令日志，也不碰用户自己的标签、分组、关系。
import 'dart:convert';

import '../../../infra/src/db/store.dart';
import 'portrait_jobs.dart';

class PortraitView {
  const PortraitView({required this.portrait, required this.generatedUtcMs, required this.model, required this.revoked, required this.job, this.old = false});
  final Map<String, Object?>? portrait; // 校验过的画像（v4，依据已换成卡片 id）；还没写过为 null
  final bool old; // 有一份以前写法的：不再显示，等着用新写法重写
  final int? generatedUtcMs;
  final String? model;
  final Map<String, String> revoked; // 划掉的原话 → 记录 id
  final ({String state, String? error, int? nextUtcMs})? job; // 正在排队 / 分析 / 等待；最近一次失败（dead）也给出
  bool get working => job != null && const {'queued', 'running', 'retry_wait', 'waiting_dependency'}.contains(job!.state);

  bool get writing => job != null && const {'queued', 'running'}.contains(job!.state); // 真的在写；等着再试的不算，可以点"不等了"

  bool shown(Object? text) => text is String && text.isNotEmpty && !revoked.containsKey(text);

  /// 一眼（画像页开头、人物页入口）；没有或划掉了为空。
  String get first => switch (portrait?['first']) { final Map m when shown(m['text']) => m['text'] as String, _ => '' };
  List<String> get words => [for (final w in (portrait?['words'] as List?) ?? const []) if (shown(w)) w as String];

  /// 写到的还少：只列出那几件事（[parts] 'events'），没有别的栏。
  bool get plain => portrait?['level'] == 'card';

  /// 一栏里没划掉的各段。
  List<Map<String, Object?>> parts(String key) => [for (final x in (portrait?[key] as List?) ?? const []) if (x is Map && shown(x['text'])) x.cast<String, Object?>()];
}

Future<PortraitView> readPortraitView(Store s, String personId) async {
  final row = (await s.q('SELECT portrait_json, generated_utc_ms, model FROM person_portraits WHERE person_id=?', [personId])).firstOrNull;
  final revoked = {
    for (final r in await s.q('SELECT id, text FROM portrait_revocations WHERE person_id=? ORDER BY created_utc_ms', [personId])) r['text'] as String: r['id'] as String,
  };
  final last = (await personPortraitQueue(s).jobsFor(personId)).lastOrNull;
  final job = last == null || const {'done', 'cancelled'}.contains(last['state'])
      ? null
      : (state: last['state'] as String, error: last['last_error_class'] as String?, nextUtcMs: last['next_attempt_utc_ms'] as int?);
  final portrait = row == null ? null : (jsonDecode(row['portrait_json'] as String) as Map).cast<String, Object?>(), old = portrait != null && portrait['v'] != 4;
  return PortraitView(
    portrait: old ? null : portrait,
    old: old,
    generatedUtcMs: old ? null : row?['generated_utc_ms'] as int?,
    model: row?['model'] as String?,
    revoked: revoked,
    job: job,
  );
}

/// 依据卡片（按时间；删掉的不列）。
Future<List<({String id, String date, String text})>> portraitCards(Store s, List<String> ids) async => ids.isEmpty
    ? const []
    : [
        for (final r in await s.q('SELECT id, record_date, content FROM cards WHERE deleted_utc_ms IS NULL AND id IN (${List.filled(ids.length, '?').join(',')}) '
            'ORDER BY record_date, input_utc_ms', ids))
          (id: r['id'] as String, date: r['record_date'] as String, text: r['content'] as String),
      ];

/// 画像里的一句"不对"。返回记录 id（撤回用）。
Future<String> revokePortraitItem(Store s, String personId, String text) => s.tx(() async {
      final id = s.newId();
      await s.x('INSERT INTO portrait_revocations (id, person_id, text, created_utc_ms) VALUES (?, ?, ?, ?)', [id, personId, text.trim(), s.now]);
      return id;
    });

Future<void> undoPortraitRevocation(Store s, String id) => s.x('DELETE FROM portrait_revocations WHERE id=?', [id]);
