// 大事的写入命令（docs/milestones-plan.md §4.1）：建、改名 / 改说明、结束 / 重新开始、删除（软删，永久保留）、排序、把卡片移出。
// 撤销用 receipt.dart 的回执，恢复策略在本文件；改动都带 expectedRevision（新建、排序除外），不符 → stale。
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import 'receipt.dart';

const maxBigEventName = 20, maxBigEventNote = 200; // 按码点计（与表上的 length() 约束一致）
final _date = RegExp(r'^\d{4}-\d{2}-\d{2}$');

/// 写一条"卡片属于大事"（linked，依据卡片当前版本）。界面没有手动挂卡，目前只有示例数据用；
/// 第 6 步 AI 挂卡的更新规则另见 docs/milestones-plan.md §3。
Future<void> insertCardLink(Store s, String cardId, String bigEventId, {required String source}) => s.x(
    'INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) '
    "SELECT id, ?, ?, 'linked', revision, ?, ? FROM cards WHERE id = ?",
    [bigEventId, source, s.now, s.now, cardId]);

/// AI 挂卡（ai-roles §6.3；更新规则 milestones-plan §3），在调用方的事务里。[cards]：这次判断过的卡片（id → 当前版本）；
/// [links]：AI 给出的 (卡片, 大事)。只碰进行中、未删的大事：没有行 → 新挂（source='ai'）；AI 挂的 linked → 依据版本跟上；
/// 移出的（removed）、用户或迁移挂的 → 不动。AI 挂的 linked、卡片已改版、这次没再挂 → 删掉（随卡片改版重判）；
/// 卡片没改版的不删（同一天重跑时结果不来回跳）。
Future<void> applyAiCardLinks(Store s, Map<String, int> cards, Set<(String, String)> links) async {
  if (cards.isEmpty) return;
  final active = {for (final r in await s.q("SELECT id FROM big_events WHERE status='active' AND deleted_utc_ms IS NULL")) r['id'] as String};
  final ids = cards.keys.toList();
  final rows = {
    for (final r in await s.q('SELECT * FROM card_event_links WHERE card_id IN (${List.filled(ids.length, '?').join(',')})', ids))
      (r['card_id'] as String, r['big_event_id'] as String): r,
  };
  bool ai(Row r) => r['source'] == 'ai' && r['state'] == 'linked';
  for (final (card, event) in links) {
    final revision = cards[card];
    if (revision == null || !active.contains(event)) continue;
    final r = rows[(card, event)];
    if (r == null) {
      await s.x("INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) "
          "VALUES (?, ?, 'ai', 'linked', ?, ?, ?)", [card, event, revision, s.now, s.now]);
    } else if (ai(r) && r['basis_card_revision'] != revision) {
      await s.x('UPDATE card_event_links SET basis_card_revision=?, revision=revision+1, updated_utc_ms=? WHERE card_id=? AND big_event_id=?',
          [revision, s.now, card, event]);
    }
  }
  for (final MapEntry(key: (card, event), value: r) in rows.entries) {
    if (ai(r) && active.contains(event) && r['basis_card_revision'] != cards[card] && !links.contains((card, event))) {
      await s.x('DELETE FROM card_event_links WHERE card_id=? AND big_event_id=?', [card, event]);
    }
  }
}

class BigEventCommands {
  BigEventCommands(this.s);
  final Store s;

  Future<Row> _event(String id, int? expectedRevision) async {
    final r = (await s.q('SELECT * FROM big_events WHERE id=?', [id])).firstOrNull;
    if (r == null) throw CommandRejected('not_found');
    if (r['deleted_utc_ms'] != null) throw CommandRejected('deleted');
    if (expectedRevision != null && r['revision'] != expectedRevision) throw CommandRejected('stale');
    return r;
  }

  Future<bool> _nameTaken(String name, {String? except}) async =>
      (await s.q('SELECT 1 FROM big_events WHERE name=? AND deleted_utc_ms IS NULL AND id IS NOT ?', [name, except])).isNotEmpty;

  Future<String> _name(String name, {String? except}) async {
    final n = name.trim();
    if (n.isEmpty) throw CommandRejected('name_empty');
    if (n.runes.length > maxBigEventName) throw CommandRejected('name_too_long');
    if (await _nameTaken(n, except: except)) throw CommandRejected('name_taken');
    return n;
  }

  String _note(String note) {
    final n = note.trim();
    if (n.runes.length > maxBigEventNote) throw CommandRejected('note_too_long');
    return n;
  }

  String _day(String date) {
    if (!_date.hasMatch(date) || DateTime.tryParse(date) == null) throw CommandRejected('date_invalid');
    return date;
  }

  /// 新建（进行中，排到最后）。[startedDate] = 今天的逻辑日（App 按当前时区与日界线算）。
  Future<(String, TimeUndo)> create(String name, {String note = '', required int color, required String startedDate}) => s.tx(() async {
        final n = await _name(name), d = _day(startedDate), id = s.newId();
        if (color < 0xFF000000 || color > 0xFFFFFFFF) throw CommandRejected('color_invalid');
        final order = (await s.q('SELECT coalesce(max(sort_order), -1) + 1 AS o FROM big_events')).single['o'] as int;
        await s.x(
          'INSERT INTO big_events (id, name, note, status, started_date, color_argb, sort_order, created_utc_ms, updated_utc_ms) '
          "VALUES (?, ?, ?, 'active', ?, ?, ?, ?, ?)",
          [id, n, _note(note), d, color, order, s.now, s.now],
        );
        return (id, TimeUndo('event_create', [insertedRow('big_events', {'id': id})]));
      });

  /// 改名、改说明（不传的不改）；都没变时返回 null。
  Future<TimeUndo?> edit(String id, {required int expectedRevision, String? name, String? note}) => s.tx(() async {
        final old = await _event(id, expectedRevision);
        final after = {if (name != null) 'name': await _name(name, except: id), if (note != null) 'note': _note(note)};
        if (after.entries.every((e) => old[e.key] == e.value)) return null;
        return TimeUndo('event_update', [await writeRow(s, 'big_events', {'id': id}, after, old)]);
      });

  /// 结束：只能结束进行中的；结束日不早于开始日。
  Future<TimeUndo> end(String id, {required int expectedRevision, required String date}) => s.tx(() async {
        final old = await _event(id, expectedRevision), d = _day(date);
        if (old['status'] != 'active') throw CommandRejected('not_active');
        if (d.compareTo(old['started_date'] as String) < 0) throw CommandRejected('end_before_start');
        return TimeUndo('event_update', [await writeRow(s, 'big_events', {'id': id}, {'status': 'ended', 'ended_date': d}, old)]);
      });

  /// 重新开始：已结束 → 进行中，结束日清空。
  Future<TimeUndo> reopen(String id, {required int expectedRevision}) => s.tx(() async {
        final old = await _event(id, expectedRevision);
        if (old['status'] != 'ended') throw CommandRejected('not_ended');
        return TimeUndo('event_update', [await writeRow(s, 'big_events', {'id': id}, {'status': 'active', 'ended_date': null}, old)]);
      });

  /// 软删：不显示、名字可再用；时间块与卡片关联原样保留（撤销时原样回来）。
  Future<TimeUndo> delete(String id, {required int expectedRevision}) => s.tx(() async {
        final old = await _event(id, expectedRevision);
        return TimeUndo('event_delete', [await writeRow(s, 'big_events', {'id': id}, {'deleted_utc_ms': s.now}, old)]);
      });

  /// 上移（-1）或下移（+1）：与相邻的未删除大事交换顺序；已在头尾时返回 null。
  Future<TimeUndo?> move(String id, int delta) => s.tx(() async {
        final list = await s.q('SELECT * FROM big_events WHERE deleted_utc_ms IS NULL ORDER BY sort_order, id');
        final i = list.indexWhere((r) => r['id'] == id), j = i + delta.sign;
        if (i < 0) throw CommandRejected('not_found');
        if (j < 0 || j >= list.length) return null;
        final a = list[i], b = list[j];
        return TimeUndo('event_move', [
          await writeRow(s, 'big_events', {'id': id}, {'sort_order': b['sort_order']}, a),
          await writeRow(s, 'big_events', {'id': b['id']}, {'sort_order': a['sort_order']}, b),
        ]);
      });

  /// 把卡片移出大事：linked → removed（永久保留，第 6 步 AI 不再挂；source 不变）。
  Future<TimeUndo> removeCard(String cardId, String bigEventId, {required int expectedRevision}) => s.tx(() async {
        final key = {'card_id': cardId, 'big_event_id': bigEventId};
        final old = (await s.q('SELECT * FROM card_event_links WHERE card_id=? AND big_event_id=?', [cardId, bigEventId])).firstOrNull;
        if (old == null || old['state'] != 'linked') throw CommandRejected('not_found');
        if (old['revision'] != expectedRevision) throw CommandRejected('stale');
        await _event(bigEventId, null);
        return TimeUndo('link_remove', [await writeRow(s, 'card_event_links', key, {'state': 'removed'}, old)]);
      });

  /// "跟 AI 说"的一轮（ai-roles §6.3）：按用户的意思挂上 [link]、移出 [unlink]，记为用户的结果（AI 以后不改）。
  /// 挂上：没有行 → 新建 source='user'；移出过的 → 改回 linked、source='user'。移出：linked → removed。
  /// 卡片已删的跳过；没有任何变化返回 null。一轮一个回执，撤销整轮。
  Future<TimeUndo?> applyChatLinks(String bigEventId, {required List<String> link, required List<String> unlink}) => s.tx(() async {
        await _event(bigEventId, null);
        final rows = <ReceiptRow>[];
        Future<Row?> row(String card) async =>
            (await s.q('SELECT * FROM card_event_links WHERE card_id=? AND big_event_id=?', [card, bigEventId])).firstOrNull;
        for (final card in link) {
          final c = (await s.q('SELECT revision FROM cards WHERE id=? AND deleted_utc_ms IS NULL', [card])).firstOrNull;
          if (c == null) continue;
          final old = await row(card), key = {'card_id': card, 'big_event_id': bigEventId};
          if (old == null) {
            await s.x("INSERT INTO card_event_links (card_id, big_event_id, source, state, basis_card_revision, created_utc_ms, updated_utc_ms) "
                "VALUES (?, ?, 'user', 'linked', ?, ?, ?)", [card, bigEventId, c['revision'], s.now, s.now]);
            rows.add(insertedRow('card_event_links', key));
          } else if (old['state'] == 'removed') {
            rows.add(await writeRow(s, 'card_event_links', key, {'state': 'linked', 'source': 'user', 'basis_card_revision': c['revision']}, old));
          }
        }
        for (final card in unlink) {
          final old = await row(card);
          if (old != null && old['state'] == 'linked') {
            rows.add(await writeRow(s, 'card_event_links', {'card_id': card, 'big_event_id': bigEventId}, {'state': 'removed'}, old));
          }
        }
        return rows.isEmpty ? null : TimeUndo('link_chat', rows);
      });

  /// 撤销刚才那一步：涉及的行必须没再改过（否则 later_changes）；名字已被别的大事占用 → name_taken；
  /// 撤销新建时已有块或卡片挂着它 → in_use（不偷偷解除关联）。
  Future<void> undo(TimeUndo u) => runUndo(s, u, () async {
        for (final r in u.rows) {
          if (!await unchangedSince(s, r)) throw CommandRejected('later_changes');
        }
        final head = u.rows.first, id = head.key['id'];
        switch (u.kind) {
          case 'event_create':
            final used = await s.q("SELECT 1 FROM time_blocks WHERE big_event_id=? AND deleted_utc_ms IS NULL "
                "UNION ALL SELECT 1 FROM card_event_links WHERE big_event_id=? AND state='linked' LIMIT 1", [id, id]);
            if (used.isNotEmpty) throw CommandRejected('in_use');
            await putRow(s, head, {'deleted_utc_ms': s.now});
          case 'event_update':
            if (head.before['name'] case final String n when await _nameTaken(n, except: id as String)) throw CommandRejected('name_taken');
            await putRow(s, head, head.before);
          case 'event_delete':
            final name = (await currentRow(s, head))!['name'] as String;
            if (await _nameTaken(name, except: id as String)) throw CommandRejected('name_taken');
            await putRow(s, head, {'deleted_utc_ms': null});
          case 'event_move' || 'link_remove':
            for (final r in u.rows) {
              await putRow(s, r, r.before);
            }
          case 'link_chat': // 新建的行删掉，改过的写回
            for (final r in u.rows) {
              if (r.before.isEmpty) {
                await s.x('DELETE FROM card_event_links WHERE card_id=? AND big_event_id=?', [r.key['card_id'], r.key['big_event_id']]);
              } else {
                await putRow(s, r, r.before);
              }
            }
          default:
            throw StateError(u.kind);
        }
      });
}
