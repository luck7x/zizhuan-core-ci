// 一路走来（docs/autobiography-plan.md §7.3 C）：按时间首尾相接的几段。定稿的 AI 不再碰；最后一段没定稿，每次更新时续写。
// 用户能改名、改开头的日子、和上一段合并：作废旧行、新建一行，走命令日志，能撤销；命令里记下碰过的行（args.rows），
// AI 续写过以后那些行就没了，再撤销会说"变了"，不会把旧的一段塞回来和新的重叠。
import 'dart:convert';

import '../../../base/src/content_hash.dart';
import '../../../base/src/logical_day.dart' show plusDays;
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import 'self_read.dart';

class Chapter {
  const Chapter({required this.id, required this.title, required this.from, required this.to, required this.text, required this.people, required this.basis, required this.sealed,
      required this.titled});
  final String id, title, from, text;
  final String? to; // 空 = 到现在
  final List<String> people;
  final List<SelfBasis> basis;
  final bool sealed, titled;
}

String dayAfter(String date, [int days = 1]) => plusDays(DateTime.parse('${date}T00:00:00Z'), days).toIso8601String().substring(0, 10);

/// 现在的各段（旧的在前）。
Future<List<Chapter>> readChapters(Store s) async => [
      for (final r in await s.q('SELECT * FROM chapters WHERE revoked_utc_ms IS NULL ORDER BY from_date, created_utc_ms, id'))
        Chapter(id: r['id'] as String, title: r['title'] as String, from: r['from_date'] as String, to: r['to_date'] as String?, text: r['text'] as String,
            people: (jsonDecode(r['people_json'] as String) as List).cast<String>(), basis: basisOf(jsonDecode(r['basis_json'] as String)), sealed: r['sealed'] == 1, titled: r['titled'] == 1),
    ];

/// 现在的阶段的样子：发布 AI 写的之前核对，请求期间用户改过就不发布、重来。
String chaptersSignature(List<Chapter> l) => contentHash(jsonEncode([for (final c in l) [c.id, c.title, c.from, c.to, c.text, c.sealed]]));

/// 模型写的一段。
typedef ChapterDraft = ({String title, String from, String text, List<String> people, List<SelfBasis> basis});

/// 把模型写的接在定稿的后面（在发布的事务里）：换掉没定稿的那一段；除最后一段外都定稿。用户起过名字的那段，名字不动。
/// [drafts] 按开头的日子排好、第一段从接着写的起点开始（核对时做过）；空的就什么都不动。
Future<void> writeChapters(Store s, List<ChapterDraft> drafts, Chapter? open) async {
  if (drafts.isEmpty) return;
  // 作废过的旧行（用户改名、合并留下的）里，落在这段日子里的一起清掉：撤销不了，也就不会和新的重叠
  await s.x('DELETE FROM chapters WHERE id = ? OR revoked_utc_ms IS NOT NULL AND COALESCE(to_date, ?) >= ?', [open?.id, '9999-12-31', drafts.first.from]);
  for (final (i, d) in drafts.indexed) {
    final last = i == drafts.length - 1, keep = i == 0 && (open?.titled ?? false);
    await s.x('INSERT INTO chapters (id, title, from_date, to_date, text, people_json, basis_json, sealed, titled, created_utc_ms) VALUES (?,?,?,?,?,?,?,?,?,?)', [
      s.newId(), keep ? open!.title : d.title, d.from, last ? null : dayAfter(drafts[i + 1].from, -1), d.text, jsonEncode(d.people), jsonEncode(basisJson(d.basis)), last ? 0 : 1,
      keep ? 1 : 0, s.now,
    ]);
  }
}

class ChapterCommands {
  ChapterCommands(this.s);
  final Store s;

  Map<String, Object?> _row(Chapter c, {String? title, String? from, String? to, bool openEnd = false, String? text, List<String>? people, List<SelfBasis>? basis, bool? titled}) => {
        'id': s.newId(), 'title': title ?? c.title, 'from_date': from ?? c.from, 'to_date': openEnd ? null : to ?? c.to, 'text': text ?? c.text,
        'people_json': jsonEncode(people ?? c.people), 'basis_json': jsonEncode(basisJson(basis ?? c.basis)), 'sealed': c.sealed ? 1 : 0, 'titled': titled ?? c.titled ? 1 : 0,
        'created_utc_ms': s.now,
      };

  /// 换掉几段（同一个命令，撤销时一起回来）。
  Future<String> _replace(String kind, List<Chapter> old, List<Map<String, Object?>> next) async {
    final log = CommandJournal(s);
    final command = await log.record(kind, args: {'rows': {'chapters': [for (final c in old) c.id, for (final n in next) n['id']]}});
    for (final c in old) {
      await log.revoke('chapters', c.id, command);
    }
    for (final n in next) {
      await log.insertOwned('chapters', command, n);
    }
    return command;
  }

  Future<(List<Chapter>, int)> _at(String id) async {
    final all = await readChapters(s), i = all.indexWhere((c) => c.id == id);
    if (i < 0) throw CommandRejected('stale');
    return (all, i);
  }

  Future<String> rename(String id, String title) => s.tx(() async {
        final (all, i) = await _at(id);
        final name = title.trim();
        if (name.isEmpty) throw CommandRejected('empty');
        return _replace('renameChapter', [all[i]], [_row(all[i], title: name, titled: true)]);
      });

  /// 改这一段开头的日子，上一段跟着收短或拉长。要落在上一段开头之后、这一段结束之前。
  Future<String> moveStart(String id, String from) => s.tx(() async {
        final (all, i) = await _at(id);
        final c = all[i];
        if (i == 0 || from.compareTo(all[i - 1].from) <= 0 || c.to != null && from.compareTo(c.to!) > 0) throw CommandRejected('invalid_value');
        return _replace('moveChapterStart', [all[i - 1], c], [_row(all[i - 1], to: dayAfter(from, -1)), _row(c, from: from)]);
      });

  /// 并进上一段：名字用上一段的，两段话接起来，起止连起来。
  Future<String> mergeIntoPrevious(String id) => s.tx(() async {
        final (all, i) = await _at(id);
        final c = all[i];
        if (i == 0) throw CommandRejected('invalid_value');
        final p = all[i - 1];
        return _replace('mergeChapters', [p, c], [
          _row(c, title: p.title, from: p.from, openEnd: c.to == null, text: '${p.text}\n${c.text}', people: {...p.people, ...c.people}.toList(), basis: [...p.basis, ...c.basis], titled: true),
        ]);
      });
}
