// 一对人的说法"不对，划掉"（docs/autobiography-plan.md §7.2 N6）：两人之间记下的事全部划掉（重读也不写回同一张卡的），来龙去脉删掉；
// 以后有新的事还会再写。可以马上撤回（撤销条）。这些是 AI 的东西，不进命令日志；"改成我的说法"是用户的，走 PeopleCommands.setPairLabel。
import '../../../infra/src/db/store.dart';
import '../knowledge/archive.dart' show pairKeyOf;
import 'person_network.dart' show canonicalPeople;

/// 撤回用的快照：划掉的记录、删掉的来龙去脉。
typedef StruckPair = ({List<String> notes, List<Row> stories});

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
      return (notes: notes, stories: stories);
    });

Future<void> undoStrikePair(Store s, StruckPair struck) => s.tx(() async {
      for (final id in struck.notes) {
        await s.x('UPDATE notes SET revoked_utc_ms=NULL WHERE id=?', [id]);
      }
      for (final row in struck.stories) {
        await s.x('INSERT OR REPLACE INTO pair_stories (${row.keys.join(',')}) VALUES (${List.filled(row.length, '?').join(',')})', row.values.toList());
      }
    });
