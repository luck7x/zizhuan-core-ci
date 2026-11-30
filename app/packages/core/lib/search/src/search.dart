import 'tokenizer.dart';
import '../../infra/src/db/store.dart';
import 'search_index_store.dart' show searchKinds, refreshSearchIndex;

export 'tokenizer.dart' show normalizeSearchText, searchTokens;
export 'search_index_store.dart' show rebuildSearchIndex;

typedef SearchHit = ({String kind, String id, double score});
typedef SearchPerson = ({
  String id,
  String name,
  int palette,
  int? colorLightArgb,
  int? colorDarkArgb,
  double score,
});
typedef SearchThread = ({String id, String title, String status, double score});
typedef SearchCard = ({
  String id,
  String text,
  String recordDate,
  int inputUtcMs,
  int inputOffsetMin,
  double score,
});

/// 三组均按相关度升序。卡片含原文 / 事件摘要命中，以及提到命中人物的卡片。
/// 日期和偏移保留数据库语义，由界面按 recordDate / inputOffsetMin 显示。
class SearchResults {
  const SearchResults({
    required this.people,
    required this.threads,
    required this.cards,
  });
  final List<SearchPerson> people;
  final List<SearchThread> threads;
  final List<SearchCard> cards;
}

String _escapeLike(String value) =>
    value.replaceAll(r'\', r'\\').replaceAll('%', r'\%').replaceAll('_', r'\_');

/// 参数绑定且每个 MATCH 词单独加引号，用户输入从不作为 FTS 运算符。
/// 单字（含字面标点）用原文列 LIKE 兜底，避免二字组漏召回。
Future<List<SearchHit>> searchIndex(
  Store s,
  String query, {
  Set<String>? kinds,
  int limit = 50,
}) => s.tx(() async {
  // 原始 SQL 也由触发器记脏；查询前补齐，避免漏掉未走 Store 的写入。
  await refreshSearchIndex(s.db);
  final normalized = normalizeSearchText(query).trim();
  final selected = kinds == null
      ? searchKinds
      : kinds.intersection(searchKinds);
  if (normalized.isEmpty || selected.isEmpty || limit <= 0) return [];
  final tokens = searchTokens(normalized).toSet();
  final like = normalized.runes.length == 1 || tokens.isEmpty;
  final filter = List.filled(selected.length, '?').join(',');
  final rows = await s.q(
    like
        ? "SELECT kind,owner_id,0.0 AS score FROM search_index WHERE kind IN ($filter) "
              r"AND (title_raw LIKE ? ESCAPE '\' OR body_raw LIKE ? ESCAPE '\') ORDER BY kind,owner_id LIMIT ?"
        : 'SELECT kind,owner_id,bm25(search_index) AS score FROM search_index '
              'WHERE kind IN ($filter) AND search_index MATCH ? ORDER BY score,kind,owner_id LIMIT ?',
    [
      ...selected,
      if (like) ...[
        '%${_escapeLike(normalized)}%',
        '%${_escapeLike(normalized)}%',
      ] else
        '{title body} : (${tokens.map((word) => '"${word.replaceAll('"', '""')}"').join(' OR ')})',
      limit,
    ],
  );
  return [
    for (final row in rows)
      (
        kind: row['kind'] as String,
        id: row['owner_id'] as String,
        score: (row['score'] as num).toDouble(),
      ),
  ];
});

/// 面向搜索页；人物 / 事件线别名与名字享有相同的检索入口。
Future<SearchResults> searchAll(Store s, String query) => s.tx(() async {
  final peopleHits = await searchIndex(s, query, kinds: {'person'}, limit: 200);
  final threadHits = await searchIndex(s, query, kinds: {'thread'}, limit: 200);
  final cardScores = <String, double>{};
  void scoreCard(String id, double score) {
    final old = cardScores[id];
    if (old == null || score < old) cardScores[id] = score;
  }

  final people = <SearchPerson>[], threads = <SearchThread>[];
  for (final hit in peopleHits) {
    final rows = await s.q(
      'SELECT * FROM people WHERE id=? AND is_self=0 '
      'AND merged_into IS NULL AND archived_utc_ms IS NULL',
      [hit.id],
    );
    if (rows.isEmpty) continue;
    final p = rows.single;
    people.add((
      id: hit.id,
      name: p['display_name'] as String,
      palette: p['palette_id'] as int,
      colorLightArgb: p['color_light_argb'] as int?,
      colorDarkArgb: p['color_dark_argb'] as int?,
      score: hit.score,
    ));
    for (final row in await s.q(
      'SELECT DISTINCT e.card_id FROM card_people m '
      'JOIN events e ON e.event_key=m.evidence_key JOIN cards c ON c.id=e.card_id '
      'WHERE m.person_id=? AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision '
      'AND e.source_run_id=c.current_run_id',
      [hit.id],
    )) {
      scoreCard(row['card_id'] as String, hit.score);
    }
  }
  for (final hit in threadHits) {
    final rows = await s.q(
      'SELECT title,status FROM threads WHERE id=? AND archived_utc_ms IS NULL',
      [hit.id],
    );
    if (rows.isNotEmpty) {
      threads.add((
        id: hit.id,
        title: rows.single['title'] as String,
        status: rows.single['status'] as String,
        score: hit.score,
      ));
    }
  }
  for (final hit in await searchIndex(s, query, kinds: {'card'}, limit: 200)) {
    scoreCard(hit.id, hit.score);
  }
  for (final hit in await searchIndex(s, query, kinds: {'event'}, limit: 200)) {
    final rows = await s.q('SELECT card_id FROM events WHERE event_key=?', [
      hit.id,
    ]);
    if (rows.isNotEmpty) scoreCard(rows.single['card_id'] as String, hit.score);
  }
  final ordered = cardScores.keys.toList()
    ..sort((a, b) {
      final score = cardScores[a]!.compareTo(cardScores[b]!);
      return score != 0 ? score : a.compareTo(b);
    });
  final cards = <SearchCard>[];
  for (final id in ordered) {
    if (cards.length >= 200) break;
    final rows = await s.q(
      'SELECT * FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
      [id],
    );
    if (rows.isEmpty) continue;
    final c = rows.single;
    cards.add((
      id: id,
      text: c['content'] as String,
      recordDate: c['record_date'] as String,
      inputUtcMs: c['input_utc_ms'] as int,
      inputOffsetMin: c['input_offset_min'] as int,
      score: cardScores[id]!,
    ));
  }
  return SearchResults(people: people, threads: threads, cards: cards);
});
