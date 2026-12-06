// 想法任务的执行者（docs/thoughts-plan.md §4 发布、§5 T4c）：领取 → 读快照 → 请求（每次实际请求前核对租约、预占额度）→ 校验 →
// 结构不对时返修一次（预算持久化）→ 发布事务：重核租约与当天指纹，读最新的拒绝与已收来源后归并，写候选、成功指纹、清标记、任务完成。
// 照全天整理的执行者（day/src/day_summary_runner.dart）；不同处：等额度不算失败、次日继续；返修只有一次且跨重试不重置。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/request_quota.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/day_thoughts_model.dart';
import '../ai/day_thoughts_assets.dart';
import '../commands/thoughts.dart' show thoughtTextHash;
import 'day_thoughts_check.dart';
import 'day_thoughts_input.dart';
import 'day_thoughts_jobs.dart';

/// 把 AI 挂的卡写进大事（时间模块的规则，装配层注入），在发布事务里调用。
typedef ApplyThoughtLinks = Future<void> Function(Store s, Map<String, int> cards, Set<(String, String)> links);

class _Lost implements Exception {}

class _Quota implements Exception {}

class DayThoughtsRunner {
  DayThoughtsRunner(this.s, this.model, {this.renewEvery = const Duration(seconds: 20), this.events, this.applyLinks}) : queue = dayThoughtsQueue(s);
  final Store s;
  final DayThoughtsModel? model;
  final BigEventsForThoughts? events; // 没给 = 不挂大事
  final ApplyThoughtLinks? applyLinks;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueDayThoughts(s);
    if (await servicePaused(s)) return null; // 识别服务因密钥 / 余额暂停时也停（同一个服务）
    final job = await queue.claim();
    if (job == null) return null;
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
    Future<JobRunResult> settle(String state, JobRunResult result, {String? error, int? next}) => s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await queue.settle(job, state, error: error, next: next);
          return result;
        });
    try {
      final date = job['subject_id'] as String, input = await readThoughtDayInput(s, date, events: events);
      if (input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          // 读到"没有卡片"之后、进这个事务之前又写了 / 恢复了卡片：不清它留下的改动标记，这个任务作废，按新内容重排
          if (await readThoughtDayInput(s, date) != null) {
            await queue.settle(job, 'cancelled', error: 'content_changed');
            return JobRunResult.superseded;
          }
          await s.x('UPDATE thought_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          await queue.settle(job, 'done');
          return JobRunResult.done;
        });
      }
      // 排队之后又改了：这个任务作废，改动标记还在，到期后按新内容重排
      if (input.hash != job['stage']) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      final m = model;
      if (m == null || !m.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');
      Future<void> before() async {
        if (!await valid()) throw _Lost();
        if (!await s.tx(() async => await valid() && await reserveRequest(s, dayThoughtsKind, limit: dayThoughtsDailyRequests))) {
          if (!await valid()) throw _Lost();
          throw _Quota();
        }
      }

      Future<JobRunResult?> failed(ProviderErrorKind? error) async {
        if (error == null) return null;
        if (const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(error)) {
          // 服务本身不可用：写共享暂停标记（逐卡识别、全天整理同一个服务），别的日期不再领取、不再耗额度；恢复识别服务时一起唤醒
          return s.tx(() async {
            if (!await valid()) return JobRunResult.lost;
            await markServicePaused(s, error.name);
            await queue.settle(job, 'waiting_dependency', error: error.name);
            return JobRunResult.waiting;
          });
        }
        return JobRunResult.values.byName(await queue.fail(job, error.name, permanent: error == ProviderErrorKind.badRequest));
      }

      final user = {'role': 'user', 'content': input.userMessage()};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var check = checkDayThoughts(reply.raw, input);
      if (check.structural.isNotEmpty) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        // 返修预算与这次请求的额度在同一个请求前事务里消费：额度不够时两样都不动，次日还能返修
        Future<void> beforeRepair() async {
          if (!await valid()) throw _Lost();
          final ok = await s.tx(() async {
            if (!await valid()) throw _Lost();
            if (!await reserveRequest(s, dayThoughtsKind, limit: dayThoughtsDailyRequests)) return false;
            if (!await queue.markRepairUsed(job)) throw _Lost();
            return true;
          });
          if (!ok) throw _Quota();
        }

        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(reply.raw)},
          {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${check.structural.map((e) => '- $e').join('\n')}'},
        ], beforeRequest: beforeRepair);
        if (await failed(reply.error) case final r?) return r;
        check = checkDayThoughts(reply.raw, input);
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      return await _publish(job, input, check, m.model, valid);
    } on _Lost {
      return JobRunResult.lost;
    } on _Quota {
      return await settle('retry_wait', JobRunResult.waiting, error: 'quota', next: nextClefDay(s)); // 不计失败次数，次日继续
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }

  /// 发布：快照仍是当天的当前内容才写（任何来源卡的 revision 或归日变了，指纹就变）；读最新的拒绝与已收来源后归并，
  /// 只新建或失效仍 open 的候选；候选、挂大事、成功指纹、清标记、任务完成在同一事务里。零候选也记成功。
  Future<JobRunResult> _publish(Row job, ThoughtDayInput input, DayThoughtsCheck check, String modelName, Future<bool> Function() valid) =>
      s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readThoughtDayInput(s, input.date);
        if (current == null || current.hash != input.hash) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        final ids = [for (final c in input.cards) c.id], marks = List.filled(ids.length, '?').join(',');
        final existing = await s.q('SELECT * FROM thought_candidates WHERE card_id IN ($marks)', ids);
        final rejected = {
          for (final r in await s.q('SELECT card_id, text_hash FROM thought_rejections WHERE revoked_utc_ms IS NULL AND card_id IN ($marks)', ids))
            (r['card_id'] as String, r['text_hash'] as String),
        };
        final saved = [
          for (final r in await s.q(
              'SELECT card_id, card_revision, span_start, span_end, origin_text FROM thoughts WHERE deleted_utc_ms IS NULL AND card_id IN ($marks)', ids))
            (r['card_id'] as String, r['card_revision'] as int, r['span_start'] as int, r['span_end'] as int, r['origin_text'] as String),
        ];
        final merge = mergeDayThoughts(check.kept, input, existing: existing, rejected: rejected, saved: saved);
        final now = s.now;
        for (final k in merge.create) {
          await s.x(
            'INSERT INTO thought_candidates (id,logical_date,card_id,card_revision,span_start,span_end,text_hash,whole_card,state,first_seen_utc_ms,job_hash) '
            "VALUES (?,?,?,?,?,?,?,?,'open',?,?)",
            [s.newId(), input.date, k.cardId, k.cardRevision, k.start, k.end, thoughtTextHash(k.text), k.whole ? 1 : 0, now, input.hash],
          );
        }
        for (final id in merge.invalidate) {
          await s.x(
            "UPDATE thought_candidates SET state='invalidated', invalid_reason='edited', resolved_utc_ms=?, revision=revision+1 WHERE id=? AND state='open'",
            [now, id],
          );
        }
        await s.x(
          'INSERT INTO thought_days (logical_date,dirty_utc_ms,done_hash,done_utc_ms,candidates,prompt_version,model) VALUES (?,NULL,?,?,?,?,?) '
          'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms, '
          'candidates=excluded.candidates, prompt_version=excluded.prompt_version, model=excluded.model',
          [input.date, input.hash, now, merge.create.length + merge.keep.length, dayThoughtsPromptVersion, modelName],
        );
        // 挂大事（ai-roles §6.3）：快照仍是当前内容，卡片版本就是当前版本
        await applyLinks?.call(s, {for (final c in input.cards) c.id: c.revision}, {for (final l in check.links) (l.cardId, l.eventId)});
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
}
