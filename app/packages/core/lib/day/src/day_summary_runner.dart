// 全天整理的执行者（docs/m3-day-summary-plan §5.5）：领取 → 指纹核对 → 快照 → 调整理器 → 发布守卫。照 PersonInfoRunner。
import 'dart:async';

import '../../infra/src/ai/envelope.dart';
import 'day_summary_context.dart';
import 'scenes/scene_publish.dart';
import '../../cards/src/day_cards.dart';
import 'day_summary_jobs.dart';
import '../../infra/src/db/store.dart';
import '../../infra/src/jobs/job_queue.dart';
import '../../infra/src/jobs/service_pause.dart';

/// 整理结果：[items] 是写进 day_summaries.items_json 的内容（已校验、已换算钟点）；失败时 [error]。
class DaySummaryOutcome {
  const DaySummaryOutcome({this.items, this.error, this.model});
  final Map<String, Object?>? items;
  final ProviderErrorKind? error;
  final String? model;
}

abstract interface class DaySummarizer {
  bool get hasCredentials;

  /// [beforeRequest] 在每次真正发请求前调用（核对租约）；它抛异常时整理器原样抛出。
  Future<DaySummaryOutcome> summarize(DayInput input, {required Future<void> Function() beforeRequest});
}

class _Lost implements Exception {}

class DaySummaryRunner {
  DaySummaryRunner(this.s, this.summarizer, {this.renewEvery = const Duration(seconds: 20)})
      : queue = KindJobQueue(s, kind: 'day_summary');
  final Store s;
  final DaySummarizer? summarizer;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueDaySummaries(s);
    if (await servicePaused(s)) return null; // 识别服务因密钥/余额暂停时整理也停（同一个服务）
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
    Future<JobRunResult> settle(String state, JobRunResult result, {String? error}) => s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          await queue.settle(job, state, error: error);
          return result;
        });
    try {
      final date = job['subject_id'] as String, input = await readDayInput(s, date);
      // 排队之后又改了（或卡片全删了）：这个任务作废，新改动回到 §5.2 重新等
      if (input == null || input.hash != job['stage']) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      final service = summarizer;
      if (service == null || !service.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');
      // 先认人再整理：判断和进入等待在同一个事务里，不会错过认人结束的通知；就算错过，到截止时间也会被领取
      final waiting = await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final until = await waitForDayPeople(s, date, input.hash);
        if (until == null) return null;
        await queue.settle(job, 'retry_wait', error: dayPeopleWaitError, next: until); // 不算失败次数
        return JobRunResult.waiting;
      });
      if (waiting != null) return waiting;
      final snapshot = await readDayInput(s, date); // 等过之后人物可能变了，重新读；内容变了就作废
      if (snapshot == null || snapshot.hash != input.hash) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
      Future<void> before() async {
        if (!await valid()) throw _Lost();
      }

      final out = await service.summarize(snapshot, beforeRequest: before);
      if (!await valid()) return JobRunResult.lost;
      final error = out.error ?? (out.items == null ? ProviderErrorKind.badResponse : null);
      if (error != null) {
        if (const {ProviderErrorKind.auth, ProviderErrorKind.paymentRequired, ProviderErrorKind.blockedUserAgent}.contains(error)) {
          return await settle('waiting_dependency', JobRunResult.waiting, error: error.name);
        }
        return JobRunResult.values.byName(await queue.fail(job, error.name, permanent: error == ProviderErrorKind.badRequest));
      }
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        // 发布重核（docs/day-layer-plan.md §4.6）：快照指纹与出处版本都还是当前的才发布 v2；
        // 请求途中又改了 → 不写，任务按"内容已变"结束（不算失败、不退避），这一天仍待整理，只留最新一次需求
        if (dayHashOf(await dayCards(s, date)) != input.hash || !await daySnapshotCurrent(s, out.items!)) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        await publishDayScenes(s, date, out.items!, sourceHash: input.hash, model: out.model, jobId: job['id'] as String,
            refreshOthers: out.items!['others'] is List);
        await s.x('DELETE FROM settings WHERE name=?', ['$dayDirtyPrefix$date']);
        await s.x('DELETE FROM day_summary_waits WHERE logical_date=?', [date]);
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
    } on _Lost {
      return JobRunResult.lost;
    } catch (e) {
      // 网络错误在 ModelHttp 里已经变成 ProviderErrorKind；走到这里的是程序本身出错，带上原因好排查（只存在本机库里，当天页显示）
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }
}
