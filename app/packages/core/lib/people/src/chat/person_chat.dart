// 和 AI 聊聊 TA 的存储与命令（docs/person-views-plan.md §4；人物是"我"时就是聊聊自己，docs/autobiography-plan.md §7.3 D）：一人可以有好几段对话，最新一段没作废的是当前对话；"清除上下文" = 新开一段
// （命令建的行，撤销就作废它，回到上一段）。每一轮 = "我"说的 + AI 回的 + AI 记下的条目；删几轮、去掉一条记下的都走命令日志，可以撤销。
// 发一句话本身不是命令（不进撤销）：要撤回就删掉那一轮。
import 'dart:convert';

import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';

/// 一轮对话。[notes]：AI 从这一轮记下的、还有效的条目。
typedef ChatTurn = ({String id, String user, String ai, int at, List<({String id, String text})> notes});

/// 一段对话（[current] = 当前这段）。
typedef ChatSession = ({String id, int at, bool current, List<ChatTurn> turns});

/// 压缩摘要：压进去的轮（按时间）与摘要文字。
typedef ChatSummary = ({String id, List<String> covered, String text});

/// 当前对话段的 id；还没聊过返回 null。
Future<String?> currentChatId(Store s, String personId) async =>
    (await s.q('SELECT id FROM person_chats WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms DESC, rowid DESC LIMIT 1', [personId]))
        .firstOrNull?['id'] as String?;

Future<List<ChatTurn>> readChatTurns(Store s, String chatId) async {
  final turns = await s.q('SELECT id, user_text, ai_text, created_utc_ms FROM person_chat_turns WHERE chat_id=? AND revoked_utc_ms IS NULL '
      'ORDER BY created_utc_ms, rowid', [chatId]);
  final notes = <String, List<({String id, String text})>>{};
  if (turns.isNotEmpty) {
    for (final r in await s.q('SELECT n.id, n.turn_id, n.text FROM person_chat_notes n JOIN person_chat_turns t ON t.id = n.turn_id '
        'WHERE t.chat_id=? AND n.revoked_utc_ms IS NULL ORDER BY n.ordinal', [chatId])) {
      (notes[r['turn_id'] as String] ??= []).add((id: r['id'] as String, text: r['text'] as String));
    }
  }
  return [
    for (final r in turns)
      (id: r['id'] as String, user: r['user_text'] as String, ai: r['ai_text'] as String, at: r['created_utc_ms'] as int, notes: notes[r['id']] ?? const []),
  ];
}

/// 这个人的全部对话段（旧的在前），每段带还有效的轮。
Future<List<ChatSession>> readChatSessions(Store s, String personId) async {
  final current = await currentChatId(s, personId);
  return [
    for (final r in await s.q('SELECT id, created_utc_ms FROM person_chats WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY created_utc_ms, rowid', [personId]))
      (id: r['id'] as String, at: r['created_utc_ms'] as int, current: r['id'] == current, turns: await readChatTurns(s, r['id'] as String)),
  ];
}

/// 这段对话现在还能用的摘要：压进去的轮都还在、而且正好是开头那几轮（中间删过一轮就不能用了，下次发送前重压）。
Future<ChatSummary?> validChatSummary(Store s, String chatId, List<String> activeTurnIds) async {
  for (final r in await s.q('SELECT id, covered_json, text FROM person_chat_summaries WHERE chat_id=? ORDER BY created_utc_ms DESC, rowid DESC', [chatId])) {
    final covered = (jsonDecode(r['covered_json'] as String) as List).cast<String>();
    if (covered.isNotEmpty && covered.length <= activeTurnIds.length && _prefix(covered, activeTurnIds)) {
      return (id: r['id'] as String, covered: covered, text: r['text'] as String);
    }
  }
  return null;
}

bool _prefix(List<String> a, List<String> b) {
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class PersonChatCommands {
  PersonChatCommands(this.s);
  final Store s;

  Future<void> _person(String id) async {
    if ((await s.q('SELECT 1 FROM people WHERE id=? AND archived_utc_ms IS NULL AND merged_into IS NULL', [id])).isEmpty) {
      throw CommandRejected('no_person');
    }
  }

  /// 记下一轮（发送成功后调）：还没有对话段就新开一段。[notes] 是 AI 记下的条目。返回这一轮的 id。
  Future<String> appendTurn(String personId, {required String user, required String ai, required String model, List<String> notes = const []}) =>
      s.tx(() async {
        await _person(personId);
        if (user.trim().isEmpty) throw CommandRejected('empty');
        var chat = await currentChatId(s, personId);
        if (chat == null) {
          chat = s.newId();
          await s.x('INSERT INTO person_chats (id, person_id, created_utc_ms) VALUES (?, ?, ?)', [chat, personId, s.now]);
        }
        final turn = s.newId();
        await s.x('INSERT INTO person_chat_turns (id, chat_id, person_id, user_text, ai_text, model, created_utc_ms) VALUES (?,?,?,?,?,?,?)',
            [turn, chat, personId, user.trim(), ai.trim(), model, s.now]);
        for (final (i, n) in [for (final n in notes) if (n.trim().isNotEmpty) n.trim()].indexed) {
          await s.x('INSERT INTO person_chat_notes (id, turn_id, person_id, ordinal, text, created_utc_ms) VALUES (?,?,?,?,?,?)',
              [s.newId(), turn, personId, i, n, s.now]);
        }
        return turn;
      });

  /// 删掉几轮（连同这几轮记下的条目）：一个命令，撤销时一起回来。
  Future<String> deleteTurns(List<String> turnIds) => s.tx(() async {
        final ids = turnIds.toSet().toList();
        if (ids.isEmpty) throw CommandRejected('empty');
        final rows = await s.q('SELECT id, person_id FROM person_chat_turns WHERE revoked_utc_ms IS NULL AND id IN (${List.filled(ids.length, '?').join(',')})', ids);
        if (rows.length != ids.length) throw CommandRejected('stale');
        final journal = CommandJournal(s);
        final command = await journal.record('deleteChatTurns', args: {'personId': rows.first['person_id'], 'turnIds': ids});
        for (final id in ids) {
          for (final n in await s.q('SELECT id FROM person_chat_notes WHERE turn_id=? AND revoked_utc_ms IS NULL', [id])) {
            await journal.revoke('person_chat_notes', n['id'] as String, command);
          }
          await journal.revoke('person_chat_turns', id, command);
        }
        return command;
      });

  /// 去掉 AI 记下的一条（画像不再用它）。
  Future<String> removeNote(String noteId) => s.tx(() async {
        final rows = await s.q('SELECT person_id FROM person_chat_notes WHERE id=? AND revoked_utc_ms IS NULL', [noteId]);
        if (rows.isEmpty) throw CommandRejected('stale');
        final journal = CommandJournal(s);
        final command = await journal.record('removeChatNote', args: {'personId': rows.single['person_id'], 'noteId': noteId});
        await journal.revoke('person_chat_notes', noteId, command);
        return command;
      });

  /// 清除上下文：新开一段对话（AI 看不到以前的对话；以前记下的照样算进画像）。还没聊过、或当前这段是空的，返回 null。
  Future<String?> clearContext(String personId) => s.tx(() async {
        await _person(personId);
        final chat = await currentChatId(s, personId);
        if (chat == null || (await readChatTurns(s, chat)).isEmpty) return null;
        final journal = CommandJournal(s);
        final command = await journal.record('clearPersonChat', args: {'personId': personId});
        await journal.insertOwned('person_chats', command, {'id': s.newId(), 'person_id': personId, 'created_utc_ms': s.now});
        return command;
      });

  /// 存一份压缩摘要（[covered] 是压进去的轮，按时间）。
  Future<void> saveSummary(String chatId, List<String> covered, String text, {required String model}) => s.x(
      'INSERT INTO person_chat_summaries (id, chat_id, covered_json, text, model, created_utc_ms) VALUES (?,?,?,?,?,?)',
      [s.newId(), chatId, jsonEncode(covered), text.trim(), model, s.now]);
}
