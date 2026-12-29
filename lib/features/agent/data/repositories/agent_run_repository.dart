// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/storage/owned_file_lock.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../services/sync/sync_queue_manager.dart';
import '../../domain/agent_external_action_draft.dart';
import '../../../connectors/data/google/google_connector_calendar_write_client.dart'
    show CalendarPreDispatchRefusal;
import '../../domain/agent_permission.dart';
import '../../domain/agent_private_context.dart';
import '../../domain/agent_run_usage.dart';
import '../../domain/runtime/runtime_run_visibility.dart';
import 'agent_pause_repository.dart';

part 'agent_run_source_sanitizer.dart';
part 'agent_run_execution_lease.dart';
part 'agent_run_calendar_action_transition.dart';

/// Reusable per-conversation runs that back normal-chat tool calls.
const chatAgentRunType = 'chat';

final agentRunRepositoryProvider = Provider<AgentRunRepository>((ref) {
  return AgentRunRepository(
    ref.watch(databaseProvider),
    ref.watch(syncQueueManagerProvider),
  );
});

/// Persists agent runs, steps, sources, and their sanitized metadata.
class AgentRunRepository {
  AgentRunRepository(this._db, [this._syncQueueManager]);

  /// Isolates tests from the host application data directory.
  @visibleForTesting
  static Directory? executionLeaseDirectoryForTesting;

  final AppDatabase _db;

  /// An atomic caller must use this exact connection, not merely its namespace.
  bool ownsDatabase(AppDatabase database) => identical(_db, database);

  final SyncQueueManager? _syncQueueManager;
  final _uuid = const Uuid();
  final _startupReconciliation = Completer<void>();

  /// Startup must settle old costs and orphan runs before a saved call wakes.
  Future<void> get startupReconciliationComplete =>
      _startupReconciliation.future;

  late final AgentPauseRepository pauses = AgentPauseRepository(_db);

  LocalDataIdentity get localDataIdentity => _db.localDataIdentity;

  Future<AgentRun> createRun({
    required String query,
    required String title,
    int? parentRunId,
    int? conversationId,
    int? assistantMessageId,
    String runType = 'research',
    Map<String, dynamic>? metadata,
    String? executionSyncId,
  }) async {
    final now = DateTime.now();
    final syncId = executionSyncId ?? _uuid.v4();
    final id = await _db
        .into(_db.agentRuns)
        .insert(
          AgentRunsCompanion.insert(
            title: title,
            query: query,
            status: AgentRunStatus.queued,
            parentRunId: Value(parentRunId),
            conversationId: Value(conversationId),
            assistantMessageId: Value(assistantMessageId),
            runType: Value(runType),
            metadata: Value(metadata == null ? null : jsonEncode(metadata)),
            createdAt: Value(now),
            updatedAt: Value(now),
            syncId: Value(syncId),
          ),
        );
    return getRun(id);
  }

  /// Tagged runs recover old interrupted attempts even when their job link
  /// was never written. Ordering preserves the earliest rollback base.
  Future<List<int>> learningRunIds(String jobUuid) async {
    final rows = await _db
        .customSelect(
          "SELECT id FROM agent_runs WHERE "
          r"CASE WHEN json_valid(metadata) THEN json_extract(metadata, '$.learningJobUuid') END = ? "
          "AND run_type IN ('agent_v2_review', 'agent_v2_refine', 'agent_v2_curator') ORDER BY id",
          variables: [Variable<String>(jobUuid)],
          readsFrom: {_db.agentRuns},
        )
        .get();
    return [for (final row in rows) row.read<int>('id')];
  }

  Future<AgentRun> getRun(int id) async {
    return (_db.select(
      _db.agentRuns,
    )..where((t) => t.id.equals(id))).getSingle();
  }

  Future<AgentRun?> getRunBySyncId(String syncId) {
    return (_db.select(_db.agentRuns)
          ..where((t) => t.syncId.equals(syncId) & t.isDeleted.equals(false)))
        .getSingleOrNull();
  }

  /// Batched [getRunBySyncId]: returns the non-deleted runs for the given
  /// syncIds keyed by syncId. Missing ids are simply absent from the map.
  Future<Map<String, AgentRun>> getRunsBySyncIds(
    Iterable<String> syncIds,
  ) async {
    final ids = syncIds.toSet();
    if (ids.isEmpty) return const {};
    final rows = await (_db.select(
      _db.agentRuns,
    )..where((t) => t.syncId.isIn(ids) & t.isDeleted.equals(false))).get();
    return {
      for (final run in rows)
        if (run.syncId != null) run.syncId!: run,
    };
  }

  Future<List<AgentRun>> getActiveRuns() {
    return (_db.select(_db.agentRuns)
          ..where(
            (t) =>
                t.isDeleted.equals(false) &
                // Reusable chat-tier runs stay 'queued' for the life of the
                // conversation and are not agentic work; exclude them so
                // startup reconciliation never marks them failed/interrupted.
                t.runType.equals('chat').not() &
                t.status.isInValues([
                  AgentRunStatus.queued,
                  AgentRunStatus.running,
                ]),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .get();
  }

  /// Runs with durable generation IDs that still need ledger settlement.
  ///
  /// Includes terminal and soft-deleted runs because their billed generations
  /// remain ledger obligations after run lifecycle cleanup.
  Future<List<AgentRun>> listRunsWithPendingCosts() async {
    // SQLite filters the private JSON before transferring/decoding any run.
    // Malformed historical metadata cannot turn a recovery wake into an error.
    final runs =
        await (_db.select(_db.agentRuns)..where(
              (table) => const CustomExpression<bool>(
                "CASE WHEN json_valid(metadata) THEN "
                r"json_array_length(metadata, '$.agentPendingCostSettlements') "
                "ELSE 0 END > 0",
              ),
            ))
            .get();
    return runs
        .where(
          (run) => AgentPendingCostSettlement.fromMetadata(
            decodeMetadata(run.metadata),
          ).isNotEmpty,
        )
        .toList(growable: false);
  }

  /// Watches non-chat runs that are still queued or running, newest first.
  Stream<List<AgentRun>> watchActiveRuns() {
    return (_db.select(_db.agentRuns)
          ..where(
            (t) =>
                t.isDeleted.equals(false) &
                t.runType.equals('chat').not() &
                t.status.isInValues([
                  AgentRunStatus.queued,
                  AgentRunStatus.running,
                ]),
          )
          ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]))
        .watch();
  }

  /// Watches the newest qualifying runs, applying the cap after visibility.
  Stream<List<AgentRun>> watchRecentRuns({int limit = 50}) {
    final runs = _db.agentRuns;
    final steps = _db.agentRunSteps;
    // Observe steps in the same query: unfinished v2 turns become visible as
    // soon as a step arrives, without waiting for a run metadata update.
    final stepCount = steps.id.count();
    final query =
        _db.select(runs).join([
            leftOuterJoin(
              steps,
              steps.runId.equalsExp(runs.id),
              useColumns: false,
            ),
          ])
          ..addColumns([stepCount])
          ..where(
            runs.isDeleted.equals(false) & runs.runType.equals('chat').not(),
          )
          ..groupBy([runs.id])
          ..orderBy([
            OrderingTerm.desc(runs.updatedAt),
            OrderingTerm.desc(runs.id),
          ]);
    return query.watch().map((rows) {
      return rows
          .where((row) {
            final run = row.readTable(runs);
            return switch (runtimeV2InboxVisibility(
              runType: run.runType,
              status: run.status.name,
              metadata: decodeMetadata(run.metadata),
            )) {
              RuntimeV2RunVisibility.hidden => false,
              RuntimeV2RunVisibility.shown => true,
              RuntimeV2RunVisibility.shownWhenStepsExist =>
                (row.read(stepCount) ?? 0) > 0,
            };
          })
          .take(limit)
          .map((row) => row.readTable(runs))
          .toList(growable: false);
    });
  }

  Stream<AgentRun?> watchRunBySyncId(String syncId) {
    return (_db.select(_db.agentRuns)
          ..where((t) => t.syncId.equals(syncId) & t.isDeleted.equals(false)))
        .watchSingleOrNull();
  }

  Stream<AgentRun?> watchRun(int id) {
    return (_db.select(_db.agentRuns)
          ..where((t) => t.id.equals(id) & t.isDeleted.equals(false)))
        .watchSingleOrNull();
  }

  Stream<List<AgentRun>> watchConversationRuns(int conversationId) {
    return (_db.select(_db.agentRuns)
          ..where(
            (t) =>
                t.conversationId.equals(conversationId) &
                t.isDeleted.equals(false),
          )
          ..orderBy([(t) => OrderingTerm.desc(t.createdAt)]))
        .watch();
  }

  /// Watches one parent's active delegated children without loading history.
  Stream<List<AgentRun>> watchActiveDelegatedRuns({
    required int parentRunId,
    required int conversationId,
  }) =>
      (_db.select(_db.agentRuns)
            ..where(
              (t) =>
                  t.parentRunId.equals(parentRunId) &
                  t.conversationId.equals(conversationId) &
                  t.runType.equals('agent_v2_child') &
                  t.isDeleted.equals(false) &
                  (t.status.equalsValue(AgentRunStatus.running) |
                      t.status.equalsValue(AgentRunStatus.queued)),
            )
            ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
          .watch();

  Future<void> updateRun({
    required int id,
    AgentRunStatus? status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    int? assistantMessageId,
    Map<String, dynamic>? metadata,
    bool clearProgressLabel = false,
    bool markCompletedAt = false,
  }) => _db.transaction(() async {
    final current = await getRun(id);
    if (current.status == AgentRunStatus.cancelled &&
        decodeMetadata(current.metadata)[AgentRunLifecycle.statusReason] ==
            AgentRunLifecycle.permissionWaitExpired) {
      return;
    }
    if (status != null && _isTerminalRunStatus(status)) {
      metadata = Map<String, dynamic>.of(
        metadata ?? decodeMetadata(current.metadata),
      )..remove('agentEgressApprovalPreview');
    }
    final encodedMetadata = metadata == null
        ? null
        : jsonEncode(await _preserveProtectedMetadata(id, metadata!));
    await (_db.update(_db.agentRuns)..where((t) => t.id.equals(id))).write(
      AgentRunsCompanion(
        status: status == null ? const Value.absent() : Value(status),
        progressLabel: clearProgressLabel
            ? const Value(null)
            : progressLabel == null
            ? const Value.absent()
            : Value(progressLabel),
        resultMarkdown: resultMarkdown == null
            ? const Value.absent()
            : Value(resultMarkdown),
        errorMessage: errorMessage == null
            ? const Value.absent()
            : Value(errorMessage),
        assistantMessageId: assistantMessageId == null
            ? const Value.absent()
            : Value(assistantMessageId),
        metadata: metadata == null
            ? const Value.absent()
            : Value(encodedMetadata),
        completedAt: markCompletedAt
            ? Value(DateTime.now())
            : const Value.absent(),
        updatedAt: Value(DateTime.now()),
      ),
    );
  });
  Future<bool> markRunTerminalIfActive({
    required int id,
    required AgentRunStatus status,
    String? progressLabel,
    String? resultMarkdown,
    String? errorMessage,
    Map<String, dynamic>? metadataPatch,
    bool clearProgressLabel = true,
  }) {
    return _db.transaction(() async {
      final run = await getRun(id);
      if (_isTerminalRunStatus(run.status)) {
        await pauses.delete(id);
        return false;
      }
      final metadata = decodeMetadata(run.metadata);
      if (metadataPatch != null) {
        metadata.addAll(metadataPatch);
      }
      metadata.remove('agentEgressApprovalPreview');
      _copyProtectedMetadata(from: decodeMetadata(run.metadata), to: metadata);
      final nextRevision = run.localRevision + 1;
      await (_db.update(_db.agentRuns)..where((t) => t.id.equals(id))).write(
        AgentRunsCompanion(
          status: Value(status),
          progressLabel: clearProgressLabel
              ? const Value(null)
              : progressLabel == null
              ? const Value.absent()
              : Value(progressLabel),
          resultMarkdown: resultMarkdown == null
              ? const Value.absent()
              : Value(resultMarkdown),
          errorMessage: errorMessage == null
              ? const Value.absent()
              : Value(errorMessage),
          metadata: metadata.isEmpty
              ? const Value.absent()
              : Value(jsonEncode(metadata)),
          completedAt: Value(DateTime.now()),
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
          localRevision: Value(nextRevision),
        ),
      );
      // Legacy rows get sync IDs during backfill. Finalization cannot depend
      // on one because the pendingSync row is enqueued later.
      final syncId = run.syncId;
      if (syncId != null) {
        await _syncQueueManager?.enqueueAgentRun(
          runId: run.id,
          syncId: syncId,
          operation: run.localRevision >= 1
              ? SyncOperation.update
              : SyncOperation.create,
        );
      }
      return true;
    });
  }

  /// Cancels a due permission wait in the same transaction as its last read.
  /// Legacy requests use their saved start. Unreadable metadata fails closed
  /// unless [expireOnMalformedMetadata] is false to allow repair.
  Future<bool> expirePermissionWaitIfActive({
    required int id,
    DateTime Function()? clock,
    AgentPermissionRequest? waitingRequest,
    bool Function()? canWrite,
    bool expireOnMalformedMetadata = true,
  }) => _db.transaction(() async {
    final run = await getRun(id);
    if (canWrite?.call() == false || _isTerminalRunStatus(run.status)) {
      return false;
    }
    final decoded = decodeMetadataWithValidity(run.metadata);
    if (decoded.isMalformed && !expireOnMalformedMetadata) return false;
    final state = AgentPermissionState.fromRunMetadata(decoded.metadata);
    final now = (clock ?? DateTime.now)();
    final raw = decoded.metadata[agentPermissionsMetadataKey];
    final rawPending = raw is Map ? raw['pending'] : null;
    final invalidRequest =
        rawPending is List &&
        rawPending.any(
          (item) => AgentPermissionRequest.tryFromJson(item) == null,
        );
    final observed = state.pendingRequests.map((r) => r.observe(now)).toList();
    final liveRequest =
        observed
            .where((r) => r.requestKey == waitingRequest?.requestKey)
            .firstOrNull ??
        waitingRequest?.observe(now);
    if ((decoded.isMalformed && expireOnMalformedMetadata) ||
        invalidRequest ||
        (liveRequest?.isExpired(now) ?? false) ||
        observed.any((request) => request.isExpired(now))) {
      // getActiveRuns() hides chat-tier runs, so an id-addressed expiry adds
      // the run it was asked about: family membership must not depend on it.
      final active = [...await getActiveRuns()];
      if (!active.any((item) => item.id == run.id)) active.add(run);
      var root = run;
      final ancestors = <int>{root.id};
      while (root.parentRunId != null && ancestors.add(root.parentRunId!)) {
        final parent = active
            .where((item) => item.id == root.parentRunId)
            .firstOrNull;
        if (parent == null) break;
        root = parent;
      }
      final family = <int>{root.id};
      var grew = true;
      while (grew) {
        final before = family.length;
        for (final member in active) {
          if (family.contains(member.parentRunId)) family.add(member.id);
        }
        grew = before != family.length;
      }
      var expired = false;
      for (final member in active.where((item) => family.contains(item.id))) {
        if (canWrite?.call() == false) return expired;
        final permissions = AgentPermissionState.fromRunMetadata(
          decodeMetadata(member.metadata),
        ).toJson()..['pending'] = <Object>[];
        final changed = await markRunTerminalIfActive(
          id: member.id,
          status: AgentRunStatus.cancelled,
          metadataPatch: {
            AgentRunLifecycle.statusReason:
                AgentRunLifecycle.permissionWaitExpired,
            AgentRunLifecycle.recoverable: false,
            agentPermissionsMetadataKey: permissions,
          },
        );
        if (member.id == id) expired = changed;
        if (changed) {
          for (final step in await getSteps(member.id)) {
            await updateStepIfActive(
              id: step.id,
              status: AgentRunStepStatus.skipped,
              markCompleted: true,
            );
          }
        }
      }
      return expired;
    }
    final pending = AgentPermissionRequest.reobservePersisted(rawPending, now);
    if (pending != null && canWrite?.call() != false) {
      await updateActiveRunMetadata(
        id: id,
        update: (metadata) {
          if (canWrite?.call() == false) return null;
          metadata[agentPermissionsMetadataKey] = {
            ...raw as Map,
            'pending': pending,
          };
          return metadata;
        },
      );
    }
    return false;
  });

  /// Checks persisted waits before restart reconciliation or foreground work.
  Future<int> expireActivePermissionWaits({DateTime Function()? clock}) async {
    var count = 0;
    for (final run in await getActiveRuns()) {
      if (await expirePermissionWaitIfActive(id: run.id, clock: clock)) count++;
    }
    return count;
  }

  Future<int> reconcileInterruptedActiveRuns({
    required String safeMessage,
    DateTime Function()? clock,
  }) async {
    final count = await pauses.reconcileInterruptedActiveRuns(
      this,
      safeMessage: safeMessage,
      clock: clock,
    );
    if (!_startupReconciliation.isCompleted) _startupReconciliation.complete();
    return count;
  }

  Future<AgentRun> updateMetadata({
    required int id,
    required Map<String, dynamic> Function(Map<String, dynamic> metadata)
    update,
  }) {
    return _db.transaction(() async {
      final run = await getRun(id);
      final current = decodeMetadata(run.metadata);
      final next = update(Map<String, dynamic>.from(current));
      // Cost settlement may still write audit metadata after expiry; old
      // callbacks cannot change the terminal reason or restore approvals.
      if (current[AgentRunLifecycle.statusReason] ==
          AgentRunLifecycle.permissionWaitExpired) {
        next[AgentRunLifecycle.statusReason] =
            current[AgentRunLifecycle.statusReason];
        next[agentPermissionsMetadataKey] =
            current[agentPermissionsMetadataKey];
        next[AgentRunLifecycle.recoverable] = false;
        next.remove(AgentRunLifecycle.safeMessage);
      }
      await (_db.update(_db.agentRuns)..where((t) => t.id.equals(id))).write(
        AgentRunsCompanion(
          metadata: Value(jsonEncode(next)),
          updatedAt: Value(DateTime.now()),
        ),
      );
      return getRun(id);
    });
  }

  Future<AgentRunMetadataMutationResult> updateActiveRunMetadata({
    required int id,
    required Map<String, dynamic>? Function(Map<String, dynamic> metadata)
    update,
  }) {
    return updateActiveRunMetadataWithValidity(
      id: id,
      update: (decoded) => update(decoded.metadata),
    );
  }

  /// Serializes decisions with expiry while preserving the metadata write seam.
  Future<AgentRunMetadataMutationResult>
  updateActivePermissionMetadataWithValidity({
    required int id,
    required DateTime Function() permissionClock,
    int? expectedParentRunId,
    bool Function()? canWrite,
    required Map<String, dynamic>? Function(
      ({Map<String, dynamic> metadata, bool isMalformed}) decoded,
    )
    update,
  }) => _db.transaction(() async {
    final run = await getRun(id);
    if (run.isDeleted ||
        canWrite?.call() == false ||
        (expectedParentRunId != null &&
            (run.runType != 'agent_v2_child' ||
                run.parentRunId != expectedParentRunId))) {
      return AgentRunMetadataMutationResult(run: run, applied: false);
    }
    if (run.runType == 'agent_v2_child') {
      final parentId = run.parentRunId;
      final parent = parentId == null
          ? null
          : await (_db.select(_db.agentRuns)..where(
                  (t) => t.id.equals(parentId) & t.isDeleted.equals(false),
                ))
                .getSingleOrNull();
      if (parent == null ||
          parent.runType != 'agent_v2' ||
          parent.conversationId != run.conversationId ||
          decodeMetadataWithValidity(parent.metadata).isMalformed ||
          _isTerminalRunStatus(parent.status) ||
          parent.progressLabel == AgentRunLifecycle.cancelling ||
          decodeMetadata(parent.metadata)[AgentRunLifecycle.statusReason] ==
              AgentRunLifecycle.cancelling) {
        return AgentRunMetadataMutationResult(run: run, applied: false);
      }
    }
    await expirePermissionWaitIfActive(
      id: id,
      clock: permissionClock,
      canWrite: canWrite,
      expireOnMalformedMetadata: false,
    );
    return updateActiveRunMetadataWithValidity(
      id: id,
      update: (decoded) => canWrite?.call() == false ? null : update(decoded),
    );
  });

  Future<AgentRunMetadataMutationResult> updateActiveRunMetadataWithValidity({
    required int id,
    required Map<String, dynamic>? Function(
      ({Map<String, dynamic> metadata, bool isMalformed}) decoded,
    )
    update,
  }) {
    return _db.transaction(() async {
      final run = await getRun(id);
      if (_isTerminalRunStatus(run.status)) {
        return AgentRunMetadataMutationResult(run: run, applied: false);
      }
      final current = decodeMetadataWithValidity(run.metadata);
      final next = update((
        metadata: Map<String, dynamic>.from(current.metadata),
        isMalformed: current.isMalformed,
      ));
      if (next == null) {
        return AgentRunMetadataMutationResult(run: run, applied: false);
      }
      await (_db.update(_db.agentRuns)..where((t) => t.id.equals(id))).write(
        AgentRunsCompanion(
          metadata: Value(jsonEncode(next)),
          updatedAt: Value(DateTime.now()),
        ),
      );
      return AgentRunMetadataMutationResult(
        run: await getRun(id),
        applied: true,
      );
    });
  }

  Future<AgentRun> updatePermissionState({
    required int id,
    required AgentPermissionState permissionState,
  }) {
    return updateMetadata(
      id: id,
      update: (metadata) {
        metadata[agentPermissionsMetadataKey] = permissionState.toJson();
        return metadata;
      },
    );
  }

  /// Adds private inputs atomically without changing permissions or terminal runs.
  Future<AgentRun> recordPrivateContextTaint({
    required int id,
    required Set<AgentPrivateContextSource> sources,
    required int sinceStepIndex,
  }) async {
    final mutation = await updateActiveRunMetadataWithValidity(
      id: id,
      update: (decoded) {
        // Repairing corrupt outer JSON would silently reset fail-closed
        // permissions. Leave it intact: readers already treat it as tainted.
        if (decoded.isMalformed || sources.isEmpty) return null;
        final state = AgentPrivateContextState.fromRunMetadata(
          decoded.metadata,
        ).merge(sources, sinceStepIndex: sinceStepIndex);
        decoded.metadata[agentPrivateContextMetadataKey] = state.toJson();
        return decoded.metadata;
      },
    );
    return mutation.run;
  }

  Future<AgentExternalActionDraft> createExternalActionDraft({
    required int runId,
    required String provider,
    required AgentExternalActionType actionType,
    required String targetSummary,
    required AgentExternalActionRiskLevel riskLevel,
    required String sanitizedPayloadSummary,
    required DateTime expiresAt,
    Map<String, dynamic> context = const <String, dynamic>{},
    String? operationBindingHash,
    DateTime? now,
  }) async {
    final createdAt = (now ?? DateTime.now()).toUtc();
    final draft = AgentExternalActionDraft.create(
      id: _uuid.v4(),
      confirmationToken: _uuid.v4(),
      provider: provider,
      actionType: actionType,
      targetSummary: targetSummary,
      riskLevel: riskLevel,
      sanitizedPayloadSummary: sanitizedPayloadSummary,
      createdAt: createdAt,
      expiresAt: expiresAt,
      context: context,
      operationBindingHash: operationBindingHash,
      operationBindingVersion: operationBindingHash == null
          ? null
          : agentExternalActionOperationBindingVersion,
    );
    await updateMetadata(
      id: runId,
      update: (metadata) {
        final state = AgentExternalActionDraftState.fromRunMetadata(
          metadata,
        ).expireStale(createdAt);
        metadata[agentExternalActionDraftsMetadataKey] = state
            .upsert(draft)
            .toJson();
        return metadata;
      },
    );
    return draft;
  }

  Future<List<AgentExternalActionDraft>> listExternalActionDrafts({
    required int runId,
    DateTime? now,
  }) async {
    final run = await getRun(runId);
    final state = AgentExternalActionDraftState.fromRunMetadata(
      decodeMetadata(run.metadata),
    );
    return state.expireStale(now ?? DateTime.now()).drafts;
  }

  Future<AgentExternalActionDraftMutationResult> confirmExternalActionDraft({
    required int runId,
    required String draftId,
    required String confirmationToken,
    DateTime? now,
  }) {
    return _mutateExternalActionDraft(
      runId: runId,
      draftId: draftId,
      now: now,
      mutate: (draft, timestamp) {
        if (draft.confirmationToken !=
            sanitizeAgentExternalActionIdentifier(confirmationToken)) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.tokenMismatch,
            draft: draft,
          );
        }
        final effective = draft.effectiveAt(timestamp);
        if (effective.status == AgentExternalActionDraftStatus.expired) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.expired,
            draft: effective,
          );
        }
        if (effective.status != AgentExternalActionDraftStatus.pending) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.invalidStatus,
            draft: effective,
          );
        }
        return AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: effective.copyWith(
            status: AgentExternalActionDraftStatus.confirmed,
            decidedAt: timestamp,
          ),
          applied: true,
        );
      },
    );
  }

  Future<AgentExternalActionDraftMutationResult> rejectExternalActionDraft({
    required int runId,
    required String draftId,
    DateTime? now,
  }) {
    return _mutateExternalActionDraft(
      runId: runId,
      draftId: draftId,
      now: now,
      mutate: (draft, timestamp) {
        final effective = draft.effectiveAt(timestamp);
        if (effective.status == AgentExternalActionDraftStatus.expired) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.expired,
            draft: effective,
          );
        }
        if (effective.status != AgentExternalActionDraftStatus.pending) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.invalidStatus,
            draft: effective,
          );
        }
        return AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: effective.copyWith(
            status: AgentExternalActionDraftStatus.rejected,
            decidedAt: timestamp,
          ),
          applied: true,
        );
      },
    );
  }

  Future<AgentExternalActionDraftMutationResult> expireExternalActionDraft({
    required int runId,
    required String draftId,
    DateTime? now,
  }) {
    return _mutateExternalActionDraft(
      runId: runId,
      draftId: draftId,
      now: now,
      mutate: (draft, timestamp) {
        if (!draft.canExpire) {
          return AgentExternalActionDraftMutation(
            status: AgentExternalActionDraftMutationStatus.invalidStatus,
            draft: draft,
          );
        }
        return AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: draft.copyWith(
            status: AgentExternalActionDraftStatus.expired,
            decidedAt: draft.decidedAt ?? timestamp,
          ),
          applied: true,
        );
      },
    );
  }

  Future<AgentExternalActionDraftMutationResult>
  markExternalActionDraftExecuting({
    required int runId,
    required String draftId,
    required String confirmationToken,
    required AgentExternalActionType actionType,
    required String provider,
    String? requiredOperationBindingHash,
    DateTime? now,
  }) {
    return _mutateExternalActionDraft(
      runId: runId,
      draftId: draftId,
      now: now,
      mutate: (draft, timestamp) {
        final guard = AgentExternalActionDraftGuardResult.evaluate(
          draft: draft,
          confirmationToken: confirmationToken,
          provider: provider,
          actionType: actionType,
          now: timestamp,
          requiredOperationBindingHash: requiredOperationBindingHash,
        );
        final effectiveDraft = guard.draft ?? draft;
        if (!guard.allowed) {
          return AgentExternalActionDraftMutation(
            status: _mutationStatusForGuard(guard.status),
            draft: effectiveDraft,
          );
        }
        return AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: effectiveDraft.copyWith(
            status: AgentExternalActionDraftStatus.executing,
            executionStartedAt:
                effectiveDraft.executionStartedAt != null &&
                    !timestamp.isAfter(effectiveDraft.executionStartedAt!)
                ? effectiveDraft.executionStartedAt!.add(
                    const Duration(microseconds: 1),
                  )
                : timestamp,
          ),
          applied: true,
        );
      },
    );
  }

  Future<AgentExternalActionDraftMutationResult>
  markExternalActionDraftExecuted({
    required int runId,
    required String draftId,
    required String confirmationToken,
    required AgentExternalActionType actionType,
    required String provider,
    String? requiredOperationBindingHash,
    DateTime? now,
  }) {
    return _mutateExternalActionDraft(
      runId: runId,
      draftId: draftId,
      now: now,
      mutate: (draft, timestamp) {
        final guard = AgentExternalActionDraftGuardResult.evaluate(
          draft: draft,
          confirmationToken: confirmationToken,
          provider: provider,
          actionType: actionType,
          now: timestamp,
          requiredOperationBindingHash: requiredOperationBindingHash,
        );
        final effectiveDraft = guard.draft ?? draft;
        if (guard.status !=
            AgentExternalActionDraftGuardStatus.alreadyExecuting) {
          return AgentExternalActionDraftMutation(
            status: _mutationStatusForGuard(guard.status),
            draft: effectiveDraft,
          );
        }
        return AgentExternalActionDraftMutation(
          status: AgentExternalActionDraftMutationStatus.applied,
          draft: effectiveDraft.copyWith(
            status: AgentExternalActionDraftStatus.executed,
            executedAt: timestamp,
          ),
          applied: true,
        );
      },
    );
  }

  Future<AgentExternalActionDraftGuardResult>
  lookupConfirmedExternalActionDraft({
    required int runId,
    required String draftId,
    required String confirmationToken,
    required AgentExternalActionType actionType,
    required String provider,
    String? requiredOperationBindingHash,
    DateTime? now,
  }) async {
    final run = await getRun(runId);
    final state = AgentExternalActionDraftState.fromRunMetadata(
      decodeMetadata(run.metadata),
    );
    return AgentExternalActionDraftGuardResult.evaluate(
      draft: state.draftById(draftId),
      confirmationToken: confirmationToken,
      provider: provider,
      actionType: actionType,
      now: now ?? DateTime.now(),
      requiredOperationBindingHash: requiredOperationBindingHash,
    );
  }

  Future<AgentRunStep> createStep({
    required int runId,
    required int stepIndex,
    required String title,
    String? detail,
    String? capability,
    AgentRunStepStatus status = AgentRunStepStatus.queued,
    Map<String, dynamic>? input,
    Map<String, dynamic>? output,
    String? errorMessage,
  }) async {
    final now = DateTime.now();
    final id = await _db
        .into(_db.agentRunSteps)
        .insert(
          AgentRunStepsCompanion.insert(
            runId: runId,
            stepIndex: stepIndex,
            title: title,
            status: status,
            detail: Value(detail),
            capability: Value(capability),
            inputJson: Value(input == null ? null : jsonEncode(input)),
            outputJson: Value(output == null ? null : jsonEncode(output)),
            errorMessage: Value(errorMessage),
            startedAt: status == AgentRunStepStatus.running
                ? Value(now)
                : const Value.absent(),
            createdAt: Value(now),
            updatedAt: Value(now),
          ),
        );
    return (_db.select(
      _db.agentRunSteps,
    )..where((t) => t.id.equals(id))).getSingle();
  }

  Future<void> updateStep({
    required int id,
    AgentRunStepStatus? status,
    String? detail,
    Map<String, dynamic>? output,
    String? errorMessage,
    bool markStarted = false,
    bool markCompleted = false,
  }) async {
    await (_db.update(_db.agentRunSteps)..where((t) => t.id.equals(id))).write(
      AgentRunStepsCompanion(
        status: status == null ? const Value.absent() : Value(status),
        detail: detail == null ? const Value.absent() : Value(detail),
        outputJson: output == null
            ? const Value.absent()
            : Value(jsonEncode(output)),
        errorMessage: errorMessage == null
            ? const Value.absent()
            : Value(errorMessage),
        startedAt: markStarted ? Value(DateTime.now()) : const Value.absent(),
        completedAt: markCompleted
            ? Value(DateTime.now())
            : const Value.absent(),
        updatedAt: Value(DateTime.now()),
      ),
    );
  }

  Future<bool> updateStepIfActive({
    required int id,
    AgentRunStepStatus? status,
    String? detail,
    Map<String, dynamic>? output,
    String? errorMessage,
    bool markCompleted = false,
  }) {
    return _db.transaction(() async {
      final step = await (_db.select(
        _db.agentRunSteps,
      )..where((t) => t.id.equals(id))).getSingleOrNull();
      if (step == null || _isTerminalStepStatus(step.status)) {
        return false;
      }
      await (_db.update(
        _db.agentRunSteps,
      )..where((t) => t.id.equals(id))).write(
        AgentRunStepsCompanion(
          status: status == null ? const Value.absent() : Value(status),
          detail: detail == null ? const Value.absent() : Value(detail),
          outputJson: output == null
              ? const Value.absent()
              : Value(jsonEncode(output)),
          errorMessage: errorMessage == null
              ? const Value.absent()
              : Value(errorMessage),
          completedAt: markCompleted
              ? Value(DateTime.now())
              : const Value.absent(),
          updatedAt: Value(DateTime.now()),
        ),
      );
      return true;
    });
  }

  Future<AgentRunStep> createNextStep({
    required int runId,
    required String title,
    String? detail,
    String? capability,
    AgentRunStepStatus status = AgentRunStepStatus.queued,
    Map<String, dynamic>? input,
    Map<String, dynamic>? output,
    String? errorMessage,
    bool markStarted = false,
    bool markCompleted = false,
  }) {
    return _db.transaction(() async {
      final nextIndex = await _nextStepIndex(runId);
      final now = DateTime.now();
      final id = await _db
          .into(_db.agentRunSteps)
          .insert(
            AgentRunStepsCompanion.insert(
              runId: runId,
              stepIndex: nextIndex,
              title: title,
              status: status,
              detail: Value(detail),
              capability: Value(capability),
              inputJson: Value(input == null ? null : jsonEncode(input)),
              outputJson: Value(output == null ? null : jsonEncode(output)),
              errorMessage: Value(errorMessage),
              startedAt: markStarted ? Value(now) : const Value.absent(),
              completedAt: markCompleted ? Value(now) : const Value.absent(),
              createdAt: Value(now),
              updatedAt: Value(now),
            ),
          );
      return (_db.select(
        _db.agentRunSteps,
      )..where((t) => t.id.equals(id))).getSingle();
    });
  }

  Stream<List<AgentRunStep>> watchSteps(int runId) {
    return (_db.select(_db.agentRunSteps)
          ..where((t) => t.runId.equals(runId))
          ..orderBy([(t) => OrderingTerm.asc(t.stepIndex)]))
        .watch();
  }

  Future<List<AgentRunStep>> getSteps(int runId) {
    return (_db.select(_db.agentRunSteps)
          ..where((t) => t.runId.equals(runId))
          ..orderBy([(t) => OrderingTerm.asc(t.stepIndex)]))
        .get();
  }

  Future<AgentRunSource> addSource({
    required int runId,
    String? url,
    String? title,
    String? snippet,
    AgentRunSourceKind sourceKind = AgentRunSourceKind.web,
    Map<String, dynamic>? metadata,
  }) async {
    final id = await _db
        .into(_db.agentRunSources)
        .insert(
          AgentRunSourcesCompanion.insert(
            runId: runId,
            sourceKind: sourceKind,
            url: Value(url),
            title: Value(title),
            snippet: Value(snippet),
            metadata: Value(metadata == null ? null : jsonEncode(metadata)),
          ),
        );
    return (_db.select(
      _db.agentRunSources,
    )..where((t) => t.id.equals(id))).getSingle();
  }

  Future<AgentRunSource?> addSanitizedWebSource({
    required int runId,
    required String? url,
    String? title,
    String? snippet,
    Map<String, dynamic>? metadata,
    bool dedupeWithinRun = true,
  }) async {
    final sanitizedUrl = sanitizeAgentSourceUrl(url);
    if (sanitizedUrl == null) return null;
    return _addSourceIfUnique(
      runId: runId,
      url: sanitizedUrl,
      title: _boundedSourceText(title, 160),
      snippet: _boundedSourceText(snippet, 500),
      sourceKind: AgentRunSourceKind.web,
      metadata: _safeSourceMetadata(metadata),
      dedupeWithinRun: dedupeWithinRun,
    );
  }

  Future<AgentRunSource?> addSanitizedBrowserSource({
    required int runId,
    required String url,
    Map<String, dynamic>? metadata,
    bool dedupeWithinRun = true,
  }) async {
    final sanitizedUrl = sanitizeAgentSourceUrl(url);
    if (sanitizedUrl == null) return null;
    return _addSourceIfUnique(
      runId: runId,
      url: sanitizedUrl,
      title: null,
      snippet: null,
      sourceKind: AgentRunSourceKind.web,
      metadata: _safeSourceMetadata({
        'source': 'agent_browser',
        if (metadata?['statusCode'] != null)
          'statusCode': metadata!['statusCode'],
      }),
      dedupeWithinRun: dedupeWithinRun,
    );
  }

  Future<AgentRunSource?> _addSourceIfUnique({
    required int runId,
    required String? url,
    required String? title,
    required String? snippet,
    required AgentRunSourceKind sourceKind,
    required Map<String, dynamic>? metadata,
    required bool dedupeWithinRun,
  }) {
    return _db.transaction(() async {
      // Only URL-bearing sources have a usable identity; null-url rows
      // (workspaceFile/generated) would all collide on (kind, null) and
      // silently drop each other.
      if (dedupeWithinRun &&
          url != null &&
          await _sourceExists(runId: runId, sourceKind: sourceKind, url: url)) {
        return null;
      }
      return addSource(
        runId: runId,
        url: url,
        title: title,
        snippet: snippet,
        sourceKind: sourceKind,
        metadata: metadata,
      );
    });
  }

  Future<bool> _sourceExists({
    required int runId,
    required AgentRunSourceKind sourceKind,
    required String? url,
  }) async {
    final query = _db.select(_db.agentRunSources)
      ..where((source) {
        final urlPredicate = url == null
            ? source.url.isNull()
            : source.url.equals(url);
        return source.runId.equals(runId) &
            source.sourceKind.equalsValue(sourceKind) &
            urlPredicate;
      })
      ..limit(1);
    return (await query.getSingleOrNull()) != null;
  }

  Stream<List<AgentRunSource>> watchSources(int runId) {
    return (_db.select(_db.agentRunSources)
          ..where((t) => t.runId.equals(runId))
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .watch();
  }

  Future<List<AgentRunSource>> getSources(int runId) {
    return (_db.select(_db.agentRunSources)
          ..where((t) => t.runId.equals(runId))
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .get();
  }

  Future<int> copySourcesToRun({
    required int sourceRunId,
    required int targetRunId,
    required String sourceRunSyncId,
    bool dedupeWithinRun = true,
  }) async {
    final sources = await getSources(sourceRunId);
    var copied = 0;
    for (final source in sources) {
      final inserted = await _addSourceIfUnique(
        runId: targetRunId,
        url: sanitizeAgentSourceUrl(source.url),
        title: _boundedSourceText(source.title, 160),
        snippet: _boundedSourceText(source.snippet, 500),
        sourceKind: source.sourceKind,
        metadata: {'copiedFromRunSyncId': sourceRunSyncId},
        dedupeWithinRun: dedupeWithinRun,
      );
      if (inserted != null) copied += 1;
    }
    return copied;
  }

  Map<String, dynamic> decodeMetadata(String? metadata) {
    return decodeMetadataWithValidity(metadata).metadata;
  }

  ({Map<String, dynamic> metadata, bool isMalformed})
  decodeMetadataWithValidity(String? metadata) {
    if (metadata == null || metadata.isEmpty) {
      return (metadata: <String, dynamic>{}, isMalformed: false);
    }
    try {
      final decoded = jsonDecode(metadata);
      if (decoded is Map<String, dynamic>) {
        return (
          metadata: Map<String, dynamic>.from(decoded),
          isMalformed: false,
        );
      }
      if (decoded is Map) {
        return (
          metadata: decoded.map(
            (key, value) => MapEntry(key.toString(), value),
          ),
          isMalformed: false,
        );
      }
    } catch (_) {
      return (metadata: <String, dynamic>{}, isMalformed: true);
    }
    return (metadata: <String, dynamic>{}, isMalformed: true);
  }

  Future<Map<String, dynamic>> _preserveProtectedMetadata(
    int id,
    Map<String, dynamic> next,
  ) async {
    final preserved = Map<String, dynamic>.from(next);
    final current = decodeMetadata((await getRun(id)).metadata);
    _copyProtectedMetadata(from: current, to: preserved);
    return preserved;
  }

  void _copyProtectedMetadata({
    required Map<String, dynamic> from,
    required Map<String, dynamic> to,
  }) {
    // Whole-map callers may hold an older snapshot of this protected record.
    // Preserve the first taint and union both snapshots instead of losing reads.
    if (from.containsKey(agentPrivateContextMetadataKey)) {
      final current = AgentPrivateContextState.fromRunMetadata(from);
      final incoming = AgentPrivateContextState.fromRunMetadata(to);
      to[agentPrivateContextMetadataKey] = current
          .merge(incoming.sources, sinceStepIndex: incoming.since ?? 0)
          .toJson();
    }
    for (final key in const [
      agentObservedUrlDigestsMetadataKey,
      agentPrivateContextMetadataKey,
      agentPermissionsMetadataKey,
      agentExternalActionDraftsMetadataKey,
      agentRunUsageMetadataKey,
      agentPendingCostSettlementsMetadataKey,
    ]) {
      final value = from[key];
      if (key == agentObservedUrlDigestsMetadataKey) to.remove(key);
      if (value != null && !to.containsKey(key)) to[key] = value;
    }
  }

  Future<AgentExternalActionDraftMutationResult> _mutateExternalActionDraft({
    required int runId,
    required String draftId,
    required DateTime? now,
    required AgentExternalActionDraftMutation Function(
      AgentExternalActionDraft draft,
      DateTime now,
    )
    mutate,
  }) {
    return _db.transaction(() async {
      final timestamp = (now ?? DateTime.now()).toUtc();
      var status = AgentExternalActionDraftMutationStatus.notFound;
      AgentExternalActionDraft? resultDraft;
      var applied = false;
      final run = await getRun(runId);
      final metadata = decodeMetadata(run.metadata);
      var state = AgentExternalActionDraftState.fromRunMetadata(
        metadata,
      ).expireStale(timestamp);
      final draft = state.draftById(draftId);
      if (draft != null) {
        final mutation = mutate(draft, timestamp);
        status = mutation.status;
        resultDraft = mutation.draft;
        applied = mutation.applied;
        if (mutation.draft != null) {
          state = state.upsert(mutation.draft!);
        }
      }
      metadata[agentExternalActionDraftsMetadataKey] = state.toJson();
      await (_db.update(_db.agentRuns)..where((t) => t.id.equals(runId))).write(
        AgentRunsCompanion(
          metadata: Value(jsonEncode(metadata)),
          updatedAt: Value(DateTime.now()),
        ),
      );
      return AgentExternalActionDraftMutationResult(
        run: await getRun(runId),
        draft: resultDraft,
        applied: applied,
        status: status,
      );
    });
  }

  AgentExternalActionDraftMutationStatus _mutationStatusForGuard(
    AgentExternalActionDraftGuardStatus status,
  ) {
    return switch (status) {
      AgentExternalActionDraftGuardStatus.allowed =>
        AgentExternalActionDraftMutationStatus.applied,
      AgentExternalActionDraftGuardStatus.missing =>
        AgentExternalActionDraftMutationStatus.notFound,
      AgentExternalActionDraftGuardStatus.tokenMismatch =>
        AgentExternalActionDraftMutationStatus.tokenMismatch,
      AgentExternalActionDraftGuardStatus.providerMismatch =>
        AgentExternalActionDraftMutationStatus.providerMismatch,
      AgentExternalActionDraftGuardStatus.actionTypeMismatch =>
        AgentExternalActionDraftMutationStatus.actionTypeMismatch,
      AgentExternalActionDraftGuardStatus.operationBindingMissing ||
      AgentExternalActionDraftGuardStatus.operationBindingMismatch =>
        AgentExternalActionDraftMutationStatus.operationBindingMismatch,
      AgentExternalActionDraftGuardStatus.notConfirmed =>
        AgentExternalActionDraftMutationStatus.invalidStatus,
      AgentExternalActionDraftGuardStatus.rejected =>
        AgentExternalActionDraftMutationStatus.invalidStatus,
      AgentExternalActionDraftGuardStatus.expired =>
        AgentExternalActionDraftMutationStatus.expired,
      AgentExternalActionDraftGuardStatus.alreadyExecuted =>
        AgentExternalActionDraftMutationStatus.alreadyExecuted,
      AgentExternalActionDraftGuardStatus.alreadyExecuting =>
        AgentExternalActionDraftMutationStatus.alreadyExecuting,
      AgentExternalActionDraftGuardStatus.outcomeUnknown =>
        AgentExternalActionDraftMutationStatus.invalidStatus,
    };
  }

  Future<int> _nextStepIndex(int runId) async {
    final row = await _db
        .customSelect(
          'SELECT MAX(step_index) AS max_index '
          'FROM agent_run_steps WHERE run_id = ?',
          variables: [Variable.withInt(runId)],
        )
        .getSingle();
    return (row.readNullable<int>('max_index') ?? -1) + 1;
  }

  bool _isTerminalRunStatus(AgentRunStatus status) {
    return status == AgentRunStatus.completed ||
        status == AgentRunStatus.failed ||
        status == AgentRunStatus.cancelled;
  }

  bool _isTerminalStepStatus(AgentRunStepStatus status) {
    return status == AgentRunStepStatus.completed ||
        status == AgentRunStepStatus.failed ||
        status == AgentRunStepStatus.skipped;
  }
}

/// Reports the stored run and whether a guarded metadata update was applied.
class AgentRunMetadataMutationResult {
  const AgentRunMetadataMutationResult({
    required this.run,
    required this.applied,
  });

  final AgentRun run;
  final bool applied;
}

enum AgentExternalActionDraftMutationStatus {
  applied,
  notFound,
  tokenMismatch,
  providerMismatch,
  actionTypeMismatch,
  operationBindingMismatch,
  invalidStatus,
  expired,
  alreadyExecuted,
  alreadyExecuting,
}

/// Describes the outcome of validating or updating an external-action draft.
class AgentExternalActionDraftMutation {
  const AgentExternalActionDraftMutation({
    required this.status,
    this.draft,
    this.applied = false,
  });

  final AgentExternalActionDraftMutationStatus status;
  final AgentExternalActionDraft? draft;
  final bool applied;
}

/// Returns a run after an external-action draft mutation and its outcome.
class AgentExternalActionDraftMutationResult {
  const AgentExternalActionDraftMutationResult({
    required this.run,
    required this.applied,
    required this.status,
    this.draft,
  });

  final AgentRun run;
  final bool applied;
  final AgentExternalActionDraftMutationStatus status;
  final AgentExternalActionDraft? draft;
}
