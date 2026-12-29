// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/agent/agent_orchestrator_models.dart';
import '../../../../services/agent/agent_orchestrator_service.dart';
import '../../../../services/privacy/ai_transfer_consent_provider.dart';
import '../../../../services/agent/agent_permission_service.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../ssh/data/ssh_authority_service.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../../../../shared/providers/app_localizations_provider.dart';
import '../../domain/agent_browser_recovery.dart';
import '../../domain/agent_chat_settings.dart';
import '../../domain/agent_connector_auth_recovery.dart';
import '../../domain/agent_failure_taxonomy.dart';
import '../../domain/agent_external_action_draft.dart';
import '../../domain/agent_live_trace.dart';
import '../../domain/agent_permission.dart';
import '../../domain/agent_run_usage.dart';
import '../repositories/agent_run_repository.dart';
import '../repositories/agent_workspace_repository.dart';
import 'agent_runtime_provider.dart';
import '../runtime/agent_runtime_api.dart';
import '../../domain/runtime/runtime_route.dart';

export '../../../../services/agent/agent_run_lifecycle.dart'
    show AgentFeedbackSubmission;

final agentRunBySyncIdProvider = StreamProvider.autoDispose
    .family<AgentRun?, String>((ref, syncId) {
      return ref.watch(agentRunRepositoryProvider).watchRunBySyncId(syncId);
    });

/// Carries an old run's saved answer into a new runtime turn. Legacy answer
/// message rows have no text for the transcript importer to replay.
String buildLegacyAgentContinuationText({
  required AgentRun run,
  required String userQuery,
  required AppLocalizations l10n,
}) {
  final previousQuery = run.query;
  final previousResult = run.resultMarkdown ?? '';
  return '${l10n.agentRunHistoryQueryFallback}: ${previousQuery.length > 2000 ? previousQuery.substring(0, 2000) : previousQuery}\n'
      '${l10n.agentRunFinalResult}: ${previousResult.length > 4000 ? previousResult.substring(0, 4000) : previousResult}\n'
      '${l10n.continueButton}: $userQuery';
}

final agentActiveRunsProvider = StreamProvider.autoDispose<List<AgentRun>>((
  ref,
) {
  return ref.watch(agentRunRepositoryProvider).watchActiveRuns();
});

final agentRecentRunsProvider = StreamProvider.autoDispose<List<AgentRun>>((
  ref,
) {
  return ref.watch(agentRunRepositoryProvider).watchRecentRuns();
});

AgentRunFeatureStatus _agentRunFeatureStatusFromRaw(AgentRunStatus status) {
  return switch (status) {
    AgentRunStatus.queued => AgentRunFeatureStatus.queued,
    AgentRunStatus.running => AgentRunFeatureStatus.running,
    AgentRunStatus.completed => AgentRunFeatureStatus.completed,
    AgentRunStatus.failed => AgentRunFeatureStatus.failed,
    AgentRunStatus.cancelled => AgentRunFeatureStatus.cancelled,
  };
}

Map<String, dynamic> _persistedRunMetadata(AgentRun run) {
  final rawMetadata = run.metadata;
  if (rawMetadata != null && rawMetadata.isNotEmpty) {
    try {
      final decoded = jsonDecode(rawMetadata);
      if (decoded is Map<String, dynamic>) return decoded;
    } on FormatException {
      // A malformed metadata snapshot must not prevent the inbox from loading.
    }
  }
  return const <String, dynamic>{};
}

/// The stored reason a persisted run ended, or null when none was stored.
String? agentRunStatusReasonFromPersistedRun(AgentRun run) =>
    _persistedRunMetadata(run)[AgentRunLifecycle.statusReason]?.toString();

/// Whether a run ended at its work time limit without a model answer.
///
/// The run banner, the run header and the history rows all read this, so a
/// run that stopped at the limit says "Stopped" everywhere instead of
/// "Failed". A model answer written at the limit is stored as completed and
/// is not a stop.
bool agentRunStoppedAtTimeLimit(AgentRunStatus status, String? reason) =>
    status == AgentRunStatus.failed &&
    const {
      'timeCapNoSummary',
      'budgetExhausted',
      'watchdogSettled',
    }.contains(reason);

/// Derives the user-facing status available from a persisted run snapshot.
///
/// Inbox rows deliberately use this cheap snapshot helper instead of mounting
/// a live timeline (and its step watcher) for every run.
AgentRunFeatureStatus agentRunFeatureStatusFromPersistedRun(AgentRun run) {
  final metadata = _persistedRunMetadata(run);
  final reason = metadata[AgentRunLifecycle.statusReason]?.toString();
  if (run.status == AgentRunStatus.failed &&
      reason == AgentRunLifecycle.interrupted &&
      metadata[AgentRunLifecycle.recoverable] == true) {
    return AgentRunFeatureStatus.interruptedRecoverable;
  }

  if (run.status == AgentRunStatus.running ||
      run.status == AgentRunStatus.queued) {
    return switch (run.progressLabel) {
      AgentOrchestratorProgress.waitingForPermission =>
        AgentRunFeatureStatus.waitingForPermission,
      AgentOrchestratorProgress.waitingForFeedback =>
        AgentRunFeatureStatus.waitingForFeedback,
      AgentOrchestratorProgress.waitingForBrowserRecovery =>
        AgentRunFeatureStatus.browserRecoveryNeeded,
      AgentOrchestratorProgress.retrying => AgentRunFeatureStatus.retrying,
      AgentOrchestratorProgress.cancelling => AgentRunFeatureStatus.cancelling,
      _ => _agentRunFeatureStatusFromRaw(run.status),
    };
  }
  return _agentRunFeatureStatusFromRaw(run.status);
}

final agentRunStepsProvider = StreamProvider.autoDispose
    .family<List<AgentRunStep>, int>((ref, runId) {
      return ref.watch(agentRunRepositoryProvider).watchSteps(runId);
    });

final agentRunTimelineProvider = StreamProvider.autoDispose
    .family<AgentRunTimelineState, String>((ref, syncId) {
      final repository = ref.watch(agentRunRepositoryProvider);
      late final StreamController<AgentRunTimelineState> controller;
      StreamSubscription<AgentRun?>? runSubscription;
      StreamSubscription<List<AgentRunStep>>? stepSubscription;
      AgentRun? latestRun;
      List<AgentRunStep> latestSteps = const <AgentRunStep>[];
      int? stepRunId;
      var disposed = false;

      void addError(Object error, StackTrace stackTrace) {
        if (disposed || controller.isClosed) return;
        controller.addError(error, stackTrace);
      }

      void emit() {
        if (disposed || controller.isClosed) return;
        final run = latestRun;
        if (run == null) {
          controller.add(AgentRunTimelineState.missing(syncId));
          return;
        }

        final decoded = repository.decodeMetadataWithValidity(run.metadata);
        final metadata = decoded.metadata;
        controller.add(
          AgentRunTimelineState.fromRun(
            syncId: syncId,
            run: run,
            steps: latestSteps,
            permissionState: decoded.isMalformed
                ? AgentPermissionState.failClosed()
                : AgentPermissionState.fromRunMetadata(metadata),
            metadata: metadata,
          ),
        );
      }

      void watchStepsFor(AgentRun run) {
        if (stepRunId == run.id) return;
        final currentRunId = run.id;
        stepRunId = run.id;
        latestSteps = const <AgentRunStep>[];
        final previousStepSubscription = stepSubscription;
        runDetachedAction(
          event: LogEvents.agentRunSubscriptionCleanupDegraded,
          within: InteractionBudgets.storage,
          action: () async {
            await previousStepSubscription?.cancel();
          },
        );
        stepSubscription = repository.watchSteps(run.id).listen((steps) {
          if (stepRunId != currentRunId) return;
          latestSteps = steps;
          emit();
        }, onError: addError);
      }

      Future<void> cancelSubscriptions() async {
        if (disposed) return;
        disposed = true;
        await stepSubscription?.cancel();
        await runSubscription?.cancel();
      }

      controller = StreamController<AgentRunTimelineState>(
        onListen: () {
          runSubscription = repository.watchRunBySyncId(syncId).listen((run) {
            latestRun = run;
            if (run == null) {
              stepRunId = null;
              latestSteps = const <AgentRunStep>[];
              final previousStepSubscription = stepSubscription;
              stepSubscription = null;
              runDetachedAction(
                event: LogEvents.agentRunSubscriptionCleanupDegraded,
                within: InteractionBudgets.storage,
                action: () async {
                  await previousStepSubscription?.cancel();
                },
              );
            } else {
              watchStepsFor(run);
            }
            emit();
          }, onError: addError);
        },
        onCancel: cancelSubscriptions,
      );
      ref.onDispose(() {
        runDetachedAction(
          event: LogEvents.agentRunSubscriptionCleanupDegraded,
          within: InteractionBudgets.storage,
          action: cancelSubscriptions,
        );
      });
      return controller.stream;
    });

final agentRunSourcesProvider = StreamProvider.autoDispose
    .family<List<AgentRunSource>, int>((ref, runId) {
      return ref.watch(agentRunRepositoryProvider).watchSources(runId);
    });

final agentRunWorkspaceFilesProvider = StreamProvider.autoDispose
    .family<List<AgentWorkspaceFile>, int>((ref, runId) {
      return ref.watch(agentWorkspaceRepositoryProvider).watchFiles(runId);
    });

final agentRunLiveTraceProvider =
    StreamProvider.family<AgentRunLiveTraceSnapshot, String>((ref, syncId) {
      return ref.watch(agentOrchestratorServiceProvider).watchLiveTrace(syncId);
    });

final agentRunPermissionActionsProvider = Provider<AgentRunPermissionActions>((
  ref,
) {
  return AgentRunPermissionActions(
    ref.watch(agentPermissionServiceProvider),
    ref,
  );
});

final agentSshApprovalTargetProvider =
    FutureProvider.family<({String label, String username})?, (int, String)>((
      ref,
      key,
    ) async {
      final targets = await ref
          .read(sshAuthorityServiceProvider)
          .grantedTargets(key.$1);
      for (final target in targets) {
        if (target.id == key.$2) {
          return (label: target.label, username: target.username);
        }
      }
      return null;
    });

final agentRunExternalActionActionsProvider =
    Provider<AgentRunExternalActionActions>((ref) {
      return AgentRunExternalActionActions(
        ref.watch(agentRunRepositoryProvider),
      );
    });

final agentRunLifecycleActionsProvider = Provider<AgentRunLifecycleActions>((
  ref,
) {
  return AgentRunLifecycleActions(ref);
});

enum AgentRunFeatureStatus {
  missing,
  queued,
  running,
  retrying,
  cancelling,
  waitingForPermission,
  waitingForFeedback,
  browserRecoveryNeeded,
  confirmationNeeded,
  completed,
  failed,
  cancelled,
  interruptedRecoverable,
}

enum AgentRunContinuationUnsupportedReason {
  missingModel,
  unsupportedProvider,
  serviceUnavailable,
  toolsUnavailable,
}

class AgentRunContinuationResult {
  const AgentRunContinuationResult._({
    required this.started,
    this.unsupportedReason,
  });

  const AgentRunContinuationResult.started() : this._(started: true);

  const AgentRunContinuationResult.unsupported(
    AgentRunContinuationUnsupportedReason reason,
  ) : this._(started: false, unsupportedReason: reason);

  final bool started;
  final AgentRunContinuationUnsupportedReason? unsupportedReason;
}

class AgentRunTimelineState {
  const AgentRunTimelineState({
    required this.syncId,
    required this.status,
    this.run,
    this.steps = const <AgentRunStep>[],
    this.permissionState = AgentPermissionState.empty,
    this.visibleExternalActionDrafts = const <AgentExternalActionDraft>[],
    this.pendingExternalActionDrafts = const <AgentExternalActionDraft>[],
    this.unansweredEmailSends = const <AgentExternalActionDraft>[],
    this.browserRecovery,
    this.connectorAuthRecovery,
    this.usage = const AgentRunUsage(),
    this.statusReason,
    this.safeMessage,
    this.failureCategory,
  });

  factory AgentRunTimelineState.missing(String syncId) {
    return AgentRunTimelineState(
      syncId: syncId,
      status: AgentRunFeatureStatus.missing,
    );
  }

  factory AgentRunTimelineState.fromRun({
    required String syncId,
    required AgentRun run,
    required List<AgentRunStep> steps,
    required AgentPermissionState permissionState,
    required Map<String, dynamic> metadata,
    DateTime? now,
  }) {
    final timestamp = now ?? DateTime.now();
    final externalActionDraftState =
        AgentExternalActionDraftState.fromRunMetadata(metadata);
    final pendingExternalActionDrafts = externalActionDraftState.pendingDrafts(
      now: timestamp,
    );
    final visibleExternalActionDrafts = externalActionDraftState.visibleDrafts(
      now: timestamp,
    );
    final browserRecovery = AgentBrowserRecovery.fromRunMetadata(metadata);
    final status = _featureStatusFor(
      run,
      metadata,
      permissionState,
      pendingExternalActionDrafts,
      browserRecovery,
    );
    return AgentRunTimelineState(
      syncId: syncId,
      run: run,
      steps: steps,
      permissionState: permissionState,
      visibleExternalActionDrafts: visibleExternalActionDrafts,
      pendingExternalActionDrafts: pendingExternalActionDrafts,
      unansweredEmailSends: [
        if (_endedWithoutThePerson(run, metadata))
          for (final draft in externalActionDraftState.drafts)
            if (_isUnansweredEmailSend(draft.effectiveAt(timestamp)))
              draft.effectiveAt(timestamp),
      ],
      browserRecovery: browserRecovery,
      // Rendered for active, failed, AND completed runs: a capability-level
      // auth failure does not necessarily fail the run.
      connectorAuthRecovery: AgentConnectorAuthRecovery.fromRunMetadata(
        metadata,
      ),
      usage: AgentRunUsage.fromMetadata(metadata),
      status: status,
      statusReason: metadata[AgentRunLifecycle.statusReason]?.toString(),
      safeMessage: metadata[AgentRunLifecycle.safeMessage]?.toString(),
      failureCategory: AgentFailureCategory.fromJson(
        metadata[agentFailureCategoryMetadataKey],
      ),
    );
  }

  final String syncId;
  final AgentRun? run;
  final List<AgentRunStep> steps;
  final AgentPermissionState permissionState;
  final List<AgentExternalActionDraft> visibleExternalActionDrafts;
  final List<AgentExternalActionDraft> pendingExternalActionDrafts;

  /// Repeated emails the agent asked about and nobody confirmed, once the run
  /// is over. Never lists an email that may have been sent.
  final List<AgentExternalActionDraft> unansweredEmailSends;
  final AgentBrowserRecovery? browserRecovery;
  final AgentConnectorAuthRecovery? connectorAuthRecovery;
  final AgentRunUsage usage;
  final AgentRunFeatureStatus status;
  final String? statusReason;
  final String? safeMessage;
  final AgentFailureCategory? failureCategory;

  bool get needsConfirmation =>
      status == AgentRunFeatureStatus.waitingForPermission ||
      status == AgentRunFeatureStatus.browserRecoveryNeeded ||
      status == AgentRunFeatureStatus.confirmationNeeded;

  bool get browserRecoveryNeeded =>
      status == AgentRunFeatureStatus.browserRecoveryNeeded &&
      browserRecovery?.isPending == true;

  bool get canCancel =>
      status == AgentRunFeatureStatus.queued ||
      status == AgentRunFeatureStatus.running ||
      status == AgentRunFeatureStatus.retrying ||
      status == AgentRunFeatureStatus.waitingForPermission ||
      status == AgentRunFeatureStatus.waitingForFeedback ||
      status == AgentRunFeatureStatus.browserRecoveryNeeded ||
      status == AgentRunFeatureStatus.confirmationNeeded ||
      status == AgentRunFeatureStatus.cancelling;

  bool get canContinue =>
      status == AgentRunFeatureStatus.interruptedRecoverable ||
      status == AgentRunFeatureStatus.cancelled ||
      status == AgentRunFeatureStatus.failed ||
      status == AgentRunFeatureStatus.completed;

  static bool _endedWithoutThePerson(
    AgentRun run,
    Map<String, dynamic> metadata,
  ) {
    final reason = metadata[AgentRunLifecycle.statusReason]?.toString();
    return switch (run.status) {
      AgentRunStatus.queued || AgentRunStatus.running => false,
      AgentRunStatus.completed => true,
      AgentRunStatus.failed => reason != AgentRunLifecycle.cancelled,
      AgentRunStatus.cancelled =>
        reason == AgentRunLifecycle.permissionWaitExpired,
    };
  }

  static bool _isUnansweredEmailSend(AgentExternalActionDraft draft) {
    if (!draft.repeatsUnknownEmailSend || draft.executionStartedAt != null) {
      return false;
    }
    final decidedAt = draft.decidedAt;
    return switch (draft.status) {
      AgentExternalActionDraftStatus.pending => true,
      // A decision before the time ended was the person's confirmation.
      AgentExternalActionDraftStatus.expired =>
        decidedAt == null || !decidedAt.isBefore(draft.expiresAt),
      _ => false,
    };
  }

  static AgentRunFeatureStatus _featureStatusFor(
    AgentRun run,
    Map<String, dynamic> metadata,
    AgentPermissionState permissionState,
    List<AgentExternalActionDraft> pendingExternalActionDrafts,
    AgentBrowserRecovery? browserRecovery,
  ) {
    final reason = metadata[AgentRunLifecycle.statusReason]?.toString();
    final isInterruptedRecoverable =
        reason == AgentRunLifecycle.interrupted &&
        metadata[AgentRunLifecycle.recoverable] == true;

    switch (run.status) {
      case AgentRunStatus.completed:
        return AgentRunFeatureStatus.completed;
      case AgentRunStatus.cancelled:
        return AgentRunFeatureStatus.cancelled;
      case AgentRunStatus.failed:
        return isInterruptedRecoverable
            ? AgentRunFeatureStatus.interruptedRecoverable
            : AgentRunFeatureStatus.failed;
      case AgentRunStatus.queued:
      case AgentRunStatus.running:
        break;
    }

    if (permissionState.pendingRequests.isNotEmpty) {
      return AgentRunFeatureStatus.waitingForPermission;
    }
    if (browserRecovery?.isPending == true ||
        reason == AgentRunLifecycle.browserRecoveryPending) {
      return AgentRunFeatureStatus.browserRecoveryNeeded;
    }
    if (pendingExternalActionDrafts.isNotEmpty) {
      return AgentRunFeatureStatus.confirmationNeeded;
    }
    if (reason == AgentRunLifecycle.cancelling) {
      return AgentRunFeatureStatus.cancelling;
    }
    final progress = run.progressLabel ?? reason;
    if (progress == AgentOrchestratorProgress.retrying) {
      return AgentRunFeatureStatus.retrying;
    }
    if (progress == AgentOrchestratorProgress.waitingForPermission) {
      return AgentRunFeatureStatus.waitingForPermission;
    }
    if (progress == AgentOrchestratorProgress.waitingForFeedback ||
        reason == AgentRunLifecycle.waitingForFeedback) {
      return AgentRunFeatureStatus.waitingForFeedback;
    }
    return switch (run.status) {
      AgentRunStatus.queued => AgentRunFeatureStatus.queued,
      AgentRunStatus.running => AgentRunFeatureStatus.running,
      AgentRunStatus.completed => AgentRunFeatureStatus.completed,
      AgentRunStatus.failed => AgentRunFeatureStatus.failed,
      AgentRunStatus.cancelled => AgentRunFeatureStatus.cancelled,
    };
  }
}

class AgentRunExternalActionActions {
  const AgentRunExternalActionActions(this._repository);

  final AgentRunRepository _repository;

  Future<void> confirmDraft({
    required int runId,
    required AgentExternalActionDraft draft,
  }) async {
    await _repository.confirmExternalActionDraft(
      runId: runId,
      draftId: draft.id,
      confirmationToken: draft.confirmationToken,
    );
  }

  Future<void> rejectDraft({
    required int runId,
    required String draftId,
  }) async {
    await _repository.rejectExternalActionDraft(runId: runId, draftId: draftId);
  }
}

class AgentRunPermissionActions {
  const AgentRunPermissionActions(this._permissionService, [this._ref]);

  final AgentPermissionService _permissionService;
  final Ref? _ref;

  /// Applies a displayed child request while holding its account admission.
  Future<bool> resolveDelegatedRequest({
    required int runId,
    required int parentRunId,
    required AgentPermissionRequest request,
    required bool allow,
  }) async {
    final ref = _ref;
    final identity = ref?.read(localDataIdentityProvider);
    bool current() =>
        ref == null ||
        (ref.mounted &&
            ref.read(localDataIdentityProvider) == identity &&
            ref.read(localDataPartitionAccessProvider) ==
                LocalDataPartitionAccess.ready);
    if (!current()) return false;
    final lease = ref
        ?.read(localDataWorkAdmissionBarrierProvider)
        .acquire(identity!);
    try {
      final result = await _permissionService.resolveDelegatedRequest(
        runId: runId,
        parentRunId: parentRunId,
        request: request,
        allow: allow,
        canWrite: current,
      );
      return result.applied;
    } finally {
      lease?.release();
    }
  }

  Future<void> allowSshTargetForChat({
    required int runId,
    required int conversationId,
    required String scope,
  }) async {
    final ref = _ref;
    if (ref == null) return;
    final repository = ref.read(agentRunRepositoryProvider);
    final run = await repository.getRun(runId);
    if (run.conversationId != conversationId || run.runType == 'chat') return;
    final decoded = repository.decodeMetadataWithValidity(run.metadata);
    if (decoded.isMalformed) return;
    final permissions = AgentPermissionState.fromRunMetadata(decoded.metadata);
    final pending = permissions.pendingFor(
      AgentPermissionCategory.sshAccess,
      scope: scope,
    );
    final preview =
        decoded.metadata[AgentPermissionService.egressPreviewMetadataKey];
    if (permissions.autonomy != AgentAutonomyMode.semiAutonomous ||
        pending == null ||
        pending.isExpired(DateTime.now()) ||
        preview is! Map ||
        preview['scope'] != scope ||
        preview['targetId'] is! String) {
      return;
    }
    final targetId = preview['targetId'] as String;
    await ref
        .read(sshAuthorityServiceProvider)
        .authorize(conversationId, targetId);
    final allowed = await _permissionService.allowOnceForRun(
      runId: runId,
      category: AgentPermissionCategory.sshAccess,
      scope: scope,
    );
    if (!allowed.applied) return;
    await ref
        .read(sshAuthorityServiceProvider)
        .authorize(conversationId, targetId);
    final db = ref.read(databaseProvider);
    final next = await db.transaction(() async {
      final conversation = await (db.select(
        db.conversations,
      )..where((table) => table.id.equals(conversationId))).getSingleOrNull();
      if (conversation == null || conversation.isDeleted) return null;
      final settings = AgentChatSettingsOverride.decode(
        conversation.agentSettings,
      );
      final updatedSettings = settings.copyWith(
        sshTrustedTargetIds: {...settings.sshTrustedTargetIds, targetId},
      );
      final updated =
          await (db.update(db.conversations)..where(
                (table) =>
                    table.id.equals(conversationId) &
                    table.localRevision.equals(conversation.localRevision),
              ))
              .write(
                ConversationsCompanion(
                  agentSettings: Value(jsonEncode(updatedSettings.toJson())),
                  updatedAt: Value(DateTime.now()),
                  localRevision: Value(conversation.localRevision + 1),
                  pendingSync: const Value(true),
                ),
              );
      if (updated != 1) {
        throw StateError('SSH chat trust changed during approval');
      }
      await ref
          .read(syncQueueManagerProvider)
          .enqueue(
            entityType: 'conversation',
            entityId: conversationId,
            syncId: conversation.syncId,
            operation: conversation.syncId == null
                ? SyncOperation.create
                : SyncOperation.update,
            skipIfExists: true,
          );
      return updatedSettings;
    });
    if (next == null) return;
    for (final activeRun in await repository.getActiveRuns()) {
      if (activeRun.conversationId != conversationId) continue;
      await repository.updateActiveRunMetadataWithValidity(
        id: activeRun.id,
        update: (decoded) {
          if (decoded.isMalformed) return null;
          final metadata = decoded.metadata;
          final current = metadata[agentChatSettingsMetadataKey];
          metadata[agentChatSettingsMetadataKey] = {
            if (current is Map) ...current.cast<String, dynamic>(),
            'sshTrustedTargetIds': next.sshTrustedTargetIds.toList()..sort(),
          };
          return metadata;
        },
      );
    }
  }

  Future<void> allowOnceForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    await _permissionService.allowOnceForRun(
      runId: runId,
      category: category,
      scope: scope,
    );
  }

  Future<void> denyForRun({
    required int runId,
    required AgentPermissionCategory category,
    String? scope,
  }) async {
    await _permissionService.denyForRun(
      runId: runId,
      category: category,
      scope: scope,
    );
  }
}

class AgentRunLifecycleActions {
  AgentRunLifecycleActions(this._ref);

  final Ref _ref;

  Future<void> cancelRun(String runSyncId) {
    return _ref.read(agentOrchestratorServiceProvider).cancelRun(runSyncId);
  }

  Future<bool> requestFeedbackPause(String runSyncId) {
    return _ref
        .read(agentOrchestratorServiceProvider)
        .requestFeedbackPause(runSyncId);
  }

  /// Whether [feedback] answered the run's armed pause.
  Future<bool> submitFeedback(String runSyncId, String feedback) async =>
      await submitFeedbackResult(runSyncId, feedback) ==
      AgentFeedbackSubmission.accepted;

  /// Like [submitFeedback], but tells a repeat for an answered pause apart
  /// from a run that is not waiting at all.
  Future<AgentFeedbackSubmission> submitFeedbackResult(
    String runSyncId,
    String feedback,
  ) {
    return _ref
        .read(agentOrchestratorServiceProvider)
        .submitFeedback(runSyncId, feedback);
  }

  Future<bool> extendRunIterations(String runSyncId, {int extra = 10}) {
    return _ref
        .read(agentOrchestratorServiceProvider)
        .extendRunIterations(runSyncId, extra: extra);
  }

  Future<AgentRunContinuationResult> continueAsNewRun({
    required AgentRun parentRun,
    required String userQuery,
    AgentOrchestratorContinuationKind continuationKind =
        AgentOrchestratorContinuationKind.continueRun,
  }) async {
    final model = _ref.read(selectedModelProvider);
    if (model == null) {
      return const AgentRunContinuationResult.unsupported(
        AgentRunContinuationUnsupportedReason.missingModel,
      );
    }
    final facade = _ref.read(agentRuntimeFacadeProvider);
    if (facade.routeFor(conversation: null, model: model) !=
        RuntimeRoute.v2Agent) {
      return const AgentRunContinuationResult.unsupported(
        AgentRunContinuationUnsupportedReason.toolsUnavailable,
      );
    }
    final capturedIdentity = _ref.read(localDataIdentityProvider);
    final admissionBarrier = _ref.read(localDataWorkAdmissionBarrierProvider);
    admissionBarrier.acquire(capturedIdentity).release();
    await _ref
        .read(agentRunRepositoryProvider)
        .expirePermissionWaitIfActive(
          id: parentRun.id,
          canWrite: () =>
              _ref.mounted &&
              _ref.read(localDataIdentityProvider) == capturedIdentity &&
              _ref.read(localDataPartitionAccessProvider) ==
                  LocalDataPartitionAccess.ready,
        );
    final consent = _ref.read(aiTransferConsentServiceProvider);
    final transferOperation = consent?.beginOperation(
      expectedIdentity: capturedIdentity,
    );
    final existingId = parentRun.conversationId;
    final conversationId =
        existingId ??
        (await _ref
                .read(conversationRepositoryProvider)
                .createConversation(
                  title: _ref.read(appLocalizationsProvider).newChat,
                  modelId: model.id,
                  providerId: model.provider.name,
                  isAgentic: false,
                ))
            .id;
    // Old chat answer rows also have empty text: the answer is stored on the
    // run, so their imported transcript cannot supply it to a v2 turn.
    final l10n = _ref.read(appLocalizationsProvider);
    final text = existingId == null || parentRun.runType != 'agent_v2'
        ? buildLegacyAgentContinuationText(
            run: parentRun,
            userQuery: userQuery,
            l10n: l10n,
          )
        : userQuery;
    final result = await facade.send(
      RuntimeSendRequest(
        conversationId: conversationId,
        isNewConversation: existingId == null,
        text: text,
        model: model,
        identity: capturedIdentity,
        transferOperation: transferOperation,
      ),
    );
    if (result.status == RuntimeSendStatus.started ||
        result.status == RuntimeSendStatus.queuedAsSteer) {
      return const AgentRunContinuationResult.started();
    }
    return AgentRunContinuationResult.unsupported(
      result.status == RuntimeSendStatus.unsupportedModel
          ? AgentRunContinuationUnsupportedReason.unsupportedProvider
          : AgentRunContinuationUnsupportedReason.serviceUnavailable,
    );
  }
}
