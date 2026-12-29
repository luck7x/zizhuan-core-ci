// 用户动两个人之间的关系（docs/autobiography-plan.md §7.2 N6、docs/control-plan.md §2）。
// 划掉（strikePair）：两人之间从日记里记下的事全部划掉（重读也不写回同一张卡的），来龙去脉删掉；以后有新的事还会再写。那些是 AI 的东西，
// 不进命令日志，可以马上撤回（撤销条）。
// 你自己定的（PairCommands）：随便哪两个人，日记里没写到也行——是什么关系（可以有几个）、自己写的来龙去脉（AI 不改）、说过的话（AI 写的时候最信它）。
// 都走命令日志，能撤销；合并过的人按最后归到的那个算。
import '../../../infra/src/commands/command_log.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../knowledge/archive.dart' show pairKeyOf;
import '../ai/person_network_assets.dart' show peopleWebPromptVersion;
import 'people_web.dart' show rejectWeb;
import 'person_network.dart' show canonicalPeople;
import 'story_input.dart' show maxPairLabel;
import 'story_runner.dart' show pairStoryKind;

/// 撤回用的快照：划掉的记录、删掉的来龙去脉。
/// [web]：里面有 AI 主动连上的那一对（记着，以后不再连）。
typedef StruckPair = ({List<String> notes, List<Row> stories, String? web});

/// 划掉两个人（合并后的 id）之间从日记里看出来的关系。
Future<StruckPair> strikePair(Store s, String x, String y) => s.tx(() async {
      final canon = await canonicalPeople(s), pair = pairKeyOf(x, y);
      bool here(Row r) => pairKeyOf(canon[r['a_person_id']] ?? r['a_person_id'] as String, canon[r['b_person_id']] ?? r['b_person_id'] as String) == pair;
      final notes = [
        for (final r in await s.q("SELECT id, a_person_id, b_person_id FROM notes WHERE about = 'pair' AND revoked_utc_ms IS NULL"))
          if (here(r)) r['id'] as String,
      ];
      for (final id in notes) {
        await s.x('UPDATE notes SET revoked_utc_ms=? WHERE id=?', [s.now, id]);
      }
      final stories = [for (final r in await s.q('SELECT * FROM pair_stories')) if (here(r)) r];
      for (final r in stories) {
        await s.x('DELETE FROM pair_stories WHERE pair_key=?', [r['pair_key']]);
      }
      final web = stories.any((r) => r['prompt_version'] == peopleWebPromptVersion) ? pair : null;
      if (web != null) await rejectWeb(s, web, no: true);
      return (notes: notes, stories: stories, web: web);
    });

Future<void> undoStrikePair(Store s, StruckPair struck) => s.tx(() async {
      if (struck.web case final pair?) await rejectWeb(s, pair, no: false);
      for (final id in struck.notes) {
        await s.x('UPDATE notes SET revoked_utc_ms=NULL WHERE id=?', [id]);
      }
      for (final row in struck.stories) {
        await s.x('INSERT OR REPLACE INTO pair_stories (${row.keys.join(',')}) VALUES (${List.filled(row.length, '?').join(',')})', row.values.toList());
      }
    });

/// 你说过的、你自己写的来龙去脉。
typedef PairSayings = ({List<({String id, String date, String text})> says, String story});

/// 每一对现在有效的（键 = pairKeyOf，按合并后的人）。
Future<Map<String, PairSayings>> readPairWords(Store s, {Map<String, String>? canon}) async {
  final to = canon ?? await canonicalPeople(s), out = <String, PairSayings>{};
  for (final r in await s.q('SELECT * FROM pair_words WHERE revoked_utc_ms IS NULL ORDER BY created_utc_ms, rowid')) {
    final a = to[r['a_person_id']] ?? r['a_person_id'] as String, b = to[r['b_person_id']] ?? r['b_person_id'] as String;
    if (a == b) continue;
    final at = DateTime.fromMillisecondsSinceEpoch(r['created_utc_ms'] as int, isUtc: true).add(const Duration(hours: 8)); // 只给模型看是哪天说的
    final had = out[pairKeyOf(a, b)] ?? (says: const [], story: ''), text = r['text'] as String;
    out[pairKeyOf(a, b)] = r['kind'] == 'story' ? (says: had.says, story: text) : (says: [...had.says, (id: r['id'] as String, date: at.toIso8601String().substring(0, 10), text: text)], story: had.story);
  }
  return out;
}

/// 让 AI 把这一对重写一遍：存着的指纹作废，放弃过的、等着的任务清掉，下一轮就排上。
Future<void> rewritePair(Store s, String x, String y) => s.tx(() async {
      final pair = pairKeyOf(x, y);
      await s.x("UPDATE pair_stories SET source_hash='' WHERE pair_key=?", [pair]);
      await KindJobQueue(s, kind: pairStoryKind).forget([pair], reason: 'replaced');
    });

/// 重新整理这一天：记到过的每一对都重写一遍来龙去脉（等日子都读完了再排）。在调用方的事务里。
Future<void> rewriteStoriesOf(Store s, String date) async {
  final canon = await canonicalPeople(s);
  for (final r in await s.q("SELECT DISTINCT a_person_id, b_person_id FROM notes WHERE about='pair' AND logical_date=?", [date])) {
    await rewritePair(s, canon[r['a_person_id']] ?? r['a_person_id'] as String, canon[r['b_person_id']] ?? r['b_person_id'] as String);
  }
}

class PairCommands {
  PairCommands(this.s);
  final Store s;

  Future<({String a, String b, Map<String, String> canon})> _pair(String x, String y) async {
    final canon = await canonicalPeople(s), a = canon[x] ?? x, b = canon[y] ?? y;
    if (a == b || (await s.q('SELECT 1 FROM people WHERE id IN (?, ?) AND is_self = 0 AND archived_utc_ms IS NULL', [a, b])).length != 2) throw CommandRejected('no_person');
    final [first, second] = pairKeyOf(a, b).split('|');
    return (a: first, b: second, canon: canon);
  }

  Future<List<Row>> _rows(String sql, ({String a, String b, Map<String, String> canon}) p) async => [
        for (final r in await s.q(sql))
          if (pairKeyOf(p.canon[r['a_person_id']] ?? r['a_person_id'] as String, p.canon[r['b_person_id']] ?? r['b_person_id'] as String) == pairKeyOf(p.a, p.b)) r,
      ];

  static List<String> _clean(List<String> labels) {
    final out = [for (final l in {for (final l in labels) l.trim()}) if (l.isNotEmpty) l];
    if (out.any((l) => l.length > maxPairLabel)) throw CommandRejected('too_long');
    return out;
  }

  Future<void> _labels(CommandJournal log, String command, ({String a, String b, Map<String, String> canon}) p, List<String> labels) async {
    for (final r in await _rows("SELECT relation_key, a_person_id, b_person_id FROM user_relations WHERE state = 'active'", p)) {
      await log.revoke('user_relations', r['relation_key'] as String, command);
    }
    for (final (i, l) in labels.indexed) {
      await log.insertOwned('user_relations', command, {
        'relation_key': s.newId(), 'a_person_id': p.a, 'b_person_id': p.b, 'kind': 'other', 'directed': 0, 'period': 'current', 'label': l, 'state': 'active', 'created_utc_ms': s.now + i,
      });
    }
  }

  Future<void> _word(CommandJournal log, String command, ({String a, String b, Map<String, String> canon}) p, String kind, String text) =>
      log.insertOwned('pair_words', command, {'id': s.newId(), 'a_person_id': p.a, 'b_person_id': p.b, 'kind': kind, 'text': text, 'created_utc_ms': s.now});

  /// 他们是什么关系：现在就是这几个；空 = 去掉你定的，看日记和圈子怎么说。
  Future<String> setLabels(String x, String y, List<String> labels) => s.tx(() async {
        final want = _clean(labels), p = await _pair(x, y), log = CommandJournal(s);
        final command = await log.record('setPairLabel', args: {'a': p.a, 'b': p.b, 'label': want.join('、')});
        await _labels(log, command, p, want);
        return command;
      });

  /// 自己写来龙去脉：显示它，AI 不改；空 = 还给 AI 写。没有变化返回 null。
  Future<String?> setStory(String x, String y, String text) => s.tx(() async {
        final p = await _pair(x, y), old = await _rows("SELECT * FROM pair_words WHERE kind = 'story' AND revoked_utc_ms IS NULL", p), want = text.trim();
        if (old.isEmpty && want.isEmpty || old.length == 1 && old.single['text'] == want) return null;
        final log = CommandJournal(s), command = await log.record('setPairStory', args: {'a': p.a, 'b': p.b});
        for (final r in old) {
          await log.revoke('pair_words', r['id'] as String, command);
        }
        if (want.isNotEmpty) await _word(log, command, p, 'story', want);
        return command;
      });

  /// 记下你说过的一句（[labels] 给了就一起定下是什么关系）：一个命令，撤销时一起去掉。
  Future<String> say(String x, String y, String text, {List<String>? labels}) => s.tx(() async {
        final want = labels == null ? null : _clean(labels), said = text.trim(), p = await _pair(x, y);
        if (said.isEmpty && (want ?? const []).isEmpty) throw CommandRejected('empty');
        final log = CommandJournal(s), command = await log.record('sayPair', args: {'a': p.a, 'b': p.b});
        if (want != null) await _labels(log, command, p, want);
        if (said.isNotEmpty) await _word(log, command, p, 'say', said);
        return command;
      });

  /// 说过的一句不算了。已经去掉的返回 null。
  Future<String?> unsay(String id) => s.tx(() async {
        if ((await s.q('SELECT 1 FROM pair_words WHERE id=? AND revoked_utc_ms IS NULL', [id])).isEmpty) return null;
        final log = CommandJournal(s), command = await log.record('unsayPair');
        await log.revoke('pair_words', id, command);
        return command;
      });

  /// 去掉你给这一对定的全部：说法、说过的、自己写的。日记里看出来的不动（那个用"不对，划掉"）。没有可去的返回 null。
  Future<String?> clear(String x, String y) => s.tx(() async {
        final p = await _pair(x, y), words = await _rows('SELECT * FROM pair_words WHERE revoked_utc_ms IS NULL', p);
        final labels = await _rows("SELECT relation_key, a_person_id, b_person_id FROM user_relations WHERE state = 'active'", p);
        if (words.isEmpty && labels.isEmpty) return null;
        final log = CommandJournal(s), command = await log.record('clearPair', args: {'a': p.a, 'b': p.b});
        await _labels(log, command, p, const []);
        for (final r in words) {
          await log.revoke('pair_words', r['id'] as String, command);
        }
        return command;
      });
}
