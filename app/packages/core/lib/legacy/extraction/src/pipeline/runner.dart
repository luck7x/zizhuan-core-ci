// 识别任务的执行（06 §8）：S1 抽取 → S2 校验与定位 → 检查点 → S3 时间 → 检查点 → S9 发布。等模型返回时不持有事务。
import 'dart:async';
import 'dart:convert';

import '../../../../infra/src/ai/envelope.dart';
import '../../../threads/src/ai/thread_decider.dart';
import '../../../threads/src/ai/suggestion_decider.dart';
import '../../../../people/src/ai/person_info_planner.dart';
import '../../../../people/src/ai/person_decider.dart';
import '../../../../people/src/pipeline/person_resolver.dart';
import '../../../threads/src/commands/thread_prelinks.dart';
import '../projection/rebuild.dart';
import '../ai/extractor.dart';
import 'queue.dart';
import '../../../../infra/src/db/store.dart';
import 'time_stage.dart';
import '../../../threads/src/pipeline/thread_jobs.dart';
import '../../../threads/src/pipeline/thread_resolver.dart';
import '../../../threads/src/pipeline/suggestion_runner.dart';
import 'validate.dart';
import '../../../../people/src/pipeline/person_info_runner.dart';
import '../../../../infra/src/jobs/job_queue.dart';

/// 一次执行的结局。
/// done / partial / fallback = 已发布；superseded = 卡片已变，结果作废；retry = 稍后重试；dead = 放弃（卡片标为失败）；
/// paused = 服务被暂停；lost = 中途失去令牌（被取消、被接管或租约过期），本执行者什么都没再写。
enum RunResult {
  done,
  partial,
  fallback,
  superseded,
  retry,
  dead,
  paused,
  lost,
}

class Runner {
  Runner(
    this.s,
    this.extractor,
    this.schema, {
    this.renewEvery = const Duration(seconds: 20),
    this.threadDecider,
    this.suggestionDecider,
    this.personInfoPlanner,
    this.personDecider,
  }) : queue = JobQueue(s);
  final Store s;
  final ChatExtractor extractor;
  final Map schema;
  final JobQueue queue;
  final Duration renewEvery;
  final ThreadDecider? threadDecider;
  final SuggestionDecider? suggestionDecider;
  final PersonInfoPlanner? personInfoPlanner;
  final PersonDecider? personDecider;
  Future<JobRunResult?> runPeopleNext() =>
      PersonResolver(s, personDecider, renewEvery: renewEvery).runNext();
  Future<JobRunResult?> runPersonInfoNext() =>
      PersonInfoRunner(s, personInfoPlanner, renewEvery: renewEvery).runNext();

  /// 独立 S8 队列入口；App 在抽取与归属两个队列均空/等待时停止调度。
  Future<JobRunResult?> runThreadsNext() =>
      ThreadResolver(s, threadDecider, renewEvery: renewEvery).runNext();
  Future<int> wakeThreads() => wakeThreadResolutions(s);
  Future<JobRunResult?> runSuggestionsNext() =>
      SuggestionRunner(s, suggestionDecider, renewEvery: renewEvery).runNext();

  /// 领取并执行一个任务；队列空（或服务暂停）时返回 null。
  Future<RunResult?> runNext() async {
    final j = await queue.claim();
    return j == null ? null : run(j);
  }

  /// 执行期间周期性续租；续租失败（影响 0 行）即视为失去令牌，之后不再发请求、不再写入。
  Future<RunResult> run(Job j) async {
    var lost = false, renewing = false;
    final timer = Timer.periodic(renewEvery, (_) async {
      if (lost || renewing) return; // 上一次续租还没回来就不叠加
      renewing = true;
      try {
        if (!await queue.renew(j)) lost = true;
      } catch (_) {
        lost = true; // 续租本身出错（库不可用等）：按失去令牌处理，停止后续请求；任务留给租约过期后的重新领取
      } finally {
        renewing = false;
      }
    });
    try {
      return await _run(j, () => lost);
    } finally {
      timer.cancel();
    }
  }

  /// 调用抽取服务；服务实现抛出的任何异常都按网络错误处理（进入重试），不让执行循环退出。
  Future<ExtractReply> _call(
    String text,
    String iso, [
    List<String> repairErrors = const [],
  ]) async {
    try {
      return await extractor.extract(text, iso, repairErrors: repairErrors);
    } catch (_) {
      return (error: ProviderErrorKind.network, raw: null);
    }
  }

  Future<Map?> _stage(Job j, String stage) async {
    final r = await s.q(
      'SELECT payload_json FROM run_outputs WHERE run_id=? AND stage=?',
      [j.runId, stage],
    );
    return r.isEmpty
        ? null
        : jsonDecode(r.single['payload_json'] as String) as Map;
  }

  Future<RunResult> _run(Job j, bool Function() timerLost) async {
    // 每次发模型请求之前都即时确认令牌还在：任务被取消（编辑、删除、重新识别）或被接管后，不再发任何请求（请求是要花钱的）。
    // 不能只靠续租定时器——它 20 秒才看一次。
    Future<bool> gone() async => timerLost() || !await queue.holds(j);
    bool lost() => timerLost();
    final src = await s.q(
      'SELECT r.content, r.input_utc_ms, r.input_tz, r.input_offset_min, c.day_boundary_min FROM card_revisions r JOIN cards c ON c.id=r.card_id WHERE r.card_id=?1 AND r.revision=?2 '
      'UNION ALL SELECT content, input_utc_ms, input_tz, input_offset_min, day_boundary_min FROM cards WHERE id=?1 AND revision=?2',
      [j.cardId, j.revision],
    );
    if (src.isEmpty) return _superseded(j); // 卡片已被彻底删除
    final card = src.first,
        text = card['content'] as String,
        iso = _iso(
          card['input_utc_ms'] as int,
          card['input_offset_min'] as int,
        );

    // ---- S1 + S2（检查点 extract：清理后的结果）----
    var payload = await _stage(j, 'extract'); // 续跑：已经付费的抽取不重做
    if (payload == null) {
      if (await gone()) return RunResult.lost;
      var reply = await _call(text, iso), failures = 1;
      if (lost()) return RunResult.lost;
      if (reply.error == ProviderErrorKind.badResponse) {
        if (await gone()) return RunResult.lost;
        reply = await _call(text, iso); // 立即重试 1 次（06 §8.3）；这次再失败，两次都计入失败次数
        failures = 2;
        if (lost()) return RunResult.lost;
      }
      if (await _serviceFailure(j, reply.error, failures: failures)
          case final r?) {
        return r;
      }
      var p = reply.error == null
          ? prepareExtraction(text, reply.raw, schema)
          : Prepared(const {}, ['bad_response'], const []);
      if (p.fatal.isNotEmpty && !j.repairUsed) {
        // 结构修复只有一次：发请求之前先落库，这样修复请求超时、任务重试后不会再修一次
        if (!await queue.markRepairUsed(j)) return RunResult.lost;
        if (await gone()) return RunResult.lost;
        final again = await _call(text, iso, p.fatal);
        if (lost()) return RunResult.lost;
        if (await _serviceFailure(j, again.error) case final r?) return r;
        if (again.error == null) p = prepareExtraction(text, again.raw, schema);
      }
      final fallback = p.fatal.isNotEmpty;
      payload = {
        ...(fallback ? fallbackExtraction(text) : p.payload),
        '_fallback': fallback,
      }; // 标记随检查点保存，续跑时也知道是降级结果
      if (!await queue.checkpoint(
        j,
        'extract',
        payload,
        fallback ? p.fatal : p.dropped,
      )) {
        return RunResult.lost;
      }
    }

    // ---- S3 时间（检查点 time）----
    if (await _stage(j, 'time') == null) {
      final times = computeTimes(
        payload,
        inputUtcMs: card['input_utc_ms'] as int,
        tzName: card['input_tz'] as String,
        dayBoundaryMin: card['day_boundary_min'] as int,
      );
      if (!await queue.checkpoint(j, 'time', times)) return RunResult.lost;
    }
    return _publish(j, payload['_fallback'] == true ? 'fallback' : 'done');
  }

  /// 服务层错误的处理；null = 可以继续（没有错误，或是交给结构修复处理的 bad_response）。
  Future<RunResult?> _serviceFailure(
    Job j,
    ProviderErrorKind? e, {
    int failures = 1,
  }) async {
    switch (e) {
      case null ||
          ProviderErrorKind.badResponse ||
          ProviderErrorKind.schemaViolation:
        return null;
      case ProviderErrorKind.auth ||
          ProviderErrorKind.paymentRequired ||
          ProviderErrorKind.blockedUserAgent:
        return await queue.pauseService(j, e.name)
            ? RunResult.paused
            : RunResult.lost;
      case ProviderErrorKind.timeout ||
          ProviderErrorKind.network ||
          ProviderErrorKind.unavailable ||
          ProviderErrorKind.rateLimited:
        return _failed(await queue.fail(j, e.name, failures: failures));
      case ProviderErrorKind.badRequest:
        // 请求本身不被接受（4xx）：重试没有意义，也不该因为一张卡暂停整个服务 → 这张卡直接标为失败
        return _failed(await queue.fail(j, e.name, permanent: true));
    }
  }

  RunResult _failed(String r) => switch (r) {
    'dead' => RunResult.dead,
    'retry' => RunResult.retry,
    _ => RunResult.lost,
  };

  Future<RunResult> _superseded(Job j) async {
    await s.tx(() => queue.supersede(j));
    return RunResult.superseded;
  }

  /// S9 发布（一个事务）。两类守卫分开处理：
  /// - 卡片已失效（被删除、revision 或 generation 变了）→ 结果作废（superseded），任务与 run 收尾；
  /// - 只是令牌失效（租约过期或被接管）→ 什么都不写（lost）；run 与检查点保留，任务等下一次领取时续跑。
  Future<RunResult> _publish(Job j, String outcome) async {
    try {
      final result = await s.tx(() async {
        final c = await s.q(
          'SELECT revision, analysis_generation AS g, deleted_utc_ms FROM cards WHERE id=?',
          [j.cardId],
        );
        if (c.isEmpty ||
            c.single['deleted_utc_ms'] != null ||
            c.single['revision'] != j.revision ||
            c.single['g'] != j.generation) {
          await queue.supersede(j);
          return RunResult.superseded;
        }
        if (!await queue.holds(j)) return RunResult.lost;
        await s.x(
          'UPDATE cards SET current_run_id=?, analysis_state=? WHERE id=?',
          [j.runId, outcome, j.cardId],
        );
        final complete = await rebuildProjection(
          s,
          j.cardId,
          allowPartial: true,
          threadCorrection: false,
        );
        if (!complete) {
          outcome = 'partial';
          await s.x("UPDATE cards SET analysis_state='partial' WHERE id=?", [
            j.cardId,
          ]);
        }
        await queue.finish(j, outcome);
        if (outcome != 'fallback') {
          await enqueuePeopleResolutions(s, cardId: j.cardId);
          await enqueueThreadResolution(s, j.cardId);
        }
        return outcome == 'done'
            ? RunResult.done
            : outcome == 'partial'
            ? RunResult.partial
            : RunResult.fallback;
      });
      // 发布已提交；每条 prelink 再各自独立事务，失败保留待重试，不回滚必需阶段。
      if (result == RunResult.done || result == RunResult.partial) {
        await applyThreadPrelinks(s);
      }
      return result;
    } catch (_) {
      // 发布事务已整笔回滚（current_run_id 未变）；任务按可重试错误处理，下次从检查点续跑
      return _failed(await queue.fail(j, 'publish_failed'));
    }
  }

  static String _iso(int utcMs, int offsetMin) {
    final t = DateTime.fromMillisecondsSinceEpoch(
      utcMs + offsetMin * 60000,
      isUtc: true,
    ).toIso8601String().substring(0, 19);
    final a = offsetMin.abs();
    return '$t${offsetMin < 0 ? '-' : '+'}${(a ~/ 60).toString().padLeft(2, '0')}:${(a % 60).toString().padLeft(2, '0')}';
  }
}
