// 由用户说了算的重新整理与重试（docs/control-plan.md §4、§5）。
// 重新整理：[requestRedo] 记下哪几天的哪些部分 → [pumpRedo] 一步步推进（认人、看图 → 他 / 她 → 记账、这一天、大事 → 都完了再写自画像和画像），
// 每个部分交给它自己原来的队列去做，这里只管"内容没变也重做"和次序。[redoProgress] 给界面看，[stopRedo] 停下没做的。
// 不等了：[retryFailedNow] 把退避中、放弃了的全部马上再来一次。
import 'dart:convert';

import '../cards/src/jobs/image_caption_runner.dart' show captionImagesKind, keepOldCaptions, recaptionDay, recaptionDone;
import '../day/src/ai/day_summary_v3_assets.dart' show daySummaryV3PromptVersion;
import '../day/src/day_summary_jobs.dart' show dayPeopleWaitError, forceDaySummary;
import '../infra/src/db/settings_kv.dart';
import '../infra/src/db/store.dart';
import '../infra/src/jobs/job_queue.dart';
import '../infra/src/jobs/service_pause.dart';
import '../people/src/domain/pronouns.dart' show pronounOffsets;
import '../people/src/ai/person_network_assets.dart' show dayNotesPromptVersion, dayPeoplePromptVersion;
import '../people/src/network/ledger.dart' show heavyWeight;
import '../people/src/network/notes_check.dart' show whens;
import '../people/src/network/notes_jobs.dart' show dayNotesKind;
import '../people/src/network/pair_edit.dart' show rewriteStoriesOf;
import '../people/src/network/person_network.dart' show canonicalPeople;
import '../people/src/pipeline/day_people_jobs.dart' show activeDayPeopleJob, dayPeopleCards, dayPeopleKind, startDayPeople;
import '../people/src/pipeline/person_info_runner.dart' show enqueuePersonInfo;
import '../people/src/portrait/portrait_jobs.dart' show cancelPortraits, enqueuePortraits, enqueueSelfPortrait, isSelfPerson, personPortraitKind;
import '../people/src/projection/card_people_rebuild.dart' show rebuildCardPeople;
import '../people/src/projection/card_people_source.dart' show clearServiceFailures, keepObservedPeople, peopleGivenUpSql, peopleWantedSql, requestCardPeople;
import '../people/src/pronouns/pronoun_check.dart' show needsSecondLook;
import '../people/src/pronouns/pronoun_input.dart' show readPronounInput;
import '../people/src/pronouns/pronoun_jobs.dart' show dayPronounsKind, markPronounDayDirty;
import '../people/src/pronouns/pronoun_read.dart' show CardPronounNote, readCardPronouns;
import '../people/src/read/current_people.dart';
import '../time/src/ai/day_events_assets.dart' show dayEventsPromptVersion;
import '../time/src/jobs/day_events_jobs.dart' show dayEventsKind;
import 'assembly.dart' show modelServiceKinds;

/// 能重新整理的部分（用户选的）。认人、记账都带着"他 / 她"一起。
enum RedoPart { people, day, notes, events, images, portraits, self }

const _active = "('queued','running','retry_wait','waiting_dependency')";

/// 记着日期指纹的三个部分：部分 → （表、任务种类）。三张表的列一样，"指纹作废"和"放回去"只在这里写一份。
const _byHash = {'pronouns': ('pronoun_days', dayPronounsKind), 'notes': ('relation_days', dayNotesKind), 'events': ('event_days', dayEventsKind)};

String _marks(Iterable<Object?> xs) => List.filled(xs.length, '?').join(',');

/// 有卡片的日子（新的在前）。
Future<List<String>> redoableDays(Store s) async => [
      for (final r in await s.q('SELECT DISTINCT record_date FROM cards WHERE deleted_utc_ms IS NULL ORDER BY record_date DESC')) r['record_date'] as String,
    ];

/// 记下现在的提示词是从什么时候开始用的（启动时调）：早于它认的人、整理的日子就是旧写法。
Future<void> notePromptVersions(Store s) => s.tx(() async {
      final saved = await readSetting(s, 'prompts_since'), had = saved == null ? const {} : jsonDecode(saved) as Map;
      final now = {
        for (final (part, version) in const [('people', dayPeoplePromptVersion), ('day', daySummaryV3PromptVersion)])
          part: switch (had[part]) { [final v, final at] when v == version => [v, at], _ => [version, s.now] },
      };
      if (jsonEncode(now) != saved) await writeSetting(s, 'prompts_since', jsonEncode(now));
    });

/// 还是旧写法的日子：认人、这一天、记下、大事里有一样是用以前的提示词做的。
Future<Set<String>> outdatedDays(Store s) async {
  final saved = await readSetting(s, 'prompts_since'), since = saved == null ? const {} : jsonDecode(saved) as Map;
  int at(String part) => switch (since[part]) { [_, final int ms] => ms, _ => 0 };
  return {
    for (final r in await s.q(
        'SELECT c.record_date AS d FROM cards c JOIN card_people_state st ON st.card_id=c.id WHERE c.deleted_utc_ms IS NULL AND st.paused=0 AND st.observed_utc_ms < ?1 '
        'UNION SELECT logical_date FROM day_summaries WHERE generated_utc_ms < ?2 '
        "UNION SELECT logical_date FROM relation_days WHERE done_utc_ms IS NOT NULL AND prompt_version IS NOT NULL AND prompt_version <> '$dayNotesPromptVersion' "
        "UNION SELECT logical_date FROM event_days WHERE done_utc_ms IS NOT NULL AND prompt_version IS NOT NULL AND prompt_version <> '$dayEventsPromptVersion'",
        [at('people'), at('day')]))
      r['d'] as String,
  }.intersection((await redoableDays(s)).toSet());
}

/// 要求把 [dates] 的 [parts] 重新整理。上一批都做完了就换成这一批；还没做完就加进去。返回实际排上的天数（没有卡片的日子不算）。
Future<int> requestRedo(Store s, Iterable<String> dates, Set<RedoPart> parts, {required String tzName}) async {
  final n = await s.tx(() async {
    if ((await s.q('SELECT 1 FROM redo_days WHERE done_utc_ms IS NULL LIMIT 1')).isEmpty) await s.x('DELETE FROM redo_days');
    final days = (await redoableDays(s)).toSet().intersection(dates.toSet());
    for (final date in days) {
      for (final part in [for (final p in parts) p.name, if (parts.contains(RedoPart.people) || parts.contains(RedoPart.notes)) 'pronouns']) {
        await s.x('INSERT INTO redo_days (part, logical_date, asked_utc_ms) VALUES (?, ?, ?) ON CONFLICT(part, logical_date) DO UPDATE SET '
            'asked_utc_ms=excluded.asked_utc_ms, started_utc_ms=NULL, done_utc_ms=NULL, error=NULL', [part, date, s.now]);
      }
    }
    return days.length;
  });
  await pumpRedo(s, tzName: tzName);
  return n;
}

/// 0.12（docs/understand-once-plan.md）：所有日子重新认清"他 / 她"、记一遍账、整理一遍，再把画像和自画像都重写（只做一次；进度和停下都在"重新整理"里）。
Future<void> upgradeUnderstanding(Store s, {required String tzName}) async {
  if (await readSetting(s, 'understand_once') != null) return;
  await writeSetting(s, 'understand_once', '1');
  await writeSetting(s, 'understand_fix', '2'); // 按新的读一遍，下面那次就不用了
  final days = await redoableDays(s);
  if (days.isNotEmpty) await requestRedo(s, days, const {RedoPart.notes, RedoPart.day, RedoPart.self, RedoPart.portraits}, tzName: tzName);
}

/// 0.12.1、0.13（docs/understand-once-plan.md §9、§10）：重读写过"他 / 她"的日子（认法换了）和一条账里塞了几件不同时候的重事的，画像和自画像都重写。
/// 已经按 0.12.1 读过的，只重读按现在的规矩还要再看的那几天。各只做一次。
Future<void> fixUnderstanding(Store s, {required String tzName}) async {
  final had = await readSetting(s, 'understand_fix');
  if (had == '2') return;
  await writeSetting(s, 'understand_fix', '2');
  final days = <String>{};
  for (final date in await redoableDays(s)) {
    final input = await readPronounInput(s, date);
    if (input == null || input.spots.isEmpty) continue;
    if (had == null) {
      days.add(date);
      continue;
    }
    final marks = await readCardPronouns(s, [for (final c in input.cards) c.id]);
    final kept = {for (final c in input.cards) c.id: [for (final m in marks[c.id] ?? const <CardPronounNote>[]) (at: m.at, written: m.written, personId: m.personId, name: m.name, note: m.note)]};
    if (input.cards.any((c) => kept[c.id]!.length != pronounOffsets(c.text).length) || needsSecondLook(input, kept)) days.add(date);
  }
  if (had == null) {
    for (final r in await s.q("SELECT c.record_date, n.detail_json FROM notes n JOIN cards c ON c.id=n.card_id WHERE c.deleted_utc_ms IS NULL AND n.revoked_utc_ms IS NULL AND n.about='event' AND n.weight>=$heavyWeight")) {
      if (whens((jsonDecode(r['detail_json'] as String) as Map)['when']).length >= 3) days.add(r['record_date'] as String);
    }
  } else if (days.isEmpty) {
    return;
  }
  if (days.isNotEmpty) await requestRedo(s, days, const {RedoPart.notes, RedoPart.day}, tzName: tzName);
  if (await redoableDays(s) case final all when all.isNotEmpty) await requestRedo(s, all, const {RedoPart.self, RedoPart.portraits}, tzName: tzName);
}

/// 往前推一步：轮到的开始，做完的记上。有新开始的返回 true（各执行者该看一眼）。没有要求重新整理的日子时只有一次查询。
Future<bool> pumpRedo(Store s, {required String tzName}) async {
  final (moved, dates) = await s.tx(() async {
    final byDate = <String, Map<String, Row>>{};
    for (final r in await s.q('SELECT * FROM redo_days WHERE done_utc_ms IS NULL ORDER BY logical_date DESC')) {
      byDate.putIfAbsent(r['logical_date'] as String, () => {})[r['part'] as String] = r;
    }
    var moved = false, left = false;
    for (final MapEntry(key: date, value: rows) in byDate.entries) {
      /// 有这一项、还没做完
      Future<bool> open(String part) async {
        final row = rows[part];
        if (row == null) return false;
        if (row['started_utc_ms'] == null) {
          await _start(s, part, date);
          moved = true;
          return true;
        }
        final (done, error) = await _finished(s, part, date, row['started_utc_ms'] as int);
        if (done) await s.x('UPDATE redo_days SET done_utc_ms=?, error=? WHERE part=? AND logical_date=?', [s.now, error, part, date]);
        return !done;
      }

      final images = await open('images'), people = await open('people');
      if (images || people) {
        left = true;
        continue; // 名字改对了、图看完了再做别的
      }
      if (await open('pronouns')) {
        left = true;
        continue; // "他 / 她"认清了，记账和整理才不会安错人
      }
      for (final part in ['notes', 'day', 'events']) {
        if (await open(part)) left = true;
      }
    }
    return (moved, left ? const <String, Map<String, Row>>{} : byDate);
  });
  if (dates.isEmpty) return moved;
  // 日子都做完了：先写自画像，再写这些天写到的人
  final mine = [for (final MapEntry(:key, :value) in dates.entries) if (value.containsKey('self')) key];
  final theirs = [for (final MapEntry(:key, :value) in dates.entries) if (value.containsKey('portraits')) key];
  if (mine.isEmpty && theirs.isEmpty) return moved;
  if (mine.isNotEmpty) await enqueueSelfPortrait(s, tzName: tzName, force: true);
  if (theirs.isNotEmpty) {
    final canon = await canonicalPeople(s);
    final people = {
      for (final r in await s.q('SELECT DISTINCT m.person_id AS p FROM $currentPeopleSql WHERE m.person_id IS NOT NULL AND c.record_date IN (${_marks(theirs)})', theirs))
        canon[r['p']] ?? r['p'] as String,
    };
    await enqueuePortraits(s, tzName: tzName, force: true, people: people.toList());
  }
  await s.x("UPDATE redo_days SET started_utc_ms=?1, done_utc_ms=?1 WHERE part IN ('portraits','self') AND done_utc_ms IS NULL", [s.now]);
  return true;
}

Future<List<String>> _cards(Store s, String date, [String where = '1']) async => [
      for (final r in await s.q('SELECT c.id FROM cards c LEFT JOIN card_people_state st ON st.card_id=c.id WHERE c.record_date=? AND c.deleted_utc_ms IS NULL AND ($where)', [date]))
        r['id'] as String,
    ];

Future<void> _start(Store s, String part, String date) async {
  Object? old;
  switch (part) {
    case 'people':
      await KindJobQueue(s, kind: dayPeopleKind).forget([date], reason: 'redo');
      for (final id in await _cards(s, date, 'st.paused IS NOT 1')) {
        await requestCardPeople(s, id, urgent: true);
        await rebuildCardPeople(s, id); // 打开的待确认换到新代际，认的期间照样能确认
      }
      await startDayPeople(s, date);
    case 'images':
      await recaptionDay(s, date);
    case 'day':
      await KindJobQueue(s, kind: 'day_summary').forget([date], reason: 'redo');
      await forceDaySummary(s, date);
    default:
      final (table, kind) = _byHash[part]!;
      old = (await s.q('SELECT done_hash FROM $table WHERE logical_date=?', [date])).firstOrNull?['done_hash'];
      await KindJobQueue(s, kind: kind).forget([date], reason: 'redo');
      await s.x('INSERT INTO $table (logical_date, dirty_utc_ms) VALUES (?, 0) ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=0, '
          "done_hash=CASE WHEN done_hash IS NULL THEN NULL ELSE 'redo' END", [date]);
      if (part == 'notes') await rewriteStoriesOf(s, date);
  }
  await s.x('UPDATE redo_days SET started_utc_ms=?, old_hash=COALESCE(old_hash, ?) WHERE part=? AND logical_date=?', [s.now, old, part, date]);
}

/// 开始以后做完了没有；没做成的带上原因。
Future<(bool, String?)> _finished(Store s, String part, String date, int started) async {
  Future<Row?> last(String kind, List<String> subjects) async => subjects.isEmpty
      ? null
      : (await s.q("SELECT state, last_error_class FROM processing_jobs WHERE kind=? AND subject_id IN (${_marks(subjects)}) AND (created_utc_ms>=? OR state IN $_active) "
              "ORDER BY state IN $_active DESC, state='dead' DESC, created_utc_ms DESC, rowid DESC LIMIT 1", [kind, ...subjects, started]))
          .firstOrNull;
  bool active(Row? j) => j != null && const {'queued', 'running', 'retry_wait', 'waiting_dependency'}.contains(j['state']);
  String? failed(Row? j) => j?['state'] == 'dead' ? j!['last_error_class'] as String? ?? 'unknown' : null;
  switch (part) {
    case 'people':
      if (await activeDayPeopleJob(s, date) != null || (await dayPeopleCards(s, date)).isNotEmpty) return (false, null);
      final lost = await s.q('SELECT st.last_error FROM cards c JOIN card_people_state st ON st.card_id=c.id WHERE c.record_date=? AND $peopleWantedSql AND $peopleGivenUpSql LIMIT 1', [date]);
      return (true, lost.isEmpty ? null : lost.single['last_error'] as String? ?? 'unknown');
    case 'images':
      final job = await last(captionImagesKind, await _cards(s, date));
      if (active(job)) return (false, null);
      if (failed(job) case final e?) return (true, e);
      return (await recaptionDone(s, date), null);
    case 'day':
      final job = await last('day_summary', [date]);
      if (active(job)) return (false, null);
      final at = (await s.q('SELECT generated_utc_ms FROM day_summaries WHERE logical_date=?', [date])).firstOrNull?['generated_utc_ms'] as int?;
      if (at != null && at >= started || (await _cards(s, date)).isEmpty) return (true, null);
      if (failed(job) case final e?) return (true, e);
      await forceDaySummary(s, date); // 整理途中卡片变了（名字改对了）：按新的马上再来
      return (false, null);
    default:
      final (table, kind) = _byHash[part]!;
      final job = await last(kind, [date]);
      if (active(job)) return (false, null);
      if (failed(job) case final e?) return (true, e);
      return ((await s.q('SELECT 1 FROM $table WHERE logical_date=? AND dirty_utc_ms IS NOT NULL', [date])).isEmpty, null);
  }
}

/// 停下：没开始的不做了，排着、等着的撤掉，正在做的那一件让它做完；做好的留着。
Future<void> stopRedo(Store s) => s.tx(() async {
      for (final r in await s.q('SELECT * FROM redo_days WHERE done_utc_ms IS NULL AND started_utc_ms IS NOT NULL')) {
        final date = r['logical_date'] as String, part = r['part'] as String;
        switch (part) {
          case 'people':
            // 还没轮到的卡：不重新认了，原来认出来的照旧有效
            await KindJobQueue(s, kind: dayPeopleKind).forget([date], reason: 'stopped');
            for (final id in await keepObservedPeople(s, date)) {
              await rebuildCardPeople(s, id);
            }
          case 'images':
            await keepOldCaptions(s, date);
          case 'day':
            await KindJobQueue(s, kind: 'day_summary').forget([date], reason: 'stopped');
          default:
            final (table, kind) = _byHash[part]!;
            await KindJobQueue(s, kind: kind).forget([date], reason: 'stopped');
            if (r['old_hash'] != null) await s.x("UPDATE $table SET done_hash=?, dirty_utc_ms=NULL WHERE logical_date=? AND done_hash='redo'", [r['old_hash'], date]);
        }
      }
      final batch = (await s.q('SELECT MIN(asked_utc_ms) AS at FROM redo_days')).single['at'] as int?;
      if (batch != null) await cancelPortraits(s, sinceMs: batch);
      await s.x('DELETE FROM redo_days WHERE done_utc_ms IS NULL');
    });

/// 这一批的进度（界面看）。[days] 天里 [daysDone] 天做完；[portraitsLeft] 篇画像还没写完；[failed] 没做成的。
class RedoProgress {
  const RedoProgress({required this.days, required this.daysDone, required this.portraitsLeft, required this.failed, required this.parts, required this.active});
  final int days, daysDone, portraitsLeft;
  final List<({String date, String part, String error})> failed;
  final Map<String, ({int done, int total})> parts;
  final bool active;
}

/// 没有要求过、或者看完关掉了：null。
Future<RedoProgress?> redoProgress(Store s) async {
  final rows = await s.q('SELECT * FROM redo_days ORDER BY logical_date, part');
  if (rows.isEmpty) return null;
  final parts = <String, ({int done, int total})>{}, open = <String>{}, days = <String>{};
  for (final r in rows) {
    final part = r['part'] as String, done = r['done_utc_ms'] != null, had = parts[part] ?? (done: 0, total: 0);
    parts[part] = (done: had.done + (done ? 1 : 0), total: had.total + 1);
    days.add(r['logical_date'] as String);
    if (!done && part != 'portraits' && part != 'self') open.add(r['logical_date'] as String);
  }
  final asked = rows.map((r) => r['asked_utc_ms'] as int).reduce((a, b) => a < b ? a : b);
  final writing = parts['portraits']?.done == parts['portraits']?.total && parts['self']?.done == parts['self']?.total
      ? (await s.q("SELECT COUNT(*) AS n FROM processing_jobs WHERE kind='$personPortraitKind' AND state IN $_active AND created_utc_ms>=?", [asked])).single['n'] as int
      : 0;
  return RedoProgress(
    days: days.length,
    daysDone: days.length - open.length,
    portraitsLeft: parts.containsKey('portraits') || parts.containsKey('self') ? writing : 0,
    failed: [for (final r in rows) if (r['error'] != null) (date: r['logical_date'] as String, part: r['part'] as String, error: r['error'] as String)],
    parts: parts,
    active: rows.any((r) => r['done_utc_ms'] == null) || writing > 0,
  );
}

/// 看完了，把进度收起来。
Future<void> dismissRedo(Store s) => s.x('DELETE FROM redo_days WHERE NOT EXISTS (SELECT 1 FROM redo_days WHERE done_utc_ms IS NULL)');

/// 没做成的一件事。[kind]：任务种类，'card' = 一张卡认了几次都没认成；[subject]：日期，或人、一对人、卡片的 id；[nextUtcMs] = 自动再试的时刻，null = 已经放弃。
typedef FailedWork = ({String kind, String subject, String error, int? nextUtcMs});

/// 现在有哪些没做成（退避中的、放弃了还没补上的）。等认人、等额度、等密钥不算。
Future<List<FailedWork>> failedWork(Store s) async {
  const waits = "('$dayPeopleWaitError','quota','credentials')";
  final kinds = modelServiceKinds;
  return [
    for (final r in await s.q(
        "SELECT kind, subject_id, last_error_class, next_attempt_utc_ms, state FROM processing_jobs j WHERE kind IN (${_marks(kinds)}) AND "
        "(state='retry_wait' AND COALESCE(last_error_class,'') NOT IN $waits OR state='dead' AND finished_utc_ms>=? AND NOT EXISTS (SELECT 1 FROM processing_jobs n "
        "WHERE n.kind=j.kind AND n.subject_id=j.subject_id AND n.rowid>j.rowid AND n.state<>'cancelled')) ORDER BY j.rowid DESC",
        [...kinds, s.now - const Duration(days: 7).inMilliseconds]))
      (
        kind: r['kind'] as String,
        subject: r['subject_id'] as String,
        error: r['last_error_class'] as String? ?? 'unknown',
        nextUtcMs: r['state'] == 'dead' ? null : r['next_attempt_utc_ms'] as int?,
      ),
    for (final r in await s.q('SELECT c.id, st.last_error FROM cards c JOIN card_people_state st ON st.card_id=c.id WHERE $peopleWantedSql AND $peopleGivenUpSql ORDER BY c.input_utc_ms DESC'))
      (kind: 'card', subject: r['id'] as String, error: r['last_error'] as String? ?? 'unknown', nextUtcMs: null),
  ];
}

/// "现在全部重试"：退避中的提前到现在；放弃了的按各自的规则重新排；认了三次没认出来的卡再认；暂停的服务恢复。返回重来了几件。
Future<int> retryFailedNow(Store s, {required String tzName}) async {
  final work = await failedWork(s);
  await s.tx(() async {
    await clearServicePause(s);
    await wakeCredentialWaits(s, modelServiceKinds);
    await retryJobsNow(s, modelServiceKinds, except: const [dayPeopleWaitError, 'quota']);
    for (final w in work.where((w) => w.nextUtcMs == null)) {
      if (w.kind == dayPronounsKind) await markPronounDayDirty(s, w.subject);
      if (w.kind == 'day_summary') await forceDaySummary(s, w.subject);
    }
    await clearServiceFailures(s);
    for (final w in work.where((w) => w.kind == 'card')) {
      await requestCardPeople(s, w.subject, urgent: true);
      await rebuildCardPeople(s, w.subject);
    }
    await enqueuePersonInfo(s);
    await s.x('UPDATE redo_days SET done_utc_ms=NULL, error=NULL WHERE error IS NOT NULL');
  });
  for (final w in work.where((w) => w.nextUtcMs == null && w.kind == personPortraitKind)) {
    if (await isSelfPerson(s, w.subject)) {
      await enqueueSelfPortrait(s, tzName: tzName, force: true);
    } else {
      await enqueuePortraits(s, tzName: tzName, force: true, people: [w.subject]);
    }
  }
  await pumpRedo(s, tzName: tzName);
  return work.length;
}
