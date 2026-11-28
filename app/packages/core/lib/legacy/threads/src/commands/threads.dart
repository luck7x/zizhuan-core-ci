import 'dart:convert';

import '../../../../people/src/domain/identity.dart';
import '../../../../base/src/text/text_mapping.dart';
import '../../../../infra/src/db/store.dart';
import '../pipeline/thread_context.dart';
import '../pipeline/thread_jobs.dart';
import '../pipeline/thread_hint_cooldown.dart';
import '../../../extraction/src/projection/rebuild.dart';
import '../projection/threads.dart';
import '../../../../cards/src/cards.dart';
import '../../../../infra/src/commands/command_log.dart';
import 'thread_calibration.dart';
import 'thread_prelinks.dart';
import '../../../../infra/src/calibration/calibration.dart';

export '../projection/threads.dart' show evaluateThreads;
export 'thread_prelinks.dart' show applyThreadPrelinks, readThreadPrelinks;
export '../pipeline/suggestion_runner.dart'
    show enqueueDailySuggestion, readOpenSuggestion;
export '../pipeline/instant_thread_hints.dart' show readInstantThreadHints;

class ThreadCommands {
  /// [cards] 只有 [createCardForThread] 用到，须是装配好的卡片命令（assembly/assembly.dart 的 threadCommands）。
  ThreadCommands(this.s, {this.cards});
  final CardCommands? cards;
  final Store s;

  /// AI 方案复用人工归属的内部写入；调用方已持有事务和唯一命令日志。
  Future<void> applyCardEditLink(
    String command,
    Row event, {
    String? threadId,
    String? createTitle,
    bool unlink = false,
  }) async {
    if (createTitle != null) {
      threadId = s.newId();
      await _createThreadRow(threadId, createTitle);
      final args = (jsonDecode(
        (await s.q('SELECT args_json FROM command_log WHERE id=?', [
              command,
            ])).single['args_json']
            as String,
      ) as Map).cast<String, Object?>();
      await CommandJournal(s).updateArgs(command, {
        ...args,
        'newThreadIds': [...?args['newThreadIds'] as List?, threadId],
      });
      await enqueueRecentThreadResolutions(s);
    }
    final current = (await s.q(
      "SELECT * FROM thread_event_links WHERE event_key=? AND state='linked'",
      [event['event_key']],
    )).firstOrNull;
    if (unlink) {
      if (current == null || current['thread_id'] != threadId) {
        throw CommandRejected('stale');
      }
      if (current['via'] == 'decision') {
        await _calibrate(command, event, current, 'thread_link', 'rejected');
      }
      await _linkOverride(command, event, threadId!, {'state': 'rejected'});
    } else {
      await _thread(threadId!);
      if (current != null && current['thread_id'] != threadId) {
        if (current['via'] == 'decision') {
          await _calibrate(command, event, current, 'thread_link', threadId);
        }
        await _linkOverride(command, event, current['thread_id'] as String, {
          'state': 'rejected',
        });
      }
      await _auditLinkCorrection(command, event, threadId);
      await _linkOverride(command, event, threadId, {
        'state': 'linked',
        'kind': 'progress',
      });
    }
    await _refreshCalibrations(command);
  }

  Future<void> _createThreadRow(String id, String name) async {
    await s.x(
      "INSERT INTO threads (id,title,status,started_utc_ms,created_utc_ms) VALUES (?,?,'active',?,?)",
      [id, name, s.now, s.now],
    );
    await appendThreadStatus(s, id, 'active', source: 'user', reason: 'start');
  }

  /// 当前写卡 API 为 writeCard；参数与返回值完全沿用它，卡片与 prelink 同事务提交。
  Future<String> createCardForThread(
    String content,
    String threadId, {
    String tzName = 'Asia/Shanghai',
    int dayBoundaryMin = 240,
    int? inputUtcMs,
    bool autoAnalyze = true,
  }) => s.tx(() async {
    if ((await s.q(
      'SELECT id FROM threads WHERE id=? AND archived_utc_ms IS NULL',
      [threadId],
    )).isEmpty) {
      throw CommandRejected('no_thread');
    }
    final card = await (cards ?? (throw StateError('createCardForThread 需要装配好的卡片命令'))).writeCard(
      content,
      tzName: tzName,
      dayBoundaryMin: dayBoundaryMin,
      inputUtcMs: inputUtcMs,
      autoAnalyze: autoAnalyze,
    );
    final revision =
        (await s.q('SELECT revision FROM cards WHERE id=?', [
              card,
            ])).single['revision']
            as int;
    await putThreadPrelink(s, card, threadId, revision);
    return card;
  });

  Future<void> dismissPrelink(String cardId) => removeThreadPrelink(s, cardId);

  Future<String> acceptInstantHint(
    String eventKey, {
    required String title,
    required int expectedRevision,
    String? expectedRunId,
  }) => s.tx(() async {
    final name = title.trim();
    if (name.isEmpty) throw CommandRejected('empty');
    final event = await _event(eventKey, expectedRevision, expectedRunId);
    if (event['self_project_hint'] != 'possible' ||
        !const {'past', 'ongoing', 'planned'}.contains(event['tense'])) {
      throw CommandRejected('stale');
    }
    final normalized = normalizePersonText(name);
    final existing =
        (await s.q(
              'SELECT id,title FROM threads WHERE archived_utc_ms IS NULL ORDER BY created_utc_ms,id',
            ))
            .where(
              (t) => normalizePersonText(t['title'] as String) == normalized,
            )
            .firstOrNull;
    final current = (await s.q(
      "SELECT * FROM thread_event_links WHERE event_key=? AND state='linked'",
      [eventKey],
    )).firstOrNull;
    if (current != null &&
        current['via'] == 'manual' &&
        current['thread_id'] != existing?['id']) {
      throw CommandRejected('linked_elsewhere');
    }
    final thread = existing?['id'] as String? ?? s.newId();
    final command = await _eventCommand('acceptInstantHint', event, thread, {
      if (existing == null) 'newThreadId': thread,
    });
    if (existing == null) {
      await s.x(
        "INSERT INTO threads(id,title,status,started_utc_ms,created_utc_ms) VALUES (?,?,'active',?,?)",
        [thread, name, s.now, s.now],
      );
      await appendThreadStatus(
        s,
        thread,
        'active',
        source: 'user',
        reason: 'start',
      );
    }
    if (current != null && current['thread_id'] != thread) {
      if (current['via'] == 'decision') {
        await _calibrate(command, event, current, 'thread_link', thread);
      }
      await _linkOverride(command, event, current['thread_id'] as String, {
        'state': 'rejected',
      });
    }
    await _auditLinkCorrection(command, event, thread);
    await _linkOverride(command, event, thread, {
      'state': 'linked',
      'kind': 'progress',
    });
    await _refreshCalibrations(command);
    await rebuildProjection(s, event['card_id'] as String);
    if (existing == null) {
      await enqueueRecentThreadResolutions(s);
    }
    return command;
  });

  Future<String> dismissInstantHint(String eventKey) => s.tx(() async {
    final event = await _event(eventKey, null, null);
    final command = await CommandJournal(s)
        .record('dismissInstantHint', args: {'eventKey': eventKey});
    await writeThreadHintCooldown(
      s,
      command,
      [eventKey],
      [event['card_id'] as String],
    );
    return command;
  });

  Future<String> acceptSuggestion(
    String suggestionId, {
    String? title,
  }) => s.tx(() async {
    final rows = await s.q(
      "SELECT * FROM thread_suggestions WHERE id=? AND state='open'",
      [suggestionId],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    final suggestion = rows.single;
    final name = title == null || title.trim().isEmpty
        ? (suggestion['title'] as String? ?? '').trim()
        : title.trim();
    if (name.isEmpty) throw CommandRejected('empty');
    final thread = s.newId(), journal = CommandJournal(s);
    final command = await journal.record(
      'acceptSuggestion',
      args: {
        'suggestionId': suggestionId,
        'threadId': thread,
        'newThreadId': thread,
      },
    );
    await s.x(
      "INSERT INTO threads(id,title,status,started_utc_ms,created_utc_ms) VALUES (?,?,'active',?,?)",
      [thread, name, s.now, s.now],
    );
    await appendThreadStatus(
      s,
      thread,
      'active',
      source: 'user',
      reason: 'start',
    );
    final affectedCards = <String>{};
    for (final key in (jsonDecode(
      suggestion['member_event_keys_json'] as String,
    ) as List).cast<String>().toSet()) {
      final events = await s.q(
        'SELECT e.*,c.content,c.revision,c.current_run_id FROM events e JOIN cards c ON c.id=e.card_id '
        'WHERE e.event_key=? AND c.deleted_utc_ms IS NULL AND e.source_revision=c.revision AND e.source_run_id=c.current_run_id '
        'AND c.updated_utc_ms<=? AND NOT EXISTS(SELECT 1 FROM card_revisions r WHERE r.card_id=c.id AND r.edited_utc_ms>=?)',
        [key, suggestion['created_utc_ms'], suggestion['created_utc_ms']],
      );
      if (events.isEmpty) continue;
      final event = events.single;
      final previous = (await s.q(
        "SELECT * FROM thread_event_links WHERE event_key=? AND state='linked'",
        [key],
      )).firstOrNull;
      if (previous?['via'] == 'manual') continue;
      if (previous != null) {
        if (previous['via'] == 'decision') {
          await _calibrate(command, event, previous, 'thread_link', thread);
        }
        await _linkOverride(command, event, previous['thread_id'] as String, {
          'state': 'rejected',
        });
      }
      await _auditLinkCorrection(command, event, thread);
      await _linkOverride(command, event, thread, {
        'state': 'linked',
        'kind': 'progress',
      });
      affectedCards.add(event['card_id'] as String);
    }
    await s.x("UPDATE thread_suggestions SET state='accepted' WHERE id=?", [
      suggestionId,
    ]);
    await _refreshCalibrations(command);
    for (final card in affectedCards) {
      await rebuildProjection(s, card);
    }
    await enqueueRecentThreadResolutions(s);
    return command;
  });

  Future<String> rejectSuggestion(String suggestionId) => s.tx(() async {
    final rows = await s.q(
      "SELECT * FROM thread_suggestions WHERE id=? AND state='open'",
      [suggestionId],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    final command = await CommandJournal(s)
        .record('rejectSuggestion', args: {'suggestionId': suggestionId});
    final suggestion = rows.single;
    await writeThreadHintCooldown(
      s,
      command,
      (jsonDecode(suggestion['member_event_keys_json'] as String) as List)
          .cast<String>(),
      (jsonDecode(suggestion['member_card_ids_json'] as String) as List)
          .cast<String>(),
    );
    await s.x("UPDATE thread_suggestions SET state='rejected' WHERE id=?", [
      suggestionId,
    ]);
    return command;
  });

  /// 返回事件线 ID；撤销用的命令 ID 可由 command_log 的 args.newThreadId 查询。
  Future<String> createThread(String name, {List<String> aliases = const []}) =>
      s.tx(() async {
        if (name.trim().isEmpty) throw CommandRejected('empty');
        final id = s.newId(), journal = CommandJournal(s);
        final command = await journal.record(
          'createThread',
          args: {'threadId': id, 'newThreadId': id},
        );
        await _createThreadRow(id, name.trim());
        final added = await _addAliases(id, aliases);
        await journal.updateArgs(command, {
          'threadId': id,
          'newThreadId': id,
          'addedAliasIds': added,
        });
        await enqueueRecentThreadResolutions(s);
        return id;
      });

  Future<String> editThread(
    String id, {
    String? name,
    List<String> addAliases = const [],
    List<String> removeAliasIds = const [],
  }) => s.tx(() async {
    final thread = await _thread(id), fields = <String, Object?>{};
    if (name != null) {
      if (name.trim().isEmpty) throw CommandRejected('empty');
      fields['title'] = name.trim();
    }
    final oldAliases = await s.q(
      'SELECT * FROM thread_aliases WHERE thread_id=?',
      [id],
    );
    if (!removeAliasIds.every(
      (aliasId) => oldAliases.any((a) => a['id'] == aliasId),
    )) {
      throw CommandRejected('stale');
    }
    final removed = oldAliases
        .where((a) => removeAliasIds.contains(a['id']))
        .toList();
    final journal = CommandJournal(s),
        command = await journal.record('editThread', args: {'threadId': id});
    for (final alias in removed) {
      await s.x('DELETE FROM thread_aliases WHERE id=?', [alias['id']]);
    }
    if (fields.isNotEmpty) {
      await s.x('UPDATE threads SET title=? WHERE id=?', [fields['title'], id]);
    }
    final added = await _addAliases(id, addAliases);
    await journal.updateArgs(command, {
      'threadId': id,
      'oldFields': {for (final f in fields.keys) f: thread[f]},
      'addedAliasIds': added,
      'removedAliases': removed,
    });
    await recomputeThreads(s, [id]);
    await enqueueRecentThreadResolutions(s);
    return command;
  });

  Future<String> archiveThread(String id) => s.tx(() async {
    final thread = await _thread(id);
    final command = await CommandJournal(s).record(
      'archiveThread',
      args: {
        'threadId': id,
        'oldFields': {'archived_utc_ms': thread['archived_utc_ms']},
      },
    );
    await s.x('UPDATE threads SET archived_utc_ms=? WHERE id=?', [s.now, id]);
    await rebuildCardsForThread(s, id);
    return command;
  });

  Future<String> linkThread(
    String eventKey,
    String threadId, {
    String kind = 'progress',
    String? fromThreadId,
    int? expectedRevision,
    String? expectedRunId,
  }) => s.tx(() async {
    if (!const {'progress', 'mention'}.contains(kind)) {
      throw CommandRejected('invalid_value');
    }
    await _thread(threadId);
    final event = await _event(eventKey, expectedRevision, expectedRunId);
    final current = await s.q(
      "SELECT * FROM thread_event_links WHERE event_key=? AND state='linked'",
      [eventKey],
    );
    if (fromThreadId != null) {
      if (fromThreadId == threadId ||
          current.isEmpty ||
          current.single['thread_id'] != fromThreadId) {
        throw CommandRejected('stale');
      }
      await _thread(fromThreadId);
    } else if (current.isNotEmpty && current.single['thread_id'] != threadId) {
      throw CommandRejected('stale');
    }
    final command = await _eventCommand('linkThread', event, threadId, {
      'kind': kind,
      'fromThreadId': fromThreadId,
    });
    if (current.isNotEmpty && current.single['via'] == 'decision') {
      await _calibrate(
        command,
        event,
        current.single,
        fromThreadId == null ? 'thread_kind' : 'thread_link',
        fromThreadId == null ? kind : threadId,
      );
    }
    await _auditLinkCorrection(command, event, threadId);
    if (fromThreadId != null) {
      await _linkOverride(command, event, fromThreadId, {'state': 'rejected'});
    }
    await _linkOverride(command, event, threadId, {
      'state': 'linked',
      'kind': kind,
    });
    await _refreshCalibrations(command);
    await rebuildProjection(s, event['card_id'] as String);
    return command;
  });

  Future<String> unlinkThread(
    String eventKey,
    String threadId, {
    int? expectedRevision,
    String? expectedRunId,
  }) => s.tx(() async {
    await _thread(threadId);
    final event = await _event(eventKey, expectedRevision, expectedRunId);
    await _linked(eventKey, threadId);
    final command = await _eventCommand(
      'unlinkThread',
      event,
      threadId,
      const {},
    );
    final old = (await s.q(
      'SELECT * FROM thread_event_links WHERE event_key=? AND thread_id=?',
      [eventKey, threadId],
    )).single;
    if (old['via'] == 'decision') {
      await _calibrate(command, event, old, 'thread_link', 'rejected');
    }
    await _linkOverride(command, event, threadId, {'state': 'rejected'});
    await _refreshCalibrations(command);
    await rebuildProjection(s, event['card_id'] as String);
    return command;
  });

  /// 同卡多事件原子归入；自动归属可替换，后来的人工归属受保护；一个命令供一次撤销。
  Future<String> linkThreadMany(
    List<String> eventKeys,
    String threadId, {
    required int expectedRevision,
    String? expectedRunId,
  }) => s.tx(() async {
    if (eventKeys.isEmpty) throw CommandRejected('not_found');
    await _thread(threadId);
    final selected = <({Row event, Row? previous})>[];
    String? cardId;
    for (final key in eventKeys.toSet()) {
      final event = await _event(key, expectedRevision, expectedRunId);
      if (cardId != null && cardId != event['card_id']) {
        throw CommandRejected('not_found');
      }
      cardId = event['card_id'] as String;
      final current = (await s.q(
        "SELECT * FROM thread_event_links WHERE event_key=? AND state='linked'",
        [key],
      )).firstOrNull;
      if (current != null &&
          current['thread_id'] != threadId &&
          current['via'] == 'manual') {
        throw CommandRejected('manual_elsewhere');
      }
      selected.add((event: event, previous: current));
    }
    final command = await CommandJournal(s).record(
      'linkThreadMany',
      cardId: cardId!,
      expectedRevision: expectedRevision,
      args: {
        'eventKeys': selected.map((e) => e.event['event_key']).toList(),
        'threadId': threadId,
        'kind': 'progress',
      },
    );
    for (final item in selected) {
      final previous = item.previous;
      if (previous != null && previous['via'] == 'decision') {
        final changedThread = previous['thread_id'] != threadId;
        await _calibrate(
          command,
          item.event,
          previous,
          changedThread ? 'thread_link' : 'thread_kind',
          changedThread ? threadId : 'progress',
        );
      }
      if (previous != null && previous['thread_id'] != threadId) {
        await _linkOverride(
          command,
          item.event,
          previous['thread_id'] as String,
          {'state': 'rejected'},
        );
      }
      await _auditLinkCorrection(command, item.event, threadId);
      await _linkOverride(command, item.event, threadId, {
        'state': 'linked',
        'kind': 'progress',
      });
    }
    await _refreshCalibrations(command);
    await rebuildProjection(s, cardId);
    await removeThreadPrelink(s, cardId);
    return command;
  });

  Future<String> setThreadStatus(
    String id,
    String status, {
    bool? exemptNoFollowup,
  }) => s.tx(() async {
    if (!const {'active', 'no_followup', 'paused', 'ended'}.contains(status)) {
      throw CommandRejected('invalid_value');
    }
    final thread = await _thread(id);
    final command = await CommandJournal(s).record(
      'setThreadStatus',
      args: {
        'threadId': id,
        'oldStatus': thread['status'],
        if (exemptNoFollowup != null)
          'oldFields': {'remind_exempt': thread['remind_exempt']},
      },
    );
    if (exemptNoFollowup != null) {
      await s.x('UPDATE threads SET remind_exempt=? WHERE id=?', [
        exemptNoFollowup ? 1 : 0,
        id,
      ]);
    }
    await appendThreadStatus(s, id, status, source: 'user', reason: 'manual');
    await s.x('UPDATE threads SET status=? WHERE id=?', [status, id]);
    await recomputeThreads(s, [id]);
    return command;
  });

  Future<String> markKey(
    String eventKey,
    String threadId,
    bool isKey, {
    int? expectedRevision,
    String? expectedRunId,
  }) => s.tx(() async {
    await _thread(threadId);
    final event = await _event(eventKey, expectedRevision, expectedRunId);
    await _linked(eventKey, threadId);
    final command = await _eventCommand('markKey', event, threadId, {
      'isKey': isKey,
    });
    await _linkOverride(command, event, threadId, {'is_key': isKey});
    await rebuildProjection(s, event['card_id'] as String);
    return command;
  });

  Future<String> answerCheckin(String pendingId, String answer) =>
      s.tx(() async {
        if (!const {
          'continuing',
          'ended',
          'paused',
          'dont_remind',
        }.contains(answer)) {
          throw CommandRejected('invalid_value');
        }
        final rows = await s.q(
          "SELECT * FROM pending_confirmations WHERE id=? AND kind='checkin' AND state='open'",
          [pendingId],
        );
        if (rows.isEmpty) throw CommandRejected('stale');
        final pending = rows.single,
            id = pending['thread_id'] as String,
            thread = await _thread(id);
        if (thread['status'] != 'no_followup') throw CommandRejected('stale');
        final command = await CommandJournal(s).record(
          'answerCheckin',
          args: {
            'threadId': id,
            'pendingId': pendingId,
            'handledPendingIds': [pendingId],
            'answer': answer,
            'oldStatus': thread['status'],
            if (answer == 'dont_remind')
              'oldFields': {'remind_exempt': thread['remind_exempt']},
          },
        );
        final status = switch (answer) {
          'continuing' => 'active',
          'dont_remind' => 'no_followup',
          _ => answer,
        };
        if (answer == 'dont_remind') {
          await s.x('UPDATE threads SET remind_exempt=1 WHERE id=?', [id]);
        }
        await appendThreadStatus(
          s,
          id,
          status,
          source: 'user',
          reason: 'checkin',
        );
        await s.x(
          "UPDATE pending_confirmations SET state='accepted', resolved_utc_ms=? WHERE id=?",
          [s.now, pendingId],
        );
        await s.x('UPDATE threads SET status=? WHERE id=?', [status, id]);
        await recomputeThreads(s, [id]);
        return command;
      });

  Future<String> confirmPossible(
    String eventKey,
    String threadId, {
    int? expectedRevision,
    String? expectedRunId,
  }) => _answerPossible(
    eventKey,
    threadId,
    true,
    expectedRevision,
    expectedRunId,
  );

  Future<String> rejectPossible(
    String eventKey,
    String threadId, {
    int? expectedRevision,
    String? expectedRunId,
  }) => _answerPossible(
    eventKey,
    threadId,
    false,
    expectedRevision,
    expectedRunId,
  );

  Future<String> _answerPossible(
    String eventKey,
    String threadId,
    bool accept,
    int? revision,
    String? runId,
  ) => s.tx(() async {
    await _thread(threadId);
    final event = await _event(eventKey, revision, runId);
    final rows = await s.q(
      "SELECT * FROM thread_event_links WHERE event_key=? AND thread_id=? AND state='possible'",
      [eventKey, threadId],
    );
    if (rows.isEmpty) throw CommandRejected('stale');
    final command = await _eventCommand(
      accept ? 'confirmPossible' : 'rejectPossible',
      event,
      threadId,
      const {},
    );
    await _calibrate(
      command,
      event,
      rows.single,
      'thread_link',
      accept ? 'linked' : 'rejected',
    );
    if (accept) await _auditLinkCorrection(command, event, threadId);
    await _linkOverride(command, event, threadId, {
      'state': accept ? 'linked' : 'rejected',
    });
    if (!accept) {
      final key = '$threadId|$eventKey';
      if ((await s.q(
        "SELECT 1 FROM rejection_rules WHERE kind='thread_link' AND rule_key=? AND revoked_utc_ms IS NULL",
        [key],
      )).isEmpty) {
        await CommandJournal(s).insertOwned('rejection_rules', command, {
          'id': s.newId(),
          'kind': 'thread_link',
          'rule_key': key,
          'rejected_utc_ms': s.now,
        });
      }
    }
    await _refreshCalibrations(command);
    await rebuildProjection(s, event['card_id'] as String);
    if (!accept) await enqueueThreadResolution(s, event['card_id'] as String);
    return command;
  });

  Future<String> answerStatusChange(String pendingId, bool accept) => s.tx(
    () async {
      final rows = await s.q(
        "SELECT * FROM pending_confirmations WHERE id=? AND kind='status_change' AND state='open'",
        [pendingId],
      );
      if (rows.isEmpty) throw CommandRejected('stale');
      final pending = rows.single,
          payload = jsonDecode(pending['payload_json'] as String) as Map;
      final id = pending['thread_id'] as String, thread = await _thread(id);
      final event = await _event(
        payload['eventKey'] as String,
        pending['card_revision'] as int?,
        payload['sourceRunId'] as String?,
      );
      final card = (await s.q(
        'SELECT analysis_generation FROM cards WHERE id=?',
        [event['card_id']],
      )).single;
      if (card['analysis_generation'] != pending['generation'] ||
          thread['status'] == 'ended' ||
          !const {'paused', 'ended'}.contains(payload['targetStatus'])) {
        throw CommandRejected('stale');
      }
      final command = await CommandJournal(s).record(
        'answerStatusChange',
        cardId: event['card_id'] as String,
        expectedRevision: event['revision'] as int,
        args: {
          'threadId': id,
          'handledPendingIds': [pendingId],
          if (accept) 'oldStatus': thread['status'],
        },
      );
      if (accept) {
        await appendThreadStatus(
          s,
          id,
          payload['targetStatus'] as String,
          source: 'diary_explicit',
          reason: 'manual',
          evidenceEventKey: event['event_key'] as String,
        );
        await s.x('UPDATE threads SET status=? WHERE id=?', [
          payload['targetStatus'],
          id,
        ]);
      }
      await s.x(
        'UPDATE pending_confirmations SET state=?,resolved_utc_ms=? WHERE id=?',
        [accept ? 'accepted' : 'rejected', s.now, pendingId],
      );
      await recomputeThreads(s, [id]);
      return command;
    },
  );

  Future<void> _calibrate(
    String command,
    Row event,
    Row link,
    String task,
    String label,
  ) async {
    final id = s.newId();
    final choice = calibrationModelChoice(
      event['event_key'] as String,
      link['thread_id'] as String?,
      task == 'thread_kind'
          ? link['kind_raw'] as String
          : link['state'] as String,
    );
    await insertCalibrationExample(
      s,
      id: id,
      task: task,
      kind: 'correction',
      cardId: event['card_id'] as String?,
      configHash: calibrationConfigHash(threadResolutionVersion),
      model: '@cf/cloudflare/clef',
      modelChoice: choice,
      probability: task == 'thread_kind' ? link['kind_p'] : link['model_choice_p'],
      confidence: task == 'thread_kind'
          ? link['kind_confidence']
          : link['model_confidence'],
      label: label,
    );
    final row = (await s.q('SELECT args_json FROM command_log WHERE id=?', [
      command,
    ])).single;
    final args = (jsonDecode(row['args_json'] as String) as Map)
        .cast<String, Object?>();
    await CommandJournal(s).updateArgs(command, {
      ...args,
      'calibrationIds': [...?args['calibrationIds'] as List?, id],
    });
  }

  Future<List<Row>> _commandCalibrations(String command) async {
    final args = jsonDecode(
      (await s.q('SELECT args_json FROM command_log WHERE id=?', [
            command,
          ])).single['args_json']
          as String,
    ) as Map;
    final rows = <Row>[];
    for (final id in args['calibrationIds'] as List? ?? const []) {
      rows.addAll(
        await s.q('SELECT * FROM calibration_examples WHERE id=?', [id]),
      );
    }
    return rows;
  }

  Future<void> _refreshCalibrations(String command) async {
    final overrides = await s.q(
      'SELECT * FROM user_overrides WHERE origin_command_id=?',
      [command],
    );
    await refreshCalibrationAuditLabels(s, [
      ...await _commandCalibrations(command),
      ...calibrationScopesForOverrides(overrides),
    ]);
  }

  /// 正向人工归入也纠正 none/其它线的历史判断；同一命令、同一事件只补一条归属纠正。
  Future<void> _auditLinkCorrection(
    String command,
    Row event,
    String thread,
  ) async {
    final rows = await s.q(
      "SELECT * FROM calibration_examples WHERE sample_kind='random_audit' AND card_id=? AND task='thread_link' "
      "AND CASE WHEN json_valid(model_choice) THEN json_extract(model_choice,'\$.event') END=? ORDER BY rowid DESC",
      [event['card_id'], event['event_key']],
    );
    final mismatched = rows.where((r) {
      final choice = jsonDecode(r['model_choice'] as String) as Map;
      return choice['thread'] != thread || choice['choice'] != 'linked';
    }).firstOrNull;
    if (mismatched == null) return;
    if ((await _commandCalibrations(command)).any(
      (r) =>
          r['task'] == 'thread_link' &&
          (jsonDecode(r['model_choice'] as String) as Map)['event'] ==
              event['event_key'],
    )) {
      return;
    }
    final old = jsonDecode(mismatched['model_choice'] as String) as Map;
    await _calibrate(
      command,
      event,
      {
        'thread_id': old['thread'],
        'state': old['choice'],
        'model_choice_p': mismatched['model_p'],
        'model_confidence': mismatched['model_confidence'],
      },
      'thread_link',
      thread,
    );
  }

  Future<Row> _thread(String id) async {
    final rows = await s.q(
      'SELECT * FROM threads WHERE id=? AND archived_utc_ms IS NULL',
      [id],
    );
    if (rows.isEmpty) throw CommandRejected('not_found');
    return rows.single;
  }

  Future<Row> _event(String key, int? revision, String? runId) async {
    final rows = await s.q(
      'SELECT e.*, c.content, c.revision, c.current_run_id, c.deleted_utc_ms FROM events e JOIN cards c ON c.id=e.card_id WHERE e.event_key=?',
      [key],
    );
    if (rows.isEmpty) throw CommandRejected('not_found');
    final event = rows.single;
    if (event['deleted_utc_ms'] != null ||
        event['source_revision'] != event['revision'] ||
        event['source_run_id'] != event['current_run_id'] ||
        (revision != null && event['revision'] != revision) ||
        (runId != null && event['current_run_id'] != runId)) {
      throw CommandRejected('stale');
    }
    return event;
  }

  Future<void> _linked(String event, String thread) async {
    if ((await s.q(
      "SELECT 1 FROM thread_event_links WHERE event_key=? AND thread_id=? AND state='linked'",
      [event, thread],
    )).isEmpty) {
      throw CommandRejected('not_found');
    }
  }

  Future<String> _eventCommand(
    String kind,
    Row event,
    String thread,
    Map<String, Object?> fields,
  ) => CommandJournal(s).record(
    kind,
    cardId: event['card_id'] as String,
    expectedRevision: event['revision'] as int,
    args: {'eventKey': event['event_key'], 'threadId': thread, ...fields},
  );

  Future<void> _linkOverride(
    String command,
    Row event,
    String thread,
    Map<String, Object?> changed,
  ) async {
    final journal = CommandJournal(s), fields = <String, Object?>{};
    final old = await s.q(
      "SELECT * FROM user_overrides WHERE event_key=? AND thread_id=? AND target_kind='thread_link' AND revoked_utc_ms IS NULL ORDER BY created_utc_ms,id",
      [event['event_key'], thread],
    );
    for (final o in old) {
      if (const {'ok', 'remapped'}.contains(o['remap_state']) &&
          o['operation'] == 'set') {
        fields.addAll(
          (jsonDecode(o['value_json'] as String) as Map)
              .cast<String, Object?>(),
        );
      }
      await journal.revoke('user_overrides', o['id'] as String, command);
    }
    fields.addAll(changed);
    final anchor = TextAnchor.at(
      event['content'] as String,
      event['span_start'] as int,
      event['span_end'] as int,
    );
    await journal.insertOwned('user_overrides', command, {
      'id': s.newId(),
      'card_id': event['card_id'],
      'base_revision': event['revision'],
      'target_kind': 'thread_link',
      'event_key': event['event_key'],
      'thread_id': thread,
      'anchor_start': anchor.start,
      'anchor_end': anchor.end,
      'anchor_text': anchor.text,
      'anchor_before': anchor.before,
      'anchor_after': anchor.after,
      'operation': 'set',
      'value_json': jsonEncode(fields),
      'created_utc_ms': s.now,
    });
  }

  Future<List<String>> _addAliases(String thread, List<String> aliases) async {
    final existing = {
      for (final a in await s.q(
        'SELECT alias_norm FROM thread_aliases WHERE thread_id=?',
        [thread],
      ))
        a['alias_norm'] as String,
    };
    final ids = <String>[];
    for (final alias in aliases) {
      final norm = normalizePersonText(alias);
      if (norm.isEmpty || !existing.add(norm)) continue;
      final id = s.newId();
      await s.x(
        'INSERT INTO thread_aliases (id, thread_id, alias, alias_norm, created_utc_ms) VALUES (?, ?, ?, ?, ?)',
        [id, thread, alias, norm, s.now],
      );
      ids.add(id);
    }
    return ids;
  }
}

/// 归档/撤销归档重建所属卡；归档线不会再生成 links 或 check-in。
Future<void> rebuildCardsForThread(Store s, String threadId) async {
  final cards = await s.q(
    'SELECT DISTINCT card_id FROM user_overrides WHERE thread_id=? '
    'UNION SELECT e.card_id FROM thread_event_links l JOIN events e ON e.event_key=l.event_key WHERE l.thread_id=? '
    'UNION SELECT card_id FROM thread_resolution_outputs',
    [threadId, threadId],
  );
  for (final card in cards) {
    if ((await s.q(
      'SELECT 1 FROM cards WHERE id=? AND deleted_utc_ms IS NULL',
      [card['card_id']],
    )).isNotEmpty) {
      await rebuildProjection(s, card['card_id'] as String);
    }
  }
  await recomputeThreads(s, [threadId], correction: true);
}

const threadMetadataCommands = {
  'createThread',
  'acceptSuggestion',
  'acceptInstantHint',
  'editThread',
  'archiveThread',
  'setThreadStatus',
  'answerCheckin',
  'answerStatusChange',
};

Future<void> validateThreadUndo(Store s, Row command) async {
  if (command['kind'] == 'applyCardEdit') {
    final args = jsonDecode(command['args_json'] as String) as Map;
    for (final id in args['newThreadIds'] as List? ?? const []) {
      await validateThreadUndo(s, {
        ...command,
        'kind': 'createThread',
        'args_json': jsonEncode({'threadId': id, 'newThreadId': id}),
      });
    }
    return;
  }
  if (!threadMetadataCommands.contains(command['kind'])) return;
  final args = jsonDecode(command['args_json'] as String) as Map,
      id = args['threadId'];
  if ((await s.q('SELECT 1 FROM threads WHERE id=?', [id])).isEmpty) {
    throw CommandRejected('stale');
  }
  if (args['newThreadId'] != null) {
    final links = await s.q(
      "SELECT 1 FROM user_overrides o JOIN command_log c ON c.id=o.origin_command_id WHERE o.thread_id=? AND o.target_kind='thread_link' "
      'AND o.revoked_utc_ms IS NULL AND c.undone_utc_ms IS NULL AND c.id<>? LIMIT 1',
      [id, command['id']],
    );
    if (links.isNotEmpty) throw CommandRejected('stale');
  }
  // 直接资料/状态逆操作也遵守先撤销后续修改，避免旧值覆盖后来编辑的资料。
  final later = await s.q(
    'SELECT 1 FROM command_log WHERE rowid>(SELECT rowid FROM command_log WHERE id=?) AND undone_utc_ms IS NULL '
    "AND kind IN ('editThread','archiveThread','setThreadStatus','answerCheckin','answerStatusChange') "
    "AND CASE WHEN json_valid(args_json) THEN json_extract(args_json, '\$.threadId') END=? LIMIT 1",
    [command['id'], id],
  );
  if (later.isNotEmpty) throw CommandRejected('stale');
}

/// v1 别名无撤销列，日志保存逆操作；状态只追加 correction。新建的撤销仅归档，开始历史永不删除。
Future<String?> undoThreadCommand(Store s, Row command) async {
  if (command['kind'] == 'applyCardEdit') {
    final args = jsonDecode(command['args_json'] as String) as Map;
    for (final id in args['newThreadIds'] as List? ?? const []) {
      await undoThreadCommand(s, {
        ...command,
        'kind': 'createThread',
        'args_json': jsonEncode({'threadId': id, 'newThreadId': id}),
      });
    }
    return null;
  }
  if (!threadMetadataCommands.contains(command['kind'])) return null;
  final args = jsonDecode(command['args_json'] as String) as Map,
      id = args['threadId'] as String;
  if (args['newThreadId'] != null) {
    await s.x('UPDATE threads SET archived_utc_ms=? WHERE id=?', [s.now, id]);
  } else {
    final old =
        (args['oldFields'] as Map?)?.cast<String, Object?>() ??
        const <String, Object?>{};
    for (final field in const ['title', 'archived_utc_ms', 'remind_exempt']) {
      if (old.containsKey(field)) {
        await s.x('UPDATE threads SET $field=? WHERE id=?', [old[field], id]);
      }
    }
    for (final alias in args['addedAliasIds'] as List? ?? const []) {
      await s.x('DELETE FROM thread_aliases WHERE id=? AND thread_id=?', [
        alias,
        id,
      ]);
    }
    for (final alias
        in (args['removedAliases'] as List? ?? const []).cast<Map>()) {
      await s.x(
        'INSERT INTO thread_aliases (id, thread_id, alias, alias_norm, created_utc_ms) VALUES (?, ?, ?, ?, ?)',
        [
          alias['id'],
          id,
          alias['alias'],
          alias['alias_norm'],
          alias['created_utc_ms'],
        ],
      );
    }
    if (args['oldStatus'] is String) {
      await appendThreadStatus(
        s,
        id,
        args['oldStatus'] as String,
        source: 'user',
        reason: 'correction',
      );
      await s.x('UPDATE threads SET status=? WHERE id=?', [
        args['oldStatus'],
        id,
      ]);
    }
    for (final pending in args['handledPendingIds'] as List? ?? const []) {
      await s.x(
        "UPDATE pending_confirmations SET state='open', resolved_utc_ms=NULL WHERE id=?",
        [pending],
      );
    }
  }
  await rebuildCardsForThread(s, id);
  if (command['kind'] == 'editThread') {
    await enqueueRecentThreadResolutions(s);
  }
  return id;
}
