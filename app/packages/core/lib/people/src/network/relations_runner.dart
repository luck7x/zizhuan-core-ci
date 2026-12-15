// 按天抽关系证据的执行者（2026-12-14，流程照挂大事的执行者；v2 见 docs/person-knowledge-plan.md §3）：领取 → 读快照与人物档案 → 请求
// （每次实际请求前核对租约）→ 校验 → 结构不对时返修一次（预算持久化）→ 发布事务：重核租约与当天指纹，整批替换这一天 AI 抽的证据
// （用户划掉的同一条不写回；一端是"我"时换成 is_self 的人，没有就建）、成功指纹、任务完成。按对核对由它自己的任务看证据变了没有。
// 用户 2026-12-14 定：不设每日上限，排队分批做。
import 'dart:async';
import 'dart:convert';

import '../../../infra/src/ai/envelope.dart';
import '../../../infra/src/db/store.dart';
import '../../../infra/src/jobs/job_queue.dart';
import '../../../infra/src/jobs/service_pause.dart';
import '../ai/person_network_assets.dart';
import '../ai/person_network_model.dart';
import '../knowledge/archive.dart';
import 'relations_check.dart';
import 'relations_input.dart';
import 'relations_jobs.dart';

class _Lost implements Exception {}

class DayRelationsRunner {
  DayRelationsRunner(this.s, this.model, {this.renewEvery = const Duration(seconds: 20)}) : queue = dayRelationsQueue(s);
  final Store s;
  final StructuredTaskModel? model;
  final KindJobQueue queue;
  final Duration renewEvery;

  Future<JobRunResult?> runNext() async {
    await enqueueDayRelations(s);
    if (await servicePaused(s)) return null;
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
      final date = job['subject_id'] as String, input = await readRelationsInput(s, date);
      if (input == null) {
        return await s.tx(() async {
          if (!await valid()) return JobRunResult.lost;
          if (await readRelationsInput(s, date) != null) {
            await queue.settle(job, 'cancelled', error: 'content_changed');
            return JobRunResult.superseded;
          }
          await clearRelationDay(s, date);
          await queue.settle(job, 'done');
          return JobRunResult.done;
        });
      }
      if (input.hash != job['stage']) return await settle('cancelled', JobRunResult.superseded, error: 'content_changed');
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

      final archive = await readArchive(s, include: input.people);
      final user = {'role': 'user', 'content': input.userMessage(archive)};
      var reply = await m.request([user], beforeRequest: before);
      if (await failed(reply.error) case final r?) return r;
      var check = checkRelations(reply.raw, input, archive);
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
        check = checkRelations(reply.raw, input, archive);
        if (check.structural.isNotEmpty) return JobRunResult.values.byName(await queue.fail(job, ProviderErrorKind.schemaViolation.name));
      }
      return await _publish(job, input, check.links, m.model, valid);
    } on _Lost {
      return JobRunResult.lost;
    } catch (e) {
      final detail = '${e.runtimeType}: ${'$e'.split('\n').first}';
      return JobRunResult.values.byName(await queue.fail(job, 'internal: ${detail.length > 160 ? detail.substring(0, 160) : detail}'));
    } finally {
      timer.cancel();
    }
  }

  Future<JobRunResult> _publish(Row job, RelationsInput input, List<RelationLink> links, String modelName, Future<bool> Function() valid) =>
      s.tx(() async {
        if (!await valid()) return JobRunResult.lost;
        final current = await readRelationsInput(s, input.date);
        if (current == null || current.hash != input.hash) {
          await queue.settle(job, 'cancelled', error: 'content_changed');
          return JobRunResult.superseded;
        }
        String keyOf(String card, String a, String b, String type, String label) => '$card|${([a, b]..sort()).join('|')}|$type|$label';
        final revoked = {
          for (final r in await s.q('SELECT card_id, a_person_id, b_person_id, type, label FROM ai_relations WHERE logical_date=? AND revoked_utc_ms IS NOT NULL', [input.date]))
            keyOf(r['card_id'] as String, r['a_person_id'] as String, r['b_person_id'] as String, r['type'] as String, r['label'] as String),
        };
        // 内容完全相同的旧证据原样留下（id 不变，按对核对就不用重做），其余整批替换
        String same(Object? card, Object? a, Object? b, Object? type, Object? category, Object? label, Object? polarity, Object? directed, Object? quote,
                Object? resolve) =>
            jsonEncode([card, a, b, type, category, label, polarity, directed, quote, resolve]);
        final old = {
          for (final r in await s.q('SELECT * FROM ai_relations WHERE logical_date=? AND revoked_utc_ms IS NULL', [input.date]))
            same(r['card_id'], r['a_person_id'], r['b_person_id'], r['type'], r['category'], r['label'], r['polarity'], r['directed'], r['quote'], r['resolve']):
                r['id'] as String,
        };
        final me = links.any((l) => l.a == meRef || l.b == meRef) ? await ensureSelfPerson(s) : '';
        final keep = <String>{};
        for (final l in links) {
          final a = l.a == meRef ? me : l.a, b = l.b == meRef ? me : l.b;
          if (revoked.contains(keyOf(l.cardId, a, b, l.type, l.label))) continue;
          final kept = old[same(l.cardId, a, b, l.type, l.category, l.label, l.polarity, l.directed ? 1 : 0, l.quote, l.resolve)];
          if (kept != null && keep.add(kept)) continue;
          await s.x(
            'INSERT INTO ai_relations (id, logical_date, card_id, a_person_id, b_person_id, type, label, polarity, directed, quote, category, resolve, created_utc_ms) '
            'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?)',
            [s.newId(), input.date, l.cardId, a, b, l.type, l.label, l.polarity, l.directed ? 1 : 0, l.quote, l.category, l.resolve, s.now],
          );
        }
        for (final id in old.values) {
          if (!keep.contains(id)) await s.x('DELETE FROM ai_relations WHERE id=?', [id]);
        }
        await s.x(
          'INSERT INTO relation_days (logical_date,dirty_utc_ms,done_hash,done_utc_ms,prompt_version,model) VALUES (?,NULL,?,?,?,?) '
          'ON CONFLICT(logical_date) DO UPDATE SET dirty_utc_ms=NULL, done_hash=excluded.done_hash, done_utc_ms=excluded.done_utc_ms, '
          'prompt_version=excluded.prompt_version, model=excluded.model',
          [input.date, input.hash, s.now, personRelationsPromptVersion, modelName],
        );
        await queue.settle(job, 'done');
        return JobRunResult.done;
      });
}
