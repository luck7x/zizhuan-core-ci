// v3 → v4：移除旧 embed 作业 / 向量；保留命令、建议状态、拒绝期限与历史模型账本。
import 'dart:convert';

import 'package:drift/drift.dart';

import 'package:unorm_dart/unorm_dart.dart' as unorm;

Future<List<String>> _texts(GeneratedDatabase db, List<String> keys) async {
  final result = <String>[];
  for (final key in keys) {
    final rows = await db
        .customSelect(
          'SELECT e.summary,c.content,e.span_start,e.span_end FROM events e JOIN cards c ON c.id=e.card_id WHERE e.event_key=?',
          variables: [Variable<String>(key)],
        )
        .get();
    if (rows.isEmpty) {
      final anchors = await db
          .customSelect(
            'SELECT anchor_text FROM event_identities WHERE event_key=?',
            variables: [Variable<String>(key)],
          )
          .get();
      if (anchors.isNotEmpty &&
          (anchors.single.data['anchor_text'] as String).trim().isNotEmpty) {
        result.add(anchors.single.data['anchor_text'] as String);
      }
      continue;
    }
    final row = rows.single.data,
        content = row['content'] as String,
        start = row['span_start'] as int,
        end = row['span_end'] as int;
    if (start >= 0 && end <= content.length && end > start) {
      result.add('${row['summary'] ?? ''} ${content.substring(start, end)}');
    } else if ((row['summary'] as String? ?? '').trim().isNotEmpty) {
      result.add(row['summary'] as String);
    }
  }
  return result;
}

// 冻结自 search/src/tokenizer.dart 与原 legacy/threads/src/domain/keywords.dart（第 4 步删事件线模块时搬来）：
// 升级链里旧版本仍要经过这一步，不跟着现役分词变。
final _han = RegExp(
  r'^[\u3400-\u4dbf\u4e00-\u9fff\u{20000}-\u{323af}]+$',
  unicode: true,
);
final _runs = RegExp(
  r'[\u3400-\u4dbf\u4e00-\u9fff\u{20000}-\u{323af}]+|[a-z0-9\u00c0-\u024f\u1e00-\u1eff]+',
  unicode: true,
);

/// 汉字连续段切成重叠二字组，单字保留；拉丁字母 / 数字按词。
/// 保留重复词，供 FTS5 计算词频；查询端另行去重。
List<String> _searchTokens(String text) {
  final tokens = <String>[];
  for (final match in _runs.allMatches(unorm.nfkc(text).toLowerCase())) {
    final word = match[0]!;
    if (!_han.hasMatch(word)) {
      tokens.add(word);
      continue;
    }
    final chars = word.runes.map(String.fromCharCode).toList();
    if (chars.length == 1) {
      tokens.add(word);
    } else {
      for (var i = 0; i + 1 < chars.length; i++) {
        tokens.add('${chars[i]}${chars[i + 1]}');
      }
    }
  }
  return tokens;
}

const _stop = {'今天', '昨天', '最近', '开始', '准备', '完成', '继续', '一个', '一下', '进行', '计划', '正在', '已经', '这次', '我的', '我们'};
Set<String> matterKeywords(String text) => _searchTokens(text).where((t) => !_stop.contains(t)).toSet();

Future<void> migrateThreadRetrieval(GeneratedDatabase db) async {
  for (final row
      in await db
          .customSelect('SELECT id,args_json,created_utc_ms FROM command_log')
          .get()) {
    Map<String, dynamic> args;
    try {
      args = (jsonDecode(row.data['args_json'] as String) as Map)
          .cast<String, dynamic>();
    } catch (_) {
      continue;
    }
    final previous = args['newThreadCooldown'];
    if (previous is! Map) continue;
    final data = previous.cast<String, dynamic>();
    // 历史 centroid 仅是旧召回缓存；成员与原到期时间继续保留。
    data.remove('centroid');
    final keys = (data['events'] as List? ?? []).cast<String>();
    final texts = (data['texts'] as List? ?? await _texts(db, keys))
        .cast<String>();
    if (texts.isNotEmpty) {
      data['texts'] = texts;
      data['keywords'] = matterKeywords(texts.join('\n')).toList()..sort();
    }
    final expiry = await db
        .customSelect(
          "SELECT MAX(expires_utc_ms) AS at FROM rejection_rules WHERE origin_command_id=? AND kind='new_thread'",
          variables: [Variable<String>(row.data['id'] as String)],
        )
        .get();
    data['expiresUtcMs'] ??=
        expiry.single.data['at'] ??
        (row.data['created_utc_ms'] as int) +
            const Duration(days: 30).inMilliseconds;
    args['newThreadCooldown'] = data;
    await db.customStatement('UPDATE command_log SET args_json=? WHERE id=?', [
      jsonEncode(args),
      row.data['id'],
    ]);
  }
  for (final row
      in await db
          .customSelect(
            'SELECT id,title,member_event_keys_json FROM thread_suggestions',
          )
          .get()) {
    final keys = (jsonDecode(
      row.data['member_event_keys_json'] as String,
    ) as List).cast<String>();
    final texts = await _texts(db, keys);
    if (texts.isEmpty && (row.data['title'] as String? ?? '').isNotEmpty) {
      texts.add(row.data['title'] as String);
    }
    if (texts.isEmpty) continue; // 无原文可恢复时，仍保留成员与期限，不猜测清空。
    await db.customStatement(
      'INSERT OR IGNORE INTO settings(name,value_json) VALUES (?,?)',
      [
        'suggestion_keywords:${row.data['id']}',
        jsonEncode({
          'texts': texts,
          'keywords': matterKeywords(texts.join('\n')).toList()..sort(),
        }),
      ],
    );
  }
  await db.customStatement("DELETE FROM processing_jobs WHERE kind='embed'");
  await db.customStatement(
    "DELETE FROM settings WHERE name GLOB 'embed_requests:*'",
  );
  await db.customStatement(
    "UPDATE processing_jobs SET state='queued',last_error_class=NULL,next_attempt_utc_ms=NULL "
    "WHERE kind='resolve_threads' AND state='waiting_dependency' AND last_error_class='embeddings'",
  );
}
