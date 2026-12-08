// 想法的写入命令（docs/thoughts-plan.md §4、ai-roles-plan §3.3、§4）：直接写、改、补充、软删 / 恢复 / 清理、从卡片手动划、
// 收下 / 改一下再收 / 不是想法、撤销。
// 不接入 command_log 与旧撤销协议（architecture §2.5 第 3 条）：撤销用这里返回的回执。回执记下全部受影响的行与操作后的 revision，
// 撤销时逐行核对；回执只在撤销事务提交成功之后才作废（提交钩子失败可以重试）。
import 'dart:convert';

import 'package:characters/characters.dart';
import 'package:crypto/crypto.dart';

import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';

const thoughtPurgeAfterMs = 30 * 86400000;
const maxThoughtChars = 5000, maxThoughtNoteChars = 500;

/// 原文片段的哈希：拒绝与重跑对应都用它（不是用户改后的正文）。
String thoughtTextHash(String text) => sha256.convert(utf8.encode(text)).toString();

/// [a, b) 盖住了卡片的全部非空白文字（整卡）。候选的 whole_card 由它算：AI 划出时、卡片改了候选搬位置时都重算。
bool coversWholeCard(String content, int a, int b) {
  final first = content.indexOf(RegExp(r'\S')), last = content.lastIndexOf(RegExp(r'\S')) + 1;
  return first >= 0 && a <= first && b >= last;
}

typedef ThoughtRowChange = ({String table, String id, int revision, Map<String, Object?> before});

/// 一次操作的撤销回执。
class ThoughtUndo {
  ThoughtUndo._(this.kind, {this.createdThought, this.rows = const [], this.createdRejection});
  final String kind; // write / edit / supplement / delete / restore / save_from_card / accept / reject / resurface
  final ({String id, int revision})? createdThought; // 撤销时删掉的新想法
  final List<ThoughtRowChange> rows; // 改过的行：操作后的 revision 与改前的字段
  final String? createdRejection; // 本次新建的拒绝规则（撤销时撤掉；已有的规则不动）
  bool _used = false;
  bool get used => _used;
}

class ThoughtCommands {
  ThoughtCommands(this.s);
  final Store s;

  static final _date = RegExp(r'^\d{4}-\d{2}-\d{2}$');
  static final _space = RegExp(r'\s');

  String _body(String text) {
    final t = text.trim();
    if (t.isEmpty) throw CommandRejected('empty');
    if (t.characters.length > maxThoughtChars) throw CommandRejected('too_long');
    return t;
  }

  String? _note(String? text) {
    final t = text?.trim();
    if (t == null || t.isEmpty) return null;
    if (t.characters.length > maxThoughtNoteChars) throw CommandRejected('note_too_long');
    return t;
  }

  /// YYYY-MM-DD 且是真实存在的日期（DateTime.parse 会把 2026-13-40 滚成别的日子，不能用它判断）。
  String _logicalDate(String d) {
    if (!_date.hasMatch(d)) throw CommandRejected('bad_date');
    final y = int.parse(d.substring(0, 4)), m = int.parse(d.substring(5, 7)), day = int.parse(d.substring(8, 10));
    final v = DateTime.utc(y, m, day);
    if (v.year != y || v.month != m || v.day != day) throw CommandRejected('bad_date');
    return d;
  }

  Future<Row> _thought(String id, int expectedRevision, {bool deleted = false}) async {
    final r = await s.q('SELECT * FROM thoughts WHERE id=?', [id]);
    if (r.isEmpty) throw CommandRejected('not_found');
    if ((r.single['deleted_utc_ms'] != null) != deleted) throw CommandRejected(deleted ? 'not_deleted' : 'deleted');
    if (r.single['revision'] != expectedRevision) throw CommandRejected('revision_conflict');
    return r.single;
  }

  Future<Row> _openCandidate(String id, int expectedRevision) async {
    final r = await s.q('SELECT * FROM thought_candidates WHERE id=?', [id]);
    if (r.isEmpty) throw CommandRejected('not_found');
    if (r.single['state'] != 'open') throw CommandRejected('already_handled');
    if (r.single['revision'] != expectedRevision) throw CommandRejected('revision_conflict');
    return r.single;
  }

  /// 来源卡：存在、未删除、版本对得上；否则 [problem]。
  Future<Row> _sourceCard(String cardId, int revision, String problem) async {
    final r = await s.q('SELECT * FROM cards WHERE id=?', [cardId]);
    if (r.isEmpty || r.single['deleted_utc_ms'] != null || r.single['revision'] != revision) throw CommandRejected(problem);
    return r.single;
  }

  /// 只写变了的字段；revision + 1（想法另记 updated_utc_ms）。返回操作后的 revision 与改前的字段。
  Future<ThoughtRowChange> _update(String table, Row old, Map<String, Object?> after) async {
    final changed = {for (final e in after.entries) if (old[e.key] != e.value) e.key: e.value};
    final rev = (old['revision'] as int) + 1, touch = table == 'thoughts';
    await s.x('UPDATE $table SET ${[for (final k in changed.keys) '$k=?, '].join()}revision=?${touch ? ', updated_utc_ms=?' : ''} WHERE id=?',
        [...changed.values, rev, if (touch) s.now, old['id']]);
    return (table: table, id: old['id'] as String, revision: rev, before: {for (final k in changed.keys) k: old[k]});
  }

  // ---------------------------------------------------------------- 直接写的想法与通用修改

  /// 在想法页直接写：不生成卡片；日期默认今天（调用方给出逻辑日），可改。
  Future<(String, ThoughtUndo)> write(String body, {required String logicalDate, String? trigger, String? obstacle}) => s.tx(() async {
        final id = s.newId(), now = s.now;
        await s.x(
          'INSERT INTO thoughts (id,logical_date,sort_utc_ms,source,body,trigger_text,obstacle_text,created_utc_ms,updated_utc_ms) '
          "VALUES (?,?,?,'direct',?,?,?,?,?)",
          [id, _logicalDate(logicalDate), now, _body(body), _note(trigger), _note(obstacle), now, now],
        );
        return (id, ThoughtUndo._('write', createdThought: (id: id, revision: 1)));
      });

  /// 改正文；直接写的想法还可以改日期。来自卡片的想法改了正文就标"改过"，改回原文则不标。
  Future<ThoughtUndo> edit(String id, {required int expectedRevision, String? body, String? logicalDate}) => s.tx(() async {
        final old = await _thought(id, expectedRevision);
        final change = await _update('thoughts', old, _bodyFields(old, body, logicalDate));
        return ThoughtUndo._('edit', rows: [change]);
      });

  /// 想法页"补充这条想法"：正文、日期（只直接写的）、触发场景、困难一次改完，一张回执（undo 之后版本号已变，两张回执接不上）。
  Future<ThoughtUndo> revise(String id, {required int expectedRevision, required String body, String? logicalDate, required String? trigger,
          required String? obstacle}) =>
      s.tx(() async {
        final old = await _thought(id, expectedRevision);
        final change = await _update('thoughts', old,
            {..._bodyFields(old, body, logicalDate), 'trigger_text': _note(trigger), 'obstacle_text': _note(obstacle)});
        return ThoughtUndo._('edit', rows: [change]);
      });

  Map<String, Object?> _bodyFields(Row old, String? body, String? logicalDate) {
    final direct = old['source'] == 'direct';
    if (logicalDate != null && !direct) throw CommandRejected('not_direct');
    final b = body == null ? old['body'] as String : _body(body);
    return {
      'body': b,
      if (!direct) 'edited': b == (old['origin_text'] as String).trim() ? 0 : 1,
      if (logicalDate != null) 'logical_date': _logicalDate(logicalDate),
    };
  }

  /// 补充触发场景、目前最大的困难（A18，都可不填；空白 = 清空）。只由用户写，不进任何模型上下文。
  Future<ThoughtUndo> supplement(String id, {required int expectedRevision, required String? trigger, required String? obstacle}) =>
      s.tx(() async {
        final old = await _thought(id, expectedRevision);
        final change = await _update('thoughts', old, {'trigger_text': _note(trigger), 'obstacle_text': _note(obstacle)});
        return ThoughtUndo._('supplement', rows: [change]);
      });

  /// 软删：30 天后清除。
  Future<ThoughtUndo> delete(String id, {required int expectedRevision}) => s.tx(() async {
        final old = await _thought(id, expectedRevision);
        final change = await _update('thoughts', old, {'deleted_utc_ms': s.now, 'purge_after_utc_ms': s.now + thoughtPurgeAfterMs});
        return ThoughtUndo._('delete', rows: [change]);
      });

  Future<ThoughtUndo> restore(String id, {required int expectedRevision}) => s.tx(() async {
        final old = await _thought(id, expectedRevision, deleted: true);
        final change = await _update('thoughts', old, {'deleted_utc_ms': null, 'purge_after_utc_ms': null});
        return ThoughtUndo._('restore', rows: [change]);
      });

  /// 回顾卡片上的"留着 / 少出现 / 不再出现"（[value] = normal / less / never）：改这条想法的回顾频率，并把它从当天卡片上拿掉。
  Future<ThoughtUndo> setResurface(String batchId, {required int expectedRevision, required String value}) => s.tx(() async {
        if (!const {'normal', 'less', 'never'}.contains(value)) throw ArgumentError.value(value, 'value');
        final b = (await s.q('SELECT * FROM resurface_batches WHERE id=?', [batchId])).firstOrNull;
        if (b == null) throw CommandRejected('not_found');
        if (b['handled_utc_ms'] != null) throw CommandRejected('already_handled');
        final old = await _thought(b['thought_id'] as String, expectedRevision);
        return ThoughtUndo._('resurface', rows: [
          if (old['resurface'] != value) await _update('thoughts', old, {'resurface': value}),
          await _update('resurface_batches', b, {'handled_utc_ms': s.now}),
        ]);
      });

  /// 启动时清除软删满 30 天的想法，返回条数。
  Future<int> purgeExpired() => s.x('DELETE FROM thoughts WHERE purge_after_utc_ms IS NOT NULL AND purge_after_utc_ms <= ?', [s.now]);

  // ---------------------------------------------------------------- 来自卡片的想法

  /// 在卡片里手动划一段存为想法（UTF-16 位置，左闭右开）。首尾空白去掉、位置跟着收紧；不能切开代理对。
  /// 与这一段重叠的 open 候选一起转"已收"，不再提示。同一来源版本、同一段已存过的不重复存。
  /// [body]：存成别的正文（"AI 总结想法"的总结，用户可能改过），这一段记作来源；与原文不同就标"改过"。[trigger]、[obstacle] 同"补充"两项。
  Future<(String, ThoughtUndo)> saveFromCard(String cardId,
          {required int cardRevision, required int start, required int end, String? body, String? trigger, String? obstacle}) =>
      s.tx(() async {
        final card = await _sourceCard(cardId, cardRevision, 'source_changed');
        final content = card['content'] as String;
        if (start < 0 || end > content.length || end <= start) throw CommandRejected('bad_span');
        var a = start, b = end;
        while (a < b && _space.hasMatch(content[a])) {
          a++;
        }
        while (b > a && _space.hasMatch(content[b - 1])) {
          b--;
        }
        if (a == b) throw CommandRejected('empty');
        bool splits(int i) => i > 0 && i < content.length && _isHigh(content.codeUnitAt(i - 1)) && _isLow(content.codeUnitAt(i));
        if (splits(a) || splits(b)) throw CommandRejected('bad_span');
        final text = content.substring(a, b);
        if ((await s.q(
          'SELECT 1 FROM thoughts WHERE origin_card_id=? AND card_revision=? AND span_start=? AND span_end=? AND deleted_utc_ms IS NULL',
          [cardId, cardRevision, a, b],
        )).isNotEmpty) {
          throw CommandRejected('already_saved');
        }
        final id = s.newId(), now = s.now, saved = _body(body ?? text);
        await s.x(
          'INSERT INTO thoughts (id,logical_date,sort_utc_ms,source,card_id,origin_card_id,card_revision,span_start,span_end,origin_text,body,edited,trigger_text,obstacle_text,created_utc_ms,updated_utc_ms) '
          "VALUES (?,?,?,'card_manual',?,?,?,?,?,?,?,?,?,?,?,?)",
          [id, card['record_date'], card['input_utc_ms'], cardId, cardId, cardRevision, a, b, text, saved, saved == text.trim() ? 0 : 1,
            _note(trigger), _note(obstacle), now, now],
        );
        final rows = <ThoughtRowChange>[];
        for (final c in await s.q(
          "SELECT * FROM thought_candidates WHERE card_id=? AND card_revision=? AND state='open' AND span_start < ? AND span_end > ? ORDER BY span_start, id",
          [cardId, cardRevision, b, a],
        )) {
          rows.add(await _update('thought_candidates', c, {'state': 'accepted', 'resolved_utc_ms': now}));
        }
        return (id, ThoughtUndo._('save_from_card', createdThought: (id: id, revision: 1), rows: rows));
      });

  /// 收下候选；[editedBody] 非空 = 改一下再收（保留原始片段，候选标已收，不会因正文不同再出现）。改一下再收时可以顺手补触发场景与困难。
  /// 原卡片改过、删了或片段对不上：拒绝（"原卡片改过了，重新看一下"），什么都不写。双击只生效一次。
  Future<(String, ThoughtUndo)> accept(String candidateId, {required int expectedRevision, String? editedBody, String? trigger, String? obstacle}) =>
      s.tx(() async {
        final c = await _openCandidate(candidateId, expectedRevision);
        final card = await _sourceCard(c['card_id'] as String, c['card_revision'] as int, 'source_changed');
        final content = card['content'] as String, a = c['span_start'] as int, b = c['span_end'] as int;
        if (b > content.length) throw CommandRejected('source_changed');
        final original = content.substring(a, b);
        if (thoughtTextHash(original) != c['text_hash']) throw CommandRejected('source_changed');
        final body = editedBody == null ? _body(original) : _body(editedBody);
        final id = s.newId(), now = s.now;
        await s.x(
          'INSERT INTO thoughts (id,logical_date,sort_utc_ms,source,card_id,origin_card_id,card_revision,span_start,span_end,origin_text,candidate_id,body,edited,trigger_text,obstacle_text,created_utc_ms,updated_utc_ms) '
          "VALUES (?,?,?,'ai',?,?,?,?,?,?,?,?,?,?,?,?,?)",
          [id, c['logical_date'], card['input_utc_ms'], card['id'], card['id'], c['card_revision'], a, b, original, candidateId, body,
            body == original.trim() ? 0 : 1, _note(trigger), _note(obstacle), now, now],
        );
        final change = await _update('thought_candidates', c, {'state': 'accepted', 'resolved_utc_ms': now});
        return (id, ThoughtUndo._('accept', createdThought: (id: id, revision: 1), rows: [change]));
      });

  /// 不是想法：同卡同文（片段哈希）的拒绝规则，没有就新建；同卡同文的全部 open 候选一起转"已拒"。
  Future<ThoughtUndo> reject(String candidateId, {required int expectedRevision}) => s.tx(() async {
        final c = await _openCandidate(candidateId, expectedRevision);
        final now = s.now;
        String? created;
        if ((await s.q('SELECT 1 FROM thought_rejections WHERE card_id=? AND text_hash=? AND revoked_utc_ms IS NULL',
            [c['card_id'], c['text_hash']])).isEmpty) {
          created = s.newId();
          await s.x('INSERT INTO thought_rejections (id,card_id,text_hash,created_utc_ms) VALUES (?,?,?,?)',
              [created, c['card_id'], c['text_hash'], now]);
        }
        final rows = <ThoughtRowChange>[];
        for (final o in await s.q("SELECT * FROM thought_candidates WHERE card_id=? AND text_hash=? AND state='open' ORDER BY span_start, id",
            [c['card_id'], c['text_hash']])) {
          rows.add(await _update('thought_candidates', o, {'state': 'rejected', 'resolved_utc_ms': now}));
        }
        return ThoughtUndo._('reject', rows: rows, createdRejection: created);
      });

  // ---------------------------------------------------------------- 撤销

  /// 撤销刚才那一步：涉及的行之后都没再改过（revision 仍是操作后的值），否则 later_changes，什么都不写。
  /// 要重开的候选若来源卡已改过或删了，不重开为可操作，转 invalidated。回执在事务提交成功后才作废。
  /// 只能在最外层调用：回执在这次事务提交后才作废，嵌在别的事务里时外层可能回滚，回执却已作废。
  Future<void> undo(ThoughtUndo u) async {
    if (s.inTransaction) throw StateError('ThoughtCommands.undo 要在最外层调用（不能嵌在别的事务里）');
    if (u._used) throw CommandRejected('already_undone');
    await s.tx(() async {
      final current = <String, Row>{};
      for (final r in u.rows) {
        final cur = (await s.q('SELECT * FROM ${r.table} WHERE id=?', [r.id])).firstOrNull;
        if (cur == null || cur['revision'] != r.revision) throw CommandRejected('later_changes');
        current['${r.table}:${r.id}'] = cur;
      }
      if (u.createdThought case final t?) {
        final cur = (await s.q('SELECT revision FROM thoughts WHERE id=?', [t.id])).firstOrNull;
        if (cur == null || cur['revision'] != t.revision) throw CommandRejected('later_changes');
        await s.x('DELETE FROM thoughts WHERE id=?', [t.id]);
      }
      if (u.createdRejection case final id?) {
        await s.x('UPDATE thought_rejections SET revoked_utc_ms=? WHERE id=? AND revoked_utc_ms IS NULL', [s.now, id]);
      }
      for (final r in u.rows) {
        final cur = current['${r.table}:${r.id}']!;
        var before = r.before;
        if (r.table == 'thought_candidates' && before['state'] == 'open') {
          final card = (await s.q('SELECT revision, deleted_utc_ms FROM cards WHERE id=?', [cur['card_id']])).firstOrNull;
          if (card == null || card['deleted_utc_ms'] != null) {
            before = {'state': 'invalidated', 'invalid_reason': 'deleted', 'resolved_utc_ms': s.now};
          } else if (card['revision'] != cur['card_revision']) {
            before = {'state': 'invalidated', 'invalid_reason': 'edited', 'resolved_utc_ms': s.now};
          }
        }
        await _update(r.table, cur, before);
      }
    });
    u._used = true;
  }
}

bool _isHigh(int u) => u >= 0xD800 && u <= 0xDBFF;
bool _isLow(int u) => u >= 0xDC00 && u <= 0xDFFF;
