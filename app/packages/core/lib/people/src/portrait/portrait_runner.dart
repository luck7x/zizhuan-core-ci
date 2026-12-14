// AI 人物画像的执行者（2026-12-14，流程照关系抽取的执行者）：关系抽取还有任务时先不领 → 领取 → 读关系网与快照 →
// 自动任务且指纹和上次画像相同就直接收场 → 请求（每次实际请求前核对租约）→ 校验 → 结构不对时返修一次（预算持久化）→
// 发布事务：重核租约、人还在，整份替换这个人的画像、任务完成。请求期间内容又变了照样发布（存的是请求时的指纹，下次批次会再做）。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_assets.dart';
import '../ai/person_network_model.dart';
import '../network/person_network.dart';
import 'portrait_check.dart';
import 'portrait_input.dart';
import 'portrait_jobs.dart';

class _Lost implements Exception {}

class PersonPortraitRunner {
  PersonPortraitRunner(this.s, this.model, {required this.tzName, this.renewEvery = const Duration(seconds: 20)})
      : queue = personPortraitQueue(s);
  final Store s;
  final StructuredTaskModel? model;
  final String tzName;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    if (await servicePaused(s) || await relationsPending(s)) return null;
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
      final personId = job['subject_id'] as String;
      if (!await portraitEligible(s, personId)) return await settle('cancelled', JobRunResult.superseded, error: 'not_eligible');
      final input = await readPortraitInput(s, personId, await readNetwork(s, today: portraitToday(s, tzName)));
      if (input == null) return await settle('cancelled', JobRunResult.superseded, error: 'no_cards');
      if (job['stage'] != portraitForce) {
        final stored = await s.q('SELECT source_hash FROM person_portraits WHERE person_id=?', [personId]);
        if (stored.isNotEmpty && stored.single['source_hash'] == input.hash) return await settle('done', JobRunResult.done);
      }
      final m = model;
      if (m == null || !m.hasCredentials) return await settle('waiting_dependency', JobRunResult.waiting, error: 'credentials');
      Future<void> before() async {
        if (!await valid()) throw _Lost();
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
        return JobRunResult.values.byName(await queue.fail(job, error.name, permanent: error == ProviderErrorKind.badRequest));
      }

      final user = {'role': 'user', 'content': input.message};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var check = checkPortrait(reply.raw, input);
      if (check.structural.isNotEmpty) {
        if (job['repair_used'] == 1) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
        Future<void> beforeRepair() async {
          if (!await valid() || !await s.tx(() async => await valid() && await queue.markRepairUsed(job))) throw _Lost();
        }

        reply = await m.request([
          user,
          {'role': 'assistant', 'content': jsonEncode(reply.raw)},
          {'role': 'user', 'content': '上一次的输出没有通过校验，请修正后重新输出完整的 JSON。错误：\n${check.structural.map((e) => '- $e').join('\n')}'},
        ], beforeRequest: beforeRepair);
        if (await failed(reply.error) case final r?) return r;
        check = checkPortrait(reply.raw, input);
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      final portrait = check.portrait!;
      return await s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        if (!await portraitEligible(s, personId)) {
          await queue.settle(job, 'cancelled', error: 'not_eligible');
          return JobRunResult.superseded;
        }
        await s.x(
          'INSERT INTO person_portraits (person_id, portrait_json, source_hash, card_ids_json, generated_utc_ms, model, prompt_version) VALUES (?,?,?,?,?,?,?) '
          'ON CONFLICT(person_id) DO UPDATE SET portrait_json=excluded.portrait_json, source_hash=excluded.source_hash, card_ids_json=excluded.card_ids_json, '
          'generated_utc_ms=excluded.generated_utc_ms, model=excluded.model, prompt_version=excluded.prompt_version',
          [personId, jsonEncode(portrait), input.hash, jsonEncode(input.cardIds.values.toList()), s.now, m.model, personPortraitPromptVersion],
        );
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
    } on _Lost {
      return JobRunResult.lost;
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }
}
