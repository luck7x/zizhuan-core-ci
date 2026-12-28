// 按天认人的执行者（docs/extraction-retire-plan.md §3.2、§3.3）：领取 → 读固定批次里仍有效的卡 → 请求（每次请求前核对租约、预占额度）→
// 校验，不合格或缺卡时返修一次 → 发布事务：逐卡核对版本、代际、归日与暂停，听错的名字改进正文（proof/respell.dart），写来源与标识、重建人物结果、
// 记失败、结算任务。
// 照挂大事任务的执行者（time/src/jobs/day_events_runner.dart，原想法任务的执行者）；不同处：逐卡发布、逐卡计失败。
import 'dart:async';
import 'dart:convert';

import '../../../base/src/logical_day.dart' show utcMsToWall;
import '../../../cards/src/day_cards.dart' show dayCards;
import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/redo.dart';
import '../../../infra/src/jobs/request_quota.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/day_people_model.dart';
import '../domain/day_people_check.dart';
import '../knowledge/archive.dart';
import '../projection/card_people_rebuild.dart';
import '../projection/card_people_source.dart';
import '../proof/respell.dart';
import 'day_people_jobs.dart';
import 'person_info_runner.dart' show carryPersonInfoSeen;
import 'person_resolver.dart' show enqueuePeopleResolutions;

Future<void> _rebuild(Store s, String cardId) async {
  await rebuildCardPeople(s, cardId);
  await enqueuePeopleResolutions(s, cardId: cardId);
}

class _Lost implements Exception {}

class _Quota implements Exception {}

const _nearChars = 3000;

typedef _Item = ({String card, int revision, int generation, String text, String time});

class DayPeopleRunner {
  DayPeopleRunner(this.s, this.model, {required this.proofText, this.rebuild = _rebuild, this.onSettled, this.renewEvery = const Duration(seconds: 20)})
      : queue = dayPeopleQueue(s);
  final Store s;
  final DayPeopleModel? model;
  final KindJobQueue queue;
  final Duration renewEvery;

  /// 听错的名字怎么改进正文（装配注入卡片命令）。
  final ProofText proofText;

  /// 发布后在同一事务里重建这张卡的人物结果与待确认，并补排认人把关（测试可替换）。人物资料由它自己的执行者检查要不要更新。
  final Future<void> Function(Store s, String cardId) rebuild;

  /// 一个任务结束后（成功、放弃或作废），在结算的同一事务里调用：全天整理据此接着等或被唤醒（装配注入）。
  final Future<void> Function(Store s, String date)? onSettled;

  Future<JobRunResult?> runNext() async {
    await enqueueDayPeople(s);
    if (await servicePaused(s)) return null; // 识别服务因密钥 / 余额暂停时也停（同一个服务）
    final job = await queue.claim();
    if (job == null) return null;
    final date = job['subject_id'] as String;
    var lost = false, renewing = false;
    final timer = Timer.periodic(renewEvery, (_) async {
      if (lost || renewing) return;
      renewing = true;
      try {
        if (!await queue.renew(job)) lost = true;
      } catch (_) {
        lost = true;
      } finally {
        renewing = false;
      }
    });
    Future<bool> valid() async => !lost && await queue.holds(job);

    // 结算成终态时同一事务里通知；等待（凭据、额度）不算结束
    Future<JobRunResult> settle(String state, JobRunResult result, {String? error, int? next}) => s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await queue.settle(job, state, error: error, next: next);
          if (const {'done', 'dead', 'cancelled'}.contains(state)) await onSettled?.call(s, date);
          return result;
        });

    // 服务错误按队列退避；退避用完（或请求本身被拒）时，这批卡在各自的代际标记服务失败，不再自动排
    Future<JobRunResult> retry(String error, {bool permanent = false}) => s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          final outcome = JobRunResult.values.byName(await queue.fail(job, error, permanent: permanent));
          if (outcome == JobRunResult.dead) {
            for (final b in await _batch(job)) {
              await failCardPeopleService(s, b['card_id'] as String, generation: b['generation'] as int, error: error);
            }
            await onSettled?.call(s, date);
          }
          return outcome;
        });

    try {
      final items = [for (final b in await _batch(job)) ?await _current(b, date)];
      if (items.isEmpty) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      // 只有图片、没有文字的卡（card-images-plan §1：认人这一版不读图片说明）：不发给模型，直接记"没有人"
      final blank = [for (final x in items) if (x.text.trim().isEmpty) x];
      items.removeWhere((x) => x.text.trim().isEmpty);
      Future<void> publish(_Item x, List<Map> raw, PersonArchive archive) async {
        final old = {for (final r in await s.q('SELECT evidence_key FROM card_person_segments WHERE card_id=?', [x.card])) r['evidence_key'] as String};
        final r = await proofNames(s, proofText, archive, cardId: x.card, revision: x.revision, text: x.text, raw: raw);
        await publishCardPeople(s, x.card, revision: r.revision, generation: x.generation, from: 'day_people', source: dayPeopleContent(x.card, r.text, r.raw));
        await carryPersonInfoSeen(s, old, 'card:${x.card}');
        await rebuild(s, x.card);
      }

      Future<void> publishBlank(PersonArchive archive) async {
        for (final x in blank) {
          if (await _current({'card_id': x.card, 'card_revision': x.revision, 'generation': x.generation}, date) != null) await publish(x, const [], archive);
        }
      }

      if (items.isEmpty) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await publishBlank(await readHearingArchive(s));
          await queue.settle(job, 'done');
          await onSettled?.call(s, date);
          return JobRunResult.done;
        });
      }
      final m = model;
      if (m == null || !m.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');

      Future<void> reserve({bool repair = false}) async {
        if (!await valid()) throw _Lost();
        final ok = await s.tx(() async {
          if (!await valid()) throw _Lost();
          if (!await redoing(s, 'people', date) && !await reserveRequest(s, dayPeopleKind, limit: dayPeopleDailyRequests)) return false;
          if (repair && !await queue.markRepairUsed(job)) throw _Lost(); // 额度不够时两样都不动
          return true;
        });
        if (!ok) throw _Quota();
      }

      Future<JobRunResult?> failed(ProviderErrorKind? error) async {
        if (error == null) return null;
        if (const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(error)) {
          return s.tx(() async {
            if (!await valid()) return JobRunResult.lost;
            await markServicePaused(s, error.name);
            await queue.settle(job, 'waiting_dependency', error: error.name);
            return JobRunResult.waiting;
          });
        }
        return retry(error.name, permanent: error == ProviderErrorKind.badRequest);
      }

      // 输入：人物档案（docs/person-knowledge-plan.md §1，加了圈子和听错过的写法）+ 日期 + 当天别的卡 + 每张卡的时间和原文；
      // 档案编号 → 人物 id 用来把 known 记成提示
      final archive = await readHearingArchive(s), near = await _near(date, {for (final x in items) x.card});
      final persons = {for (final p in archive.people) p.key: p.id};
      final ids = [for (var i = 1; i <= items.length; i++) 'c$i'];
      String messageOf(List<_Item> xs) =>
          '${archive.fullText}\n\n日期：$date\n${near.isEmpty ? '' : '当天别的卡片（只供参考，不要输出）：\n$near\n\n'}卡片：\n${[for (final (i, x) in xs.indexed) '[c${i + 1}] ${x.time}\n${x.text}'].join('\n\n')}';
      final user = {'role': 'user', 'content': messageOf(items)};
      final reply = await m.request([user], beforeRequest: reserve);
      // 好几张卡一起时整批拿不到能用的结果（空回复、解析不了，或返修后仍整份不合格）：下面拆成一张一张重发
      final splittable = items.length > 1;
      DayPeopleReply? first;
      if (!splittable || reply.error != ProviderErrorKind.badResponse) {
        if (await failed(reply.error) case final r?) return r;
        var check = checkDayPeople(reply.raw, ids, persons: persons);
        if ((check.fatal.isNotEmpty || check.missing.isNotEmpty) && job['repair_used'] != 1) {
          final errors = [...check.fatal, for (final id in check.missing) '缺少 $id'];
          try {
            final again = await m.request([
              user,
              {'role': 'assistant', 'content': jsonEncode(reply.raw)},
              {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${errors.map((e) => '- $e').join('\n')}'},
            ], beforeRequest: () => reserve(repair: true));
            if (again.error != null && check.fatal.isNotEmpty && !(splittable && again.error == ProviderErrorKind.badResponse)) {
              return (await failed(again.error))!;
            }
            if (again.error == null) {
              final second = checkDayPeople(again.raw, ids, persons: persons);
              // 两次里取能用、缺得少的；返修后反而整份不合格时，用第一次只是缺卡的结果
              if (second.fatal.isEmpty ? check.fatal.isNotEmpty || second.missing.length <= check.missing.length : check.fatal.isNotEmpty) check = second;
            }
          } on _Quota {
            if (check.fatal.isNotEmpty) rethrow; // 第一次只是缺卡：额度不够返修，先发布已有的
          }
        }
        first = check;
      }
      // 一张一张重发（2026-12-15 实测：一天里一张卡被服务静默拦掉时，整批回空，同一天别的卡也认不出）；拿到的照常发布，其余按单卡失败记
      if (splittable && (first == null || first.fatal.isNotEmpty)) {
        final got = <String, List<Map>>{};
        for (final (i, x) in items.indexed) {
          final r = await m.request([{'role': 'user', 'content': messageOf([x])}], beforeRequest: reserve);
          if (r.error == ProviderErrorKind.badResponse) continue;
          if (await failed(r.error) case final f?) return f;
          final one = checkDayPeople(r.raw, const ['c1'], persons: persons);
          if (one.fatal.isEmpty && one.cards['c1'] != null) got[ids[i]] = one.cards['c1']!;
        }
        // 一张都没拿到：和原来一样——整批是空回复按服务出错退避，整批不合格按每张卡各失败一次
        if (got.isNotEmpty) {
          first = (fatal: const <String>[], missing: [for (final id in ids) if (!got.containsKey(id)) id], cards: got);
        } else if (first == null) {
          return await retry(ProviderErrorKind.badResponse.name);
        }
      }
      final check = first!;
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final usable = check.fatal.isEmpty, now = await readHearingArchive(s); // 请求途中人物可能改了名、合并了：按现在的档案决定改不改
        for (final (i, x) in items.indexed) {
          // 这期间改过、删除、换了日子、重新认人或暂停的：跳过，不算失败
          if (await _current({'card_id': x.card, 'card_revision': x.revision, 'generation': x.generation}, date) == null) continue;
          final raw = check.cards[ids[i]];
          if (!usable || raw == null) {
            await failCardPeople(s, x.card, generation: x.generation, error: usable ? 'missing' : ProviderErrorKind.schemaViolation.name);
            continue;
          }
          await publish(x, raw, now);
        }
        await publishBlank(now);
        await queue.settle(job, usable ? 'done' : 'dead', error: usable ? null : ProviderErrorKind.schemaViolation.name);
        await onSettled?.call(s, date);
        return usable ? JobRunResult.done : JobRunResult.dead;
      });
    } on _Lost {
      return JobRunResult.lost;
    } on _Quota {
      return await settle('retry_wait', JobRunResult.waiting, error: 'quota', next: nextClefDay(s)); // 不计失败次数，次日自动领取
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return await retry('internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}');
    } finally {
      timer.cancel();
    }
  }

  Future<List<Row>> _batch(Row job) =>
      s.q('SELECT card_id, card_revision, generation FROM day_people_batch WHERE job_id=? ORDER BY ordinal', [job['id']]);

  /// 这一天别的卡（批次外、没删的）：写完一张认一张时，前面说过的人和事帮着判断。太长只留最近的 [_nearChars] 字。
  Future<String> _near(String date, Set<String> batch) async {
    final out = <String>[];
    var chars = 0;
    for (final c in (await dayCards(s, date)).reversed) {
      final text = (c['content'] as String).trim();
      if (batch.contains(c['id']) || text.isEmpty) continue;
      if ((chars += text.length) > _nearChars) break;
      out.add('[${_time(c)}] $text');
    }
    return out.reversed.join('\n');
  }

  /// 批次里的这张卡现在还有效（没删、没换日子、版本与代际没变、没暂停、还没满足）就返回它，否则返回 null。
  Future<_Item?> _current(Row b, String date) async {
    final rows = await s.q(
      'SELECT c.content, c.input_tz, c.input_utc_ms FROM cards c JOIN card_people_state st ON st.card_id = c.id '
      'WHERE c.id=? AND c.record_date=? AND c.revision=? AND st.generation=? AND $peopleWantedSql',
      [b['card_id'], date, b['card_revision'], b['generation']],
    );
    if (rows.isEmpty) return null;
    final r = rows.single;
    return (
      card: b['card_id'] as String,
      revision: b['card_revision'] as int,
      generation: b['generation'] as int,
      text: r['content'] as String,
      time: _time(r),
    );
  }

  String _time(Row card) {
    final w = utcMsToWall(card['input_tz'] as String, card['input_utc_ms'] as int);
    return '${w.hour.toString().padLeft(2, '0')}:${w.minute.toString().padLeft(2, '0')}';
  }
}
