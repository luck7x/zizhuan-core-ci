// 挂大事任务的执行者（2026-12-11 从想法任务拆出，流程照旧）：领取 → 读快照 → 请求（每次实际请求前核对租约、预占额度）→ 校验 →
// 结构不对时返修一次（预算持久化）→ 发布事务：重核租约与当天指纹，写挂卡（commands/big_events.dart 的 applyAiCardLinks）、成功指纹、清标记、任务完成。
// 没有进行中的大事时不调用模型，直接记成功。等额度不算失败、次日继续；返修只有一次且跨重试不重置。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/redo.dart';
import '../../../infra/src/jobs/request_quota.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/day_events_assets.dart';
import '../ai/day_events_model.dart';
import '../commands/big_events.dart' show applyAiCardLinks;
import 'day_events_check.dart';
import 'day_events_input.dart';
import 'day_events_jobs.dart';

class _Lost implements Exception {}

class _Quota implements Exception {}

class DayEventsRunner {
  DayEventsRunner(this.s, this.model, {this.renewEvery = const Duration(seconds: 20)}) : queue = dayEventsQueue(s);
  final Store s;
  final DayEventsModel? model;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueDayEvents(s);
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
      final date = job['subject_id'] as String, input = await readEventDayInput(s, date);
      if (input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          // 读到"没有卡片"之后、进这个事务之前又写了 / 恢复了卡片：不清它留下的改动标记，这个任务作废，按新内容重排
          if (await readEventDayInput(s, date) != null) {
            await queue.settle(job, 'cancelled', error: 'content_changed');
            return JobRunResult.superseded;
          }
          await s.x('UPDATE event_days SET dirty_utc_ms=NULL WHERE logical_date=?', [date]);
          await queue.settle(job, 'done');
          return JobRunResult.done;
        });
      }
      // 排队之后又改了：这个任务作废，改动标记还在，到期后按新内容重排
      if (input.hash != job['stage']) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      if (input.events.isEmpty) return await _publish(job, input, const [], '', valid); // 没有进行中的大事：不调用模型
      final m = model;
      if (m == null || !m.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');
      // 用户要求重新整理的日子不受每天的额度限制
      Future<bool> quota() async => await redoing(s, 'events', date) || await reserveRequest(s, dayEventsKind, limit: dayEventsDailyRequests);
      Future<void> before() async {
        if (!await valid()) throw _Lost();
        if (!await s.tx(() async => await valid() && await quota())) {
          if (!await valid()) throw _Lost();
          throw _Quota();
        }
      }

      Future<JobRunResult?> failed(ProviderErrorKind? error) async {
        if (error == null) return null;
        if (const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(error)) {
          // 服务本身不可用：写共享暂停标记（认人、全天整理同一个服务），别的日期不再领取、不再耗额度；恢复识别服务时一起唤醒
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
      var check = checkDayEvents(reply.raw, input);
      if (check.structural.isNotEmpty) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        // 返修预算与这次请求的额度在同一个请求前事务里消费：额度不够时两样都不动，次日还能返修
        Future<void> beforeRepair() async {
          if (!await valid()) throw _Lost();
          final ok = await s.tx(() async {
            if (!await valid()) throw _Lost();
            if (!await quota()) return false;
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
        check = checkDayEvents(reply.raw, input);
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      return await _publish(job, input, check.links, m.model, valid);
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

  /// 发布：快照仍是当天的当前内容才写（任何来源卡的 revision 或归日变了，指纹就变）；挂卡、成功指纹、清标记、任务完成在同一事务里。
  Future<JobRunResult> _publish(Row job, EventDayInput input, List<EventLink> links, String modelName, Future<bool> Function() valid) =>
      s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readEventDayInput(s, input.date);
        if (current == null || current.hash != input.hash) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        await s.x(
          'INSERT INTO event_days (logical_date,dirty_utc_ms,done_hash,done_utc_ms,prompt_version,model) VALUES (?,NULL,?,?,?,?) '
          'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms, '
          'prompt_version=excluded.prompt_version, model=excluded.model',
          [input.date, input.hash, s.now, dayEventsPromptVersion, modelName],
        );
        // 快照仍是当前内容，卡片版本就是当前版本：新挂的写 ai；AI 以前挂的、卡片改过后这次没再挂的删掉；用户挂的、移出的不动
        await applyAiCardLinks(s, {for (final c in input.cards) c.id: c.revision}, {for (final l in links) (l.cardId, l.eventId)});
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
}
