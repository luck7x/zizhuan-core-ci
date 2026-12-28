// 自画像的材料（docs/autobiography-plan.md §4.3、§7.3 B）：每天读一遍时记下的关于"我"的条目（notes，about = me，用 m1、m2……指代）、
// 在"聊聊自己"里说过的（u1……）、认识的人、大事、说不对的、一路走来已经写好的阶段和接着写的起点、上一版。
// 指纹只含条目、说过的和说不对的；认识的人、大事、阶段、上一版只供参考。条目太多时只给最近的，更早的由写好的阶段和上一版代表。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart';
import '../../../infra/src/db/store.dart';
import '../ai/person_network_assets.dart';
import '../knowledge/archive.dart' show addCircles, readArchive;
import '../network/person_network.dart' show canonicalPeople;
import 'chapters.dart';
import 'self_read.dart';

const selfMaxNotes = 600;

/// 第一次写自画像至少要有这么多条、来自这么多天。
const selfMinNotes = 10, selfMinDays = 3;

const _kinds = {'doing': '处境', 'feeling': '感受', 'care': '在意', 'want': '想要/怕', 'decide': '决定', 'held': '没说出口', 'habit': '习惯', 'selfsay': '自己说自己', 'said': '别人说你', 'toward': '对人'};

/// 一条能当依据的：日记里记下的（[card]、[quote] 是原话），或你亲口说的（[card] 为空）。
typedef SelfLine = ({String date, String text, String quote, String? card});

class SelfInput {
  const SelfInput({required this.selfId, required this.hash, required this.own, required this.message, required this.lines, required this.names, required this.days,
      required this.start, required this.last, required this.open, required this.chapters});
  final String selfId, hash, own, message;
  final Map<String, SelfLine> lines; // m1、u1 → 依据
  final Map<String, String> names; // 人名 → 人物 id
  final int days; // 条目来自几天
  final String start, last; // 一路走来：接着写的起点、最近一条的日期
  final Chapter? open; // 没写完的那一段
  final String chapters; // 现在的阶段的样子（发布时核对有没有被用户改过）
  bool get enough => lines.values.where((l) => l.card != null).length >= selfMinNotes && days >= selfMinDays;
}

/// 现在攒了多少（还没写第一版时给人看）：关于"我"的条目几条、来自几天。
Future<({int notes, int days})> selfProgress(Store s) async {
  final r = (await s.q("SELECT count(*) AS n, count(DISTINCT c.record_date) AS d FROM notes n JOIN cards c ON c.id = n.card_id AND c.deleted_utc_ms IS NULL "
      "WHERE n.about = 'me' AND n.revoked_utc_ms IS NULL")).single;
  return (notes: r['n'] as int, days: r['d'] as int);
}

/// 读材料；一条都没有、或还没有"我"这个人物（排任务时会建）时返回 null。
Future<SelfInput?> readSelfInput(Store s, {required String tzName}) async {
  final rows = await s.q("SELECT n.card_id, n.kind, n.text, n.quote, n.with_json, c.record_date FROM notes n JOIN cards c ON c.id = n.card_id AND c.deleted_utc_ms IS NULL "
      "WHERE n.about = 'me' AND n.revoked_utc_ms IS NULL ORDER BY c.record_date, c.input_utc_ms, n.rowid");
  final selfId = (await s.q('SELECT id FROM people WHERE is_self = 1')).firstOrNull?['id'] as String?;
  if (rows.isEmpty || selfId == null) return null;
  final archive = await readArchive(s), canon = await canonicalPeople(s), lines = <String, SelfLine>{}, diary = <String>[];
  await addCircles(s, archive);
  final used = rows.length > selfMaxNotes ? rows.sublist(rows.length - selfMaxNotes) : rows;
  for (final (i, r) in used.indexed) {
    final who = [for (final id in (jsonDecode(r['with_json'] as String) as List).cast<String>()) ?archive.byId[canon[id] ?? id]?.name];
    lines['m${i + 1}'] = (date: r['record_date'] as String, text: r['text'] as String, quote: r['quote'] as String, card: r['card_id'] as String);
    diary.add('[m${i + 1}] ${r['record_date']}（${_kinds[r['kind']] ?? '别的'}）${r['text']}｜原话：「${r['quote']}」${who.isEmpty ? '' : '｜涉及：${who.join('、')}'}');
  }
  final said = <String>[];
  for (final (i, r) in (await s.q('SELECT n.text, n.created_utc_ms FROM person_chat_notes n JOIN person_chat_turns t ON t.id = n.turn_id AND t.revoked_utc_ms IS NULL '
      'JOIN person_chats c ON c.id = t.chat_id AND c.revoked_utc_ms IS NULL WHERE n.person_id = ? AND n.revoked_utc_ms IS NULL ORDER BY n.created_utc_ms, n.ordinal, n.id', [selfId])).indexed) {
    final w = utcMsToWall(tzName, r['created_utc_ms'] as int), date = '${w.year}-${'${w.month}'.padLeft(2, '0')}-${'${w.day}'.padLeft(2, '0')}';
    lines['u${i + 1}'] = (date: date, text: r['text'] as String, quote: r['text'] as String, card: null);
    said.add('[u${i + 1}] $date ${r['text']}');
  }
  final wrong = [for (final r in await s.q('SELECT text FROM portrait_revocations WHERE person_id = ? ORDER BY created_utc_ms', [selfId])) r['text'] as String];
  final events = [
    for (final r in await s.q('SELECT name, status, started_date, ended_date FROM big_events WHERE deleted_utc_ms IS NULL ORDER BY started_date'))
      '${r['name']}（${r['started_date']} 开始${r['status'] == 'ended' ? '，${r['ended_date'] ?? ''} 结束' : '，进行中'}）',
  ];
  final chapters = await readChapters(s), sealed = [for (final c in chapters) if (c.sealed) c], open = chapters.where((c) => !c.sealed).lastOrNull;
  final first = rows.first['record_date'] as String, last = rows.last['record_date'] as String;
  final start = open?.from ?? (sealed.isEmpty ? first : dayAfter(sealed.last.to ?? last));
  final days = {for (final r in rows) r['record_date'] as String}.length, ownLines = [...said, ...wrong];
  final message = [
    '认识的人：',
    if (archive.people.isEmpty) '（还没有）',
    for (final p in archive.people) '- ${p.name}${p.gender.isEmpty ? '' : '（${p.gender}）'}：${[if (p.toMe.isNotEmpty) p.toMe.join('、'), if (p.circles.isNotEmpty) '圈子 ${p.circles.join('、')}', if (p.toMe.isEmpty && p.circles.isEmpty) '没写关系'].join('；')}',
    '\n大事：${events.isEmpty ? '没有' : events.join('、')}',
    '\n逐日记下的条目（记了 $days 天、${rows.length} 条，$first 到 $last${used.length < rows.length ? '；更早的 ${rows.length - used.length} 条没有放进来' : ''}）：',
    ...diary,
    if (said.isNotEmpty) ...['\n你亲口说过的：', ...said],
    if (wrong.isNotEmpty) ...['\n你说不对的（不要再写，也不要换个说法再写）：', for (final t in wrong) '- $t'],
    if (sealed.isNotEmpty) ...['\n已经写好的阶段（不要重写，也不要再输出）：', for (final c in sealed) '- ${c.from} 到 ${c.to}「${c.title}」：${c.text}'],
    if (chapters.isNotEmpty) '\n接着写的起点：$start${open == null ? '' : '。没写完的这一段现在是「${open.title}」：${open.text}'}',
    ...await _previous(s, lines, wrong.toSet()),
  ].join('\n');
  return SelfInput(selfId: selfId, hash: contentHash(jsonEncode([selfPortraitPromptVersion, ...diary, ...ownLines])), own: contentHash(jsonEncode(ownLines)), message: message,
      lines: lines, names: {for (final p in archive.people) p.name: p.id}, days: days, start: start, last: last, open: open, chapters: chaptersSignature(chapters));
}

/// 上一版自画像：做派、在意的、躲着的和在不同的人面前（仍然成立的原样保留）；划掉的不带。
Future<List<String>> _previous(Store s, Map<String, SelfLine> lines, Set<String> wrong) async {
  final self = await readSelfPortrait(s);
  if (self == null) return const [];
  List<String> ids(SelfPart p) => [
        for (final b in p.basis) ...[for (final e in lines.entries) if (e.value.card == b.card && e.value.quote == b.quote) e.key].take(1),
      ];
  return [
    '\n上一版自画像：',
    jsonEncode({
      'traits': [for (final t in self.traits) {'lens': t.kind, 'title': t.title, 'text': t.text, 'ids': ids(t)}],
      'with': [for (final w in self.withPeople) {'person': w.title, 'text': w.text, 'ids': ids(w)}],
    }),
  ];
}
