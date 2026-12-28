// 和 AI 聊同路人（docs/control-plan.md §3）：一个对话聊所有人。材料 = 每个人（和你的关系、性别、圈子）+ 已知的每一段关系（你定的 / 日记里看出来的）+
// 最近几轮 + 这一句 → 画像模型 → 回答，和这次听到的：谁和谁现在是哪几种关系、你怎么说的；谁和你是什么关系。
// 听到的马上记上（每一条一个命令，点 × 就是撤销它）。两个人的面板里"跟 AI 说一句"走的也是这里，只是多告诉它正在说谁。
// 名字对不上的不记，由 AI 在回答里问；不自己建人。你说一句才调一次模型，不进后台队列。
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_model.dart';
import '../commands/people.dart' show PeopleCommands;
import '../commands/person_profiles.dart' show relationLabel;
import '../knowledge/archive.dart';
import '../network/circles.dart';
import '../network/pair_edit.dart';
import '../network/person_network.dart';
import '../network/story_input.dart' show maxPairLabel;
import '../portrait/portrait_jobs.dart' show portraitToday;
import 'chat_session.dart' show chatError;

const peopleChatKeepTurns = 12;

/// 这一轮记下的一条：[command] 撤销它就去掉；[undone] 已经去掉了。
typedef PeopleChatGot = ({String command, String text, bool undone});
typedef PeopleChatTurn = ({String id, String user, String ai, int at, List<PeopleChatGot> got});

/// 没清空的各轮（旧的在前）。
Future<List<PeopleChatTurn>> readPeopleChat(Store s) async {
  final rows = await s.q('SELECT * FROM people_chat_turns WHERE cleared_utc_ms IS NULL ORDER BY created_utc_ms, rowid');
  final got = {for (final r in rows) r['id']: (jsonDecode(r['got_json'] as String) as List).cast<Map>()};
  final undone = {
    for (final r in await s.q("SELECT id FROM command_log WHERE undone_utc_ms IS NOT NULL AND kind IN ('sayPair', 'setPersonField')")) r['id'] as String,
  };
  return [
    for (final r in rows)
      (id: r['id'] as String, user: r['user_text'] as String, ai: r['ai_text'] as String, at: r['created_utc_ms'] as int,
        got: [for (final g in got[r['id']]!) (command: g['command'] as String, text: g['text'] as String, undone: undone.contains(g['command']))]),
  ];
}

/// 清空对话：以前说的不再显示、不再发给 AI；记下的照样算。
Future<void> clearPeopleChat(Store s) => s.x('UPDATE people_chat_turns SET cleared_utc_ms = ? WHERE cleared_utc_ms IS NULL', [s.now]);

/// 发给模型的材料。
Future<({String text, PersonArchive archive, PersonNetwork net})> peopleDossier(Store s, {required String tzName}) async {
  final archive = await readArchive(s), net = await readNetwork(s, today: portraitToday(s, tzName));
  await addCircles(s, archive);
  final circles = await readCircles(s);
  final text = [
    '他认识的人：',
    if (archive.people.isEmpty) '（还没有）',
    for (final p in archive.people)
      '- ${[
        '${p.name}${p.gender.isEmpty ? '' : '（${p.gender}）'}',
        if (p.aliases.isNotEmpty) '也叫 ${p.aliases.join('、')}',
        '和他：${p.toMe.isEmpty ? '没写' : p.toMe.join('、')}',
        if (p.circles.isNotEmpty) '圈子：${p.circles.join('、')}',
      ].join('｜')}',
    '\n圈子里的人互相是什么：',
    if (circles.every((c) => c.bond.isEmpty)) '（没写）',
    for (final c in circles) if (c.bond.isNotEmpty) '- ${c.name}：${c.bond}',
    '\n已经知道的关系：',
    if (net.links.every((l) => l.labels.isEmpty && l.told.isEmpty)) '（还没有）',
    for (final l in net.links)
      if (l.labels.isNotEmpty || l.told.isNotEmpty)
        '- ${net.names[l.a]}、${net.names[l.b]}：${l.label}（${l.labels.isNotEmpty ? '他自己定的' : '从日记里看出来的'}）${l.story.length > 80 ? '${l.story.substring(0, 80)}…' : l.story}',
  ].join('\n');
  return (text: text, archive: archive, net: net);
}

typedef PeopleChatOutcome = ({String? error, String reply, List<PeopleChatGot> got});

/// 说一句。[about]：正在说哪两个人（面板里说的）。
Future<PeopleChatOutcome> askPeopleChat(Store s, String text, {required PeopleCommands people, required StructuredTaskModel chat, required String tzName, (String, String)? about}) async {
  PeopleChatOutcome fail(String why) => (error: why, reply: '', got: const []);
  final said = text.trim();
  if (said.isEmpty) return fail('先说点什么');
  if (!chat.hasCredentials) return fail('还没填模型服务，请到设置里填好');
  final (text: dossier, :archive, :net) = await peopleDossier(s, tzName: tzName);
  final before = await readPeopleChat(s), recent = before.length > peopleChatKeepTurns ? before.sublist(before.length - peopleChatKeepTurns) : before;
  final pair = about == null ? null : [net.names[about.$1], net.names[about.$2]].nonNulls.toList();
  final r = await chat.request([
    {
      'role': 'user',
      'content': [
        dossier,
        if (recent.isNotEmpty) '\n最近的对话：\n${[for (final t in recent) '他：${t.user}\n你：${t.ai}'].join('\n')}',
        if (pair != null && pair.length == 2) '\n正在说这两个人：${pair.join('、')}',
        '\n他刚说：$said',
      ].join('\n'),
    }
  ], beforeRequest: () async {});
  if (r.error != null) return fail(chatError(r.error));
  final raw = r.raw, reply = raw is Map && raw['reply'] is String ? (raw['reply'] as String).trim() : '';
  if (reply.isEmpty) return fail(chatError(ProviderErrorKind.badResponse));
  final got = await s.tx(() async {
    final ids = <String, String>{for (final p in archive.people) for (final a in p.aliases) a: p.id, for (final p in archive.people) p.name: p.id}, edit = PairCommands(s), out = <PeopleChatGot>[];
    List<String> words(Object? v) => [for (final x in {for (final x in v is List ? v : const []) if (x is String) x.trim()}) if (x.isNotEmpty && x.length <= maxPairLabel) x];
    for (final l in (raw as Map)['links'] is List ? raw['links'] as List : const []) {
      if (l is! Map) continue;
      final a = ids['${l['a']}'.trim()], b = ids['${l['b']}'.trim()], say = l['say'] is String ? (l['say'] as String).trim() : '';
      final names = [net.names[a], net.names[b]].nonNulls.toList(), labels = [for (final x in words(l['labels'])) if (!names.any(x.contains)) x];
      if (names.length != 2 || a == b || labels.isEmpty && say.isEmpty) continue;
      final now = net.between(a!, b!)?.labels ?? const <String>[];
      try {
        final command = await edit.say(a, b, say, labels: labels.isEmpty ? now : labels);
        out.add((command: command, text: '${names.join('、')}：${labels.isEmpty ? say : labels.join('、')}', undone: false));
      } on CommandRejected {
        continue; // 这个人刚被合并、归档
      }
    }
    for (final m in raw['mine'] is List ? raw['mine'] as List : const []) {
      if (m is! Map) continue;
      final id = ids['${m['who']}'.trim()], relations = words(m['relations']);
      if (id == null || relations.isEmpty) continue;
      try {
        final command = await people.setFieldValues(id, relationLabel, relations);
        if (command != null) out.add((command: command, text: '${archive.byId[id]!.name} 是你的${relations.join('、')}', undone: false));
      } on CommandRejected {
        continue;
      }
    }
    await s.x('INSERT INTO people_chat_turns (id, user_text, ai_text, got_json, model, created_utc_ms) VALUES (?, ?, ?, ?, ?, ?)',
        [s.newId(), said, reply, jsonEncode([for (final g in out) {'command': g.command, 'text': g.text}]), chat.model, s.now]);
    return out;
  });
  return (error: null, reply: reply, got: got);
}
