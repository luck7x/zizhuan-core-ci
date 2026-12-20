// 和 AI 聊聊 TA 的一句话（docs/person-views-plan.md §4）：材料（和画像同一份输入：卡片带"他 / 她"标注、关系网、你的资料与看法、
// 你在聊天里说过的、划掉的结论）+ AI 现在的画像 + 之前对话的摘要 + 最近几轮原话 + 这一句 → 画像模型 → 回答、记下的条目、资料建议。
// 压缩（默认开）：没压缩的对话超过 [chatCompactChars] 字时，把最近 [chatKeepTurns] 轮以前的压成摘要再发。压缩失败就照原样发，不耽误这一句。
// 你说一句才调一次模型，不进后台队列、不占每日额度。
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/settings_kv.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_model.dart';
import '../commands/person_profiles.dart' show genderLabel, relationLabel, readPersonThoughts;
import '../network/person_network.dart' show readNetwork;
import '../portrait/portrait_input.dart';
import '../portrait/portrait_jobs.dart' show portraitToday;
import '../portrait/portrait_read.dart' show readPortraitView;
import 'person_chat.dart';

const chatKeepTurns = 6, chatCompactChars = 12000;

/// 设置：压缩较早的对话（默认开；值为 '0' 时关）。
const personChatCompactSetting = 'person_chat_compact';

Future<bool> chatCompactOn(Store s) async => await readSetting(s, personChatCompactSetting) != '0';

Future<void> setChatCompact(Store s, bool on) => writeSetting(s, personChatCompactSetting, on ? '1' : '0');

/// 一句话的结果：[error] 非空时什么都没记（给人看的一句话）；否则 [turnId] 是记下的那一轮。
typedef ChatOutcome = ({String? error, String reply, String? turnId, List<String> notes, List<({String label, String value})> fields});

ChatOutcome _fail(String why) => (error: why, reply: '', turnId: null, notes: const [], fields: const []);

String chatError(ProviderErrorKind? e) => switch (e) {
      ProviderErrorKind.auth => '密钥不被接受，请到设置里检查',
      ProviderErrorKind.paymentRequired => '账户余额不足',
      ProviderErrorKind.network || ProviderErrorKind.timeout || ProviderErrorKind.unavailable => '连不上模型服务，稍后再试',
      ProviderErrorKind.rateLimited => '请求太频繁了，等一会儿再说',
      _ => '这次没得到能用的回答，再说一次试试',
    };

/// 发给模型的材料：画像的输入 + AI 现在的画像。TA 还没有卡片时只给名字、资料和看法。
Future<String?> chatDossier(Store s, String personId, {required String tzName}) async {
  final person = (await s.q('SELECT display_name FROM people WHERE id=? AND is_self=0 AND merged_into IS NULL AND archived_utc_ms IS NULL', [personId]))
      .firstOrNull;
  if (person == null) return null;
  final name = person['display_name'] as String;
  final input = await readPortraitInput(s, personId, await readNetwork(s, today: portraitToday(s, tzName)));
  final lines = <String>[];
  if (input != null) {
    lines.add(input.message);
  } else {
    lines.addAll(['分析对象：$name', '（还没有和 $name 有关的卡片）', '\n用户自己的认识（只读参考）：']);
    for (final r in await s.q('SELECT label, value FROM person_fields WHERE person_id=? AND revoked_utc_ms IS NULL ORDER BY position, created_utc_ms', [personId])) {
      if ((r['value'] as String).trim().isNotEmpty) lines.add('- ${r['label']}：${r['value']}');
    }
    for (final t in await readPersonThoughts(s, personId, oldestFirst: true)) {
      lines.add('- 你的看法：${t.text}');
    }
  }
  final view = await readPortraitView(s, personId);
  final p = view.portrait;
  if (p != null) {
    final keep = [for (final f in (p['findings'] as List?) ?? const []) if (f is Map && !view.revoked.containsKey(f['statement'])) '- ${f['statement']}'];
    final tags = [for (final t in (p['tags'] as List?) ?? const []) if (t is Map && !view.revoked.containsKey(t['text'])) '${t['text']}'];
    lines.addAll([
      '\nAI 现在的画像（不一定对，用户可能正想纠正它）：',
      '综合：${p['summary']}',
      if (tags.isNotEmpty) '标签：${tags.join('、')}',
      if (keep.isNotEmpty) ...['分析：', ...keep],
    ]);
  }
  return lines.join('\n');
}

String _turnLines(Iterable<ChatTurn> turns) => [for (final t in turns) '我：${t.user}\n你：${t.ai}'].join('\n');

int _chars(Iterable<ChatTurn> turns) => turns.fold(0, (n, t) => n + t.user.length + t.ai.length);

/// 说一句。[chat] = 画像模型的聊天任务；[compact] = 同一个模型的压缩任务（null = 不压缩）。
Future<ChatOutcome> askPersonChat(Store s, String personId, String text,
    {required StructuredTaskModel chat, StructuredTaskModel? compact, required String tzName}) async {
  final said = text.trim();
  if (said.isEmpty) return _fail('先说点什么');
  if (!chat.hasCredentials) return _fail('还没填模型服务，请到设置里填好');
  final dossier = await chatDossier(s, personId, tzName: tzName);
  if (dossier == null) return _fail('这个人已经不在了');
  final name = (await s.q('SELECT display_name FROM people WHERE id=?', [personId])).single['display_name'] as String;
  final chatId = await currentChatId(s, personId);
  final turns = chatId == null ? const <ChatTurn>[] : await readChatTurns(s, chatId);
  var summary = chatId == null ? null : await validChatSummary(s, chatId, [for (final t in turns) t.id]);
  var rest = turns.skip(summary?.covered.length ?? 0).toList();
  if (compact != null && compact.hasCredentials && chatId != null && await chatCompactOn(s) && rest.length > chatKeepTurns &&
      _chars(rest) > chatCompactChars) {
    final cut = rest.sublist(0, rest.length - chatKeepTurns);
    final r = await compact.request([
      {
        'role': 'user',
        'content': ['人物：$name', '之前的摘要：${summary?.text ?? '（没有）'}', '要压缩的对话：', _turnLines(cut)].join('\n'),
      }
    ], beforeRequest: () async {});
    final text = r.error == null && r.raw is Map && (r.raw as Map)['summary'] is String ? ((r.raw as Map)['summary'] as String).trim() : '';
    if (text.isNotEmpty) {
      final covered = [...?summary?.covered, for (final t in cut) t.id];
      await PersonChatCommands(s).saveSummary(chatId, covered, text, model: compact.model);
      summary = (id: '', covered: covered, text: text);
      rest = rest.sublist(cut.length);
    }
  }
  final message = [
    dossier,
    if (summary != null) '\n之前对话的摘要：\n${summary.text}',
    if (rest.isNotEmpty) '\n最近的对话：\n${_turnLines(rest)}',
    '\n我刚说：$said',
  ].join('\n');
  final r = await chat.request([{'role': 'user', 'content': message}], beforeRequest: () async {});
  if (r.error != null) return _fail(chatError(r.error));
  final raw = r.raw;
  final reply = raw is Map && raw['reply'] is String ? (raw['reply'] as String).trim() : '';
  if (reply.isEmpty) return _fail(chatError(ProviderErrorKind.badResponse));
  final notes = [for (final n in (raw as Map)['remember'] is List ? raw['remember'] as List : const []) if (n is String && n.trim().isNotEmpty) n.trim()];
  final fields = <({String label, String value})>[];
  for (final f in raw['fields'] is List ? raw['fields'] as List : const []) {
    if (f is! Map || f['value'] is! String) continue;
    final label = f['label'], value = (f['value'] as String).trim();
    if (label == genderLabel && const {'男', '女'}.contains(value) || label == relationLabel && value.isNotEmpty && value.length <= 12) {
      fields.add((label: label as String, value: value));
    }
  }
  final turn = await PersonChatCommands(s).appendTurn(personId, user: said, ai: reply, model: chat.model, notes: notes);
  return (error: null, reply: reply, turnId: turn, notes: notes, fields: fields);
}
