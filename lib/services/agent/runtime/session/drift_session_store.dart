// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:drift/native.dart' show SqliteException;
import 'package:uuid/uuid.dart';

import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show MessageRole, MessageStatus;
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/todo_item.dart';
import '../../../../features/chat/domain/voice_send_metadata.dart';
import '../contracts/session_store.dart';
import '../contracts/prompt_types.dart';
import 'session_row_codec.dart';
import 'session_display_budget.dart';
import 'session_state_budget.dart';
import '../../../../core/errors/exceptions.dart';

part 'session_history_import.dart';
part 'session_chat_resend.dart';
part 'session_scheduled_deliveries.dart';

/// Stores runtime sessions and their ordered messages in the app database.
class DriftSessionStore implements SessionStore {
  DriftSessionStore(
    this._db, {
    DateTime Function()? clock,
    SessionRowCodec codec = const SessionRowCodec(),
  }) : _clock = clock ?? DateTime.now,
       _codec = codec;

  final AppDatabase _db;

  /// An atomic caller must use this exact connection, not merely its namespace.
  bool ownsDatabase(AppDatabase database) => identical(_db, database);

  final DateTime Function() _clock;
  final SessionRowCodec _codec;
  static const _uuid = Uuid();

  AgentSessionRecord _session(AgentSession row) => AgentSessionRecord(
    id: row.id,
    sessionUuid: row.sessionUuid,
    kind: AgentSessionKind.values.byName(row.kind),
    conversationId: row.conversationId,
    parentSessionId: row.parentSessionId,
    parentRunId: row.parentRunId,
    scheduleJobId: row.scheduleJobId,
    frozenPrompt: row.frozenPromptJson == null
        ? null
        : FrozenPrompt.fromJson(
            (jsonDecode(row.frozenPromptJson!) as Map).cast<String, Object?>(),
          ),
    compressionCount: row.compressionCount,
    counters: SessionNudgeCounters(
      userTurnCount: row.userTurnCount,
      turnsSinceMemory: row.turnsSinceMemory,
      itersSinceSkill: row.itersSinceSkill,
    ),
    todos: row.todoJson == null
        ? const []
        : (jsonDecode(row.todoJson!) as List)
              .map(
                (todo) =>
                    TodoItem.fromJson((todo as Map).cast<String, Object?>()),
              )
              .toList(),
    state: row.stateJson == null
        ? const {}
        : (jsonDecode(row.stateJson!) as Map).cast<String, Object?>(),
    lastModelCallAt: row.lastModelCallAt,
    lastPromptTokens: row.lastPromptTokens,
    activeTurnRunId: row.activeTurnRunId,
    createdAt: row.createdAt,
    updatedAt: row.updatedAt,
  );

  @override
  Future<AgentSessionRecord> openChatSession(int conversationId) async {
    final existing = await getChatSession(conversationId);
    if (existing != null) return existing;
    return _db.transaction(() async {
      final raced = await getChatSession(conversationId);
      if (raced != null) return raced;
      return createSession(
        kind: AgentSessionKind.chat,
        conversationId: conversationId,
      );
    });
  }

  /// The caller commits this hand-off with the visible Messages row on _db.
  Future<void> enqueueScheduledDelivery({
    required int sessionId,
    required int occurrenceId,
    required int messageId,
    required String prompt,
    required String output,
  }) => _sessionWrite('scheduled_delivery', () async {
    await _db
        .into(_db.agentScheduledDeliveries)
        .insert(
          AgentScheduledDeliveriesCompanion.insert(
            sessionId: sessionId,
            occurrenceId: Value(occurrenceId),
            messageId: messageId,
            prompt: prompt,
            output: output,
          ),
          mode: InsertMode.insertOrIgnore,
        );
    AppLogger.instance.event(
      LogEvents.agentConversationHistoryObserved,
      fields: {
        'operationId': LogValue.count(sessionId),
        'phase': LogValue.token('scheduled_delivery_queued'),
        'count': LogValue.count(1),
      },
    );
    await _attachScheduledDeliveries(sessionId, reportWaiting: true);
  });

  @override
  Future<AgentSessionRecord> createSession({
    required AgentSessionKind kind,
    int? conversationId,
    int? parentSessionId,
    int? parentRunId,
    int? scheduleJobId,
  }) async {
    if (kind == AgentSessionKind.chat && conversationId == null) {
      throw ArgumentError.value(conversationId, 'conversationId');
    }
    final now = _clock();
    final id = await _db
        .into(_db.agentSessions)
        .insert(
          AgentSessionsCompanion.insert(
            sessionUuid: _uuid.v4(),
            kind: kind.name,
            conversationId: Value(conversationId),
            parentSessionId: Value(parentSessionId),
            parentRunId: Value(parentRunId),
            scheduleJobId: Value(scheduleJobId),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    return (await getSession(id))!;
  }

  @override
  Future<AgentSessionRecord?> getSession(int sessionId) async {
    final row = await (_db.select(
      _db.agentSessions,
    )..where((s) => s.id.equals(sessionId))).getSingleOrNull();
    return row == null ? null : _session(row);
  }

  @override
  Future<AgentSessionRecord?> getChatSession(int conversationId) async {
    final row =
        await (_db.select(_db.agentSessions)..where(
              (s) =>
                  s.kind.equals('chat') &
                  s.conversationId.equals(conversationId),
            ))
            .getSingleOrNull();
    return row == null ? null : _session(row);
  }

  @override
  Future<AgentSessionRecord?> getSessionByUuid(String sessionUuid) async {
    final row = await (_db.select(
      _db.agentSessions,
    )..where((s) => s.sessionUuid.equals(sessionUuid))).getSingleOrNull();
    return row == null ? null : _session(row);
  }

  @override
  Future<List<SessionMessage>> activeMessages(int sessionId) async =>
      (await (_db.select(_db.agentSessionMessages)
                ..where(
                  (m) => m.sessionId.equals(sessionId) & m.active.equals(true),
                )
                ..orderBy([(m) => OrderingTerm.asc(m.seq)]))
              .get())
          .map(_codec.decode)
          .toList();

  @override
  Future<List<SessionMessage>> messagesForRun(
    int sessionId,
    int turnRunId, {
    bool includeCopies = false,
  }) async =>
      (await (_db.select(_db.agentSessionMessages)
                ..where(
                  (m) =>
                      m.sessionId.equals(sessionId) &
                      m.turnRunId.equals(turnRunId) &
                      (includeCopies
                          ? const Constant(true)
                          : m.copyOfId.isNull()),
                )
                ..orderBy([(m) => OrderingTerm.asc(m.seq)]))
              .get())
          .map(_codec.decode)
          .toList();

  @override
  Stream<List<SessionMessage>> watchRun(int sessionId, int turnRunId) =>
      (_db.select(_db.agentSessionMessages)
            ..where(
              (m) =>
                  m.sessionId.equals(sessionId) &
                  m.turnRunId.equals(turnRunId) &
                  m.copyOfId.isNull(),
            )
            ..orderBy([(m) => OrderingTerm.asc(m.seq)]))
          .watch()
          .map((rows) => rows.map(_codec.decode).toList());

  @override
  Future<List<SessionMessage>> page(
    int sessionId, {
    int? beforeSeq,
    int limit = 200,
  }) async =>
      (await (_db.select(_db.agentSessionMessages)
                ..where(
                  (m) =>
                      m.sessionId.equals(sessionId) &
                      (beforeSeq == null
                          ? const Constant(true)
                          : m.seq.isSmallerThanValue(beforeSeq)),
                )
                ..orderBy([(m) => OrderingTerm.desc(m.seq)])
                ..limit(limit))
              .get())
          .map(_codec.decode)
          .toList();

  @override
  Future<SessionMessage?> lastActive(int sessionId) async {
    final rows = await activeMessages(sessionId);
    return rows.isEmpty ? null : rows.last;
  }

  void _validate(SessionMessageDraft draft) {
    if (draft.role == SessionRole.tool &&
        (draft.toolCallId == null || draft.toolName == null)) {
      throw ArgumentError('Tool rows need a call id and name.');
    }
    if (draft.role != SessionRole.assistant && draft.toolCalls.isNotEmpty) {
      throw ArgumentError('Only assistant rows may call tools.');
    }
    if ((draft.role == SessionRole.notice) !=
        (draft.kind == SessionMessageKind.notice)) {
      throw ArgumentError('Notice role and kind must match.');
    }
  }

  void _reportAppendFailure(Object error, String phase) {
    final code = error is LoggableError
        ? error.errorCode
        : error is SqliteException
        ? AppErrorCode.agentSessionSqlFailed
        : error is ArgumentError
        ? AppErrorCode.agentSessionInvalidWrite
        : AppErrorCode.agentSessionPersistFailed;
    AppLogger.instance.event(
      LogEvents.agentRuntimeSessionWriteFailed,
      releaseVisible: true,
      fields: {
        ...failureReasonFields(error, fallbackCode: code),
        'errorCode': LogValue.errorCode(code),
        if (error is SqliteException) 'reason': LogValue.token('sqlite_error'),
        'phase': LogValue.token(phase),
        if (error is SqliteException)
          'causeType': LogValue.token('sqlite')
        else
          'causeType': LogValue.token(
            error is ArgumentError ? 'validation' : 'storage',
          ),
        'causeCode': LogValue.errorCode(code),
        if (error is SqliteException)
          'sqlResultCode': LogValue.count(error.extendedResultCode),
      },
    );
  }

  Future<T> _sessionWrite<T>(String phase, Future<T> Function() write) async {
    try {
      return await _db.transaction(write);
    } catch (error, stack) {
      _reportAppendFailure(error, phase);
      Error.throwWithStackTrace(SessionPersistenceException(phase), stack);
    }
  }

  Future<List<SessionMessage>> _insert(
    int sessionId,
    List<SessionMessageDraft> drafts,
  ) async {
    final last =
        await (_db.select(_db.agentSessionMessages)
              ..where((m) => m.sessionId.equals(sessionId))
              ..orderBy([(m) => OrderingTerm.desc(m.seq)])
              ..limit(1))
            .getSingleOrNull();
    var seq = last?.seq ?? 0;
    final inserted = <SessionMessage>[];
    for (final draft in drafts) {
      final id = await _db
          .into(_db.agentSessionMessages)
          .insert(_codec.encode(sessionId, ++seq, draft, createdAt: _clock()));
      final row = await (_db.select(
        _db.agentSessionMessages,
      )..where((m) => m.id.equals(id))).getSingle();
      inserted.add(_codec.decode(row));
    }
    return inserted;
  }

  @override
  Future<List<SessionMessage>> append(
    int sessionId,
    List<SessionMessageDraft> drafts, {
    AgentSessionStatePatch Function(List<SessionMessage> inserted)? statePatch,
  }) async {
    try {
      for (final draft in drafts) {
        _validate(draft);
      }
    } catch (error) {
      _reportAppendFailure(error, 'validation');
      rethrow;
    }
    if (drafts.isEmpty) return const [];
    var phase = 'insert';
    var patchFailureReported = false;
    try {
      return await _db.transaction(() async {
        await _attachScheduledDeliveries(sessionId);
        final inserted = await _insert(sessionId, drafts);
        if (statePatch != null) {
          phase = 'state_patch';
          final patch = statePatch(inserted);
          if (patch.counters != null ||
              patch.todos != null ||
              patch.lastModelCallAt != null ||
              patch.lastPromptTokens != null ||
              patch.activeTurnRunId != null ||
              patch.clearActiveTurn ||
              patch.clearModelUsage) {
            throw ArgumentError(
              'Result state patches may only update session state.',
            );
          }
          try {
            await patchSession(sessionId, patch);
          } catch (error) {
            // patchSession owns reporting, including the original SQL cause.
            patchFailureReported = true;
            rethrow;
          }
        }
        phase = 'scheduled_delivery';
        await _attachScheduledDeliveries(sessionId);
        phase = 'session_touch';
        await (_db.update(_db.agentSessions)
              ..where((s) => s.id.equals(sessionId)))
            .write(AgentSessionsCompanion(updatedAt: Value(_clock())));
        return inserted;
      });
    } catch (error, stack) {
      if (!patchFailureReported) _reportAppendFailure(error, phase);
      Error.throwWithStackTrace(
        const SessionPersistenceException('append'),
        stack,
      );
    }
  }

  @override
  Future<SessionMessage> updateRow(
    int messageId, {
    List<SessionContentPart>? content,
    SessionEffect? effect,
    SessionDisplayMetadata? display,
    int? chatMessageId,
  }) => _sessionWrite('update_row', () async {
    await (_db.update(
      _db.agentSessionMessages,
    )..where((m) => m.id.equals(messageId))).write(
      AgentSessionMessagesCompanion(
        contentJson: content == null
            ? const Value.absent()
            : Value(jsonEncode(content.map((p) => p.toJson()).toList())),
        effect: effect == null ? const Value.absent() : Value(effect.name),
        displayJson: display == null
            ? const Value.absent()
            : Value(jsonEncode(boundSessionDisplay(display).toJson())),
        chatMessageId: chatMessageId == null
            ? const Value.absent()
            : Value(chatMessageId),
      ),
    );
    return _codec.decode(
      await (_db.select(
        _db.agentSessionMessages,
      )..where((m) => m.id.equals(messageId))).getSingle(),
    );
  });

  @override
  Future<List<SessionMessage>> compact(
    int sessionId, {
    required List<int> deactivateIds,
    required List<SessionMessageDraft> replacement,
    void Function()? requireCurrent,
    AgentSessionStatePatch Function(List<SessionMessage> inserted)? statePatch,
  }) async {
    for (final draft in replacement) {
      _validate(draft);
    }
    var patchFailureReported = false;
    try {
      return await _db.transaction(() async {
        requireCurrent?.call();
        final active = await activeMessages(sessionId);
        requireCurrent?.call();
        final activeIds = active.map((m) => m.id).toSet();
        if (deactivateIds.length != active.length ||
            deactivateIds.toSet().length != activeIds.length ||
            !activeIds.containsAll(deactivateIds)) {
          throw ArgumentError('Compaction must replace the full active set.');
        }
        await (_db.update(_db.agentSessionMessages)..where(
              (m) => m.sessionId.equals(sessionId) & m.active.equals(true),
            ))
            .write(const AgentSessionMessagesCompanion(active: Value(false)));
        final inserted = await _insert(sessionId, replacement);
        requireCurrent?.call();
        final session = (await getSession(sessionId))!;
        final patch =
            statePatch?.call(List.unmodifiable(inserted)) ??
            const AgentSessionStatePatch();
        if (patch.counters != null ||
            patch.todos != null ||
            patch.lastModelCallAt != null ||
            patch.lastPromptTokens != null ||
            patch.activeTurnRunId != null ||
            patch.clearActiveTurn ||
            patch.clearModelUsage) {
          throw const SessionPersistenceException('compact_state_patch_shape');
        }
        requireCurrent?.call();
        try {
          await patchSession(
            sessionId,
            AgentSessionStatePatch(
              clearModelUsage: true,
              stateUpdates: patch.stateUpdates,
              stateRemovals: patch.stateRemovals,
            ),
          );
        } catch (error) {
          // patchSession owns reporting, including the original SQL cause.
          patchFailureReported = true;
          rethrow;
        }
        await (_db.update(
          _db.agentSessions,
        )..where((s) => s.id.equals(sessionId))).write(
          AgentSessionsCompanion(
            compressionCount: Value(session.compressionCount + 1),
            frozenPromptJson: const Value(null),
            updatedAt: Value(_clock()),
          ),
        );
        requireCurrent?.call();
        return inserted;
      });
    } catch (error, stack) {
      if (error is! SqliteException && error is! SessionStateBudgetException) {
        rethrow;
      }
      if (!patchFailureReported) _reportAppendFailure(error, 'compact');
      Error.throwWithStackTrace(
        const SessionPersistenceException('compact'),
        stack,
      );
    }
  }

  @override
  Future<void> patchSession(int sessionId, AgentSessionStatePatch patch) async {
    try {
      await _db.transaction(() async {
        await _patchSession(sessionId, patch);
        if (patch.clearActiveTurn) await _attachScheduledDeliveries(sessionId);
      });
    } catch (error, stack) {
      _reportAppendFailure(error, 'state_patch');
      if (error is SessionStateBudgetException) rethrow;
      Error.throwWithStackTrace(
        const SessionPersistenceException('state_patch'),
        stack,
      );
    }
  }

  Future<void> _patchSession(
    int sessionId,
    AgentSessionStatePatch patch,
  ) async {
    final prior = await (_db.select(
      _db.agentSessions,
    )..where((s) => s.id.equals(sessionId))).getSingle();
    final state =
        (prior.stateJson == null
              ? <String, Object?>{}
              : (jsonDecode(prior.stateJson!) as Map).cast<String, Object?>())
          ..removeWhere(
            (key, _) =>
                patch.stateRemovals.contains(key) ||
                (patch.clearModelUsage &&
                    (key == 'lastModelSeq' || key == 'lastModelKey')),
          )
          ..addAll(patch.stateUpdates);
    final encodedState = jsonEncode(state);
    if (utf8.encode(encodedState).length > agentSessionStateMaxBytes) {
      throw SessionStateBudgetException();
    }
    await (_db.update(
      _db.agentSessions,
    )..where((s) => s.id.equals(sessionId))).write(
      AgentSessionsCompanion(
        userTurnCount: Value(
          patch.counters?.userTurnCount ?? prior.userTurnCount,
        ),
        turnsSinceMemory: Value(
          patch.counters?.turnsSinceMemory ?? prior.turnsSinceMemory,
        ),
        itersSinceSkill: Value(
          patch.counters?.itersSinceSkill ?? prior.itersSinceSkill,
        ),
        todoJson: patch.todos == null
            ? const Value.absent()
            : Value(jsonEncode(patch.todos!.map((t) => t.toJson()).toList())),
        stateJson: Value(encodedState),
        lastModelCallAt: patch.clearModelUsage
            ? const Value(null)
            : patch.lastModelCallAt == null
            ? const Value.absent()
            : Value(patch.lastModelCallAt),
        lastPromptTokens: patch.clearModelUsage
            ? const Value(null)
            : patch.lastPromptTokens == null
            ? const Value.absent()
            : Value(patch.lastPromptTokens),
        activeTurnRunId: patch.clearActiveTurn
            ? const Value(null)
            : patch.activeTurnRunId == null
            ? const Value.absent()
            : Value(patch.activeTurnRunId),
        updatedAt: Value(_clock()),
      ),
    );
  }

  @override
  Future<void> freezePrompt(int sessionId, FrozenPrompt prompt) =>
      _sessionWrite('freeze_prompt', () async {
        await (_db.update(
          _db.agentSessions,
        )..where((s) => s.id.equals(sessionId))).write(
          AgentSessionsCompanion(
            frozenPromptJson: Value(jsonEncode(prompt.toJson())),
            updatedAt: Value(_clock()),
          ),
        );
      });

  @override
  Future<void> clearFrozenPrompt(int sessionId) =>
      _sessionWrite('clear_frozen_prompt', () async {
        await (_db.update(
          _db.agentSessions,
        )..where((s) => s.id.equals(sessionId))).write(
          AgentSessionsCompanion(
            frozenPromptJson: const Value(null),
            updatedAt: Value(_clock()),
          ),
        );
      });

  @override
  Future<int> rewindAfter(int sessionId, int afterSeq) => _db.transaction(
    () async {
      final changed =
          await (_db.update(_db.agentSessionMessages)..where(
                (m) =>
                    m.sessionId.equals(sessionId) &
                    m.active.equals(true) &
                    m.seq.isBiggerThanValue(afterSeq),
              ))
              .write(const AgentSessionMessagesCompanion(active: Value(false)));
      await patchSession(
        sessionId,
        const AgentSessionStatePatch(clearModelUsage: true),
      );
      await clearFrozenPrompt(sessionId);
      return changed;
    },
  );

  @override
  Future<void> deleteForConversation(int conversationId) async {
    await (_db.delete(
      _db.agentSessions,
    )..where((s) => s.conversationId.equals(conversationId))).go();
  }

  @override
  Future<int> purgeEphemeralSessions({required Duration olderThan}) =>
      (_db.delete(_db.agentSessions)..where(
            (s) =>
                s.kind.equals('review') &
                s.updatedAt.isSmallerThanValue(_clock().subtract(olderThan)),
          ))
          .go();

  @override
  Future<int> importChatHistory(
    int sessionId,
    int conversationId, {
    int? beforeMessageId,
  }) => _sessionWrite(
    'history_import',
    () => _importChatHistory(
      sessionId,
      conversationId,
      beforeMessageId: beforeMessageId,
    ),
  );
}
