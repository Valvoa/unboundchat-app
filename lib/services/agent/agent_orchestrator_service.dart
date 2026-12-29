// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/hash_utils.dart';
import '../../core/utils/log_ref.dart';
import '../../core/utils/sensitive_data_redactor.dart';
import '../../features/agent/data/repositories/agent_run_repository.dart';
import '../../features/agent/data/repositories/agent_pause_repository.dart';
import '../../features/agent/domain/agent_browser_recovery.dart';
import '../../features/agent/domain/agent_connector_auth_recovery.dart';
import '../../features/agent/domain/agent_capability.dart';
import '../../features/agent/domain/agent_capability_audit.dart';
import '../../features/agent/domain/agent_external_action_draft.dart';
import '../../features/agent/domain/agent_failure_taxonomy.dart';
import '../../features/agent/domain/agent_live_trace.dart';
import '../../features/agent/domain/agent_permission.dart';
import 'agent_permission_service.dart';
import '../../features/agent/domain/agent_run_usage.dart';
import '../../features/chat/domain/repositories/message_repository.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../../features/settings/data/providers/budget_provider.dart';
import '../../features/settings/data/providers/budget_warning_localizer.dart';
import '../../features/settings/data/repositories/cost_event_repository.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../l10n/app_localizations.dart';
import '../../shared/providers/app_localizations_provider.dart';
import '../api/openrouter_service.dart';
import '../api/streaming_chunk.dart';
import '../background/background_streaming_service.dart';
import '../cost/cost_reservation_ledger.dart';
import '../cost/direct_cost_attribution.dart';
import '../cost/generation_cost_lookup.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart';
import '../tools/tool_models.dart';
import 'agent_capability_kernel.dart';
import 'agent_orchestrator_models.dart';
import 'agent_run_lifecycle.dart';
import 'browser/agent_browser_session_service.dart';
import '../privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionException, AiTransferAdmissionFailure;
import 'runtime/contracts/capability_gateway.dart';
import 'runtime/provider/runtime_privacy_admission.dart';

part 'orchestrator/account_write_fence.dart';
part 'orchestrator/cost_recording.dart';
part 'orchestrator/permission_waits.dart';
part 'orchestrator/permission_wait_deadline.dart';
part 'orchestrator/persisted_permission_pause.dart';
part 'orchestrator/turn_loop.dart';
part 'orchestrator/runtime_v2_bridge.dart';
part 'orchestrator/runtime_v2_resume_ownership.dart';

Future<T> _throwOnAgentSignal<T>(Future<void> signal, Object error) async {
  await signal;
  throw error;
}

/// Coordinates persisted agent runs, model turns, capabilities, and lifecycle state.
class AgentOrchestratorService {
  static const defaultPermissionWaitTimeout = Duration(seconds: 60);
  AgentOrchestratorService({
    required AgentRunRepository runRepository,
    AgentRunLifecycleRegistry? lifecycleRegistry,
    BackgroundStreamingServiceReader? backgroundStreamingService,
    AgentRunCostRecorder? costRecorder,
    AgentRunCostReservationWriter? costReservationWriter,
    AgentRunCostReconciler? costReconciler,
    AgentRunUnpricedCostReader? unpricedCostReader,
    Duration costSettlementWaitTimeout = InteractionBudgets.provider,
    void Function(int runId)? onCostSettlementWait,
    AgentRunBudgetAdmissionReader? budgetAdmissionReader,
    AgentRunClosingAdmissionReader? closingAdmissionReader,
    Future<bool> Function()? budgetBlockReader,
    Duration retryDelay = const Duration(seconds: 1),
    Duration permissionWaitTimeout = defaultPermissionWaitTimeout,
    DateTime Function()? permissionClock,
    Timer Function(Duration, void Function())? permissionTimer,
    Duration cancelAllRunsTimeout = InteractionBudgets.network,
    bool Function(LocalDataIdentity? identity)? accountWriteAllowed,
    Ref? ref,
  }) : assert(!permissionWaitTimeout.isNegative),
       _runRepository = runRepository,
       _lifecycleRegistry = lifecycleRegistry ?? AgentRunLifecycleRegistry(),
       _backgroundStreamingService = backgroundStreamingService,
       _costRecorder = costRecorder,
       _costReservationWriter = costReservationWriter,
       _costReconciler = costReconciler,
       _unpricedCostReader = unpricedCostReader,
       _costSettlementWaitTimeout = costSettlementWaitTimeout,
       _onCostSettlementWait = onCostSettlementWait,
       _budgetAdmissionReader = budgetAdmissionReader,
       _budgetBlockReader = budgetBlockReader,
       _cancelAllRunsTimeout = cancelAllRunsTimeout,
       _retryDelay = retryDelay,
       _permissionWaitTimeout = permissionWaitTimeout,
       _permissionClock = permissionClock ?? DateTime.now,
       _permissionTimer = permissionTimer ?? Timer.new,
       _ref = ref,
       _accountWriteAllowed = accountWriteAllowed {
    _attachPermissionWaitLifetime(ref);
    _turnLoop = AgentTurnLoop._(
      canWrite: _canWrite,
      runRepository: _runRepository,
      costRecorder: _costRecorder,
      costReservationWriter: _costReservationWriter,
      costReconciler: _costReconciler,
      unpricedCostReader: _unpricedCostReader,
      costSettlementWaitTimeout: _costSettlementWaitTimeout,
      onCostSettlementWait: _onCostSettlementWait,
      budgetAdmissionReader: _budgetAdmissionReader,
      closingAdmissionReader: closingAdmissionReader,
      budgetWarningMessageReader: _localizedBudgetWarningMessage,
      recordOrchestratorStep: _recordOrchestratorStep,
      recordRetry: _recordRetry,
      delayBeforeRetry: _delayBeforeRetry,
      emitLiveTrace: _emitLiveTrace,
      setProgress: _setProgress,
      executeWithPermissionWait: _executeWithPermissionWait,
      waitForExternalActionDraft: _waitForExternalActionDraft,
      waitForBrowserRecovery: _waitForBrowserRecovery,
      recordConnectorAuthRecovery: _recordConnectorAuthRecovery,
      updateLiveTraceEntry: _updateLiveTraceEntry,
    );
  }

  final AgentRunRepository _runRepository;
  final AgentRunLifecycleRegistry _lifecycleRegistry;
  final BackgroundStreamingServiceReader? _backgroundStreamingService;
  final AgentRunCostRecorder? _costRecorder;
  final AgentRunCostReservationWriter? _costReservationWriter;
  final AgentRunCostReconciler? _costReconciler;
  final AgentRunUnpricedCostReader? _unpricedCostReader;
  final Duration _costSettlementWaitTimeout;
  final void Function(int runId)? _onCostSettlementWait;
  final AgentRunBudgetAdmissionReader? _budgetAdmissionReader;
  final Future<bool> Function()? _budgetBlockReader;
  final Duration _cancelAllRunsTimeout;
  final Duration _retryDelay;
  final Duration _permissionWaitTimeout;
  final DateTime Function() _permissionClock;
  final Timer Function(Duration, void Function()) _permissionTimer;
  // A run can hold more than one live wait, so entries are sets: a second
  // wait must not silently replace (and then remove) the first one's handles.
  final _permissionChecks = <int, Set<Future<void> Function()>>{};
  final _permissionClosers = <int, Set<void Function()>>{};
  final _pauseOwners = <int, _RuntimeV2Invocation>{};
  final _resumingPauses = <int>{};
  final _strictResumes = <int>{};
  Timer? _parkedPauseTimer;
  final Ref? _ref;
  final bool Function(LocalDataIdentity? identity)? _accountWriteAllowed;

  bool _canWrite() => _accountWriteAllowed?.call(null) ?? true;

  void _requireAccountWrite() => _requireAgentAccountWrite(_canWrite);
  late final AgentTurnLoop _turnLoop;
  final _logger = AppLogger.instance;
  final _liveTraceControllers =
      <String, StreamController<AgentRunLiveTraceSnapshot>>{};
  final _liveTraceSnapshots = <String, AgentRunLiveTraceSnapshot>{};

  Stream<AgentRunLiveTraceSnapshot> watchLiveTrace(String runSyncId) async* {
    yield _liveTraceSnapshots[runSyncId] ??
        AgentRunLiveTraceSnapshot.empty(runSyncId);
    yield* _liveTraceControllerFor(runSyncId).stream;
  }

  /// Production construction through [agentOrchestratorServiceProvider] always
  /// supplies a [Ref], so the English fallback is unreachable there. It exists
  /// only for direct construction in tests and benchmarks, and uses English
  /// instead of throwing so a missing provider cannot take down a benchmark.
  String _localizedBudgetWarningMessage() {
    final ref = _ref;
    final localizations =
        ref?.read(appLocalizationsProvider) ??
        lookupAppLocalizations(const Locale('en'));
    final warning = ref?.read(budgetProvider.notifier).getBudgetWarning();
    return localizeBudgetWarning(warning, localizations);
  }

  Future<void> cancelRun(String runSyncId) async {
    final active = _lifecycleRegistry.bySyncId(runSyncId);
    if (active != null) {
      // Direct cancellation can release a wait before the first status write.
      // Keep its step IDs so that cleanup still records their terminal state.
      final stepsToCancel = active.token.inFlightStepIds;
      active.token.cancel();
      if (!_canWrite()) {
        await active.token.cancelSubscription();
        return;
      }
      await _markCancelling(active.runId);
      await active.token.cancelSubscription();
      await _markCurrentStepCancelled(
        active.token,
        capturedStepIds: stepsToCancel,
      );
      await _markCancelled(active.runId, active.syncId);
      return;
    }

    final run = await _runRepository.getRunBySyncId(runSyncId);
    if (run == null) return;
    if (run.status == AgentRunStatus.queued ||
        run.status == AgentRunStatus.running) {
      await _markCancelled(run.id, run.syncId ?? run.id.toString());
    }
  }

  /// Cancel every instantiated run, bounding each cancel and completion wait.
  Future<void> cancelAllRunsAndWait() async {
    final entries = _lifecycleRegistry.activeEntries;
    for (final entry in entries) {
      await boundedOr<void>(
        cancelRun(entry.syncId),
        fallback: null,
        within: _cancelAllRunsTimeout,
        onFailure: LogEvents.agentRunCancellationFailed,
        fields: {'runId': LogValue.ref(LogRef.rowId(entry.runId))},
      );
    }
    await Future.wait(
      entries.map(
        (entry) => boundedOr<void>(
          entry.completion,
          fallback: null,
          within: _cancelAllRunsTimeout,
          onFailure: LogEvents.agentRunCancellationFailed,
          fields: {'runId': LogValue.ref(LogRef.rowId(entry.runId))},
        ),
      ),
    );
  }

  /// Retries generation IDs persisted before an earlier settlement wait.
  Future<int> reconcilePendingCosts() => _turnLoop.reconcilePendingCosts();

  Future<bool> requestFeedbackPause(String runSyncId) async {
    final active = _lifecycleRegistry.bySyncId(runSyncId);
    if (active == null) return false;
    final requested = active.token.requestFeedbackPause();
    if (!requested) return false;
    await _setProgress(
      active.runId,
      AgentOrchestratorProgress.waitingForFeedback,
    );
    _requireAccountWrite();
    await _runRepository.updateActiveRunMetadata(
      id: active.runId,
      update: (metadata) {
        metadata[AgentRunLifecycle.statusReason] =
            AgentRunLifecycle.waitingForFeedback;
        return metadata;
      },
    );
    await active.token.cancelSubscription();
    return true;
  }

  Future<AgentFeedbackSubmission> submitFeedback(
    String runSyncId,
    String feedback,
  ) async {
    final active = _lifecycleRegistry.bySyncId(runSyncId);
    if (active == null) return AgentFeedbackSubmission.notWaiting;
    final trimmed = feedback.trim();
    return active.token.submitFeedback(trimmed);
  }

  Future<bool> extendRunIterations(String runSyncId, {int extra = 10}) async {
    if (extra <= 0) return false;
    final active = _lifecycleRegistry.bySyncId(runSyncId);
    if (active == null) return false;
    active.token.extendIterations(extra);
    final extendedCap = active.token.extendedMaxToolIterations;
    if (extendedCap == null) return false;
    _requireAccountWrite();
    final result = await _runRepository.updateActiveRunMetadata(
      id: active.runId,
      update: (metadata) {
        metadata['maxToolIterations'] = extendedCap;
        return metadata;
      },
    );
    return result.applied;
  }

  bool isActive(String runSyncId) => _lifecycleRegistry.isActive(runSyncId);

  /// The run's live budget admission, if its current turn still holds one.
  /// Helpers the run's send triggers are admitted against it.
  GenerationAdmissionReservation? budgetAdmissionFor(String runSyncId) =>
      _lifecycleRegistry.bySyncId(runSyncId)?.token.budgetAdmissionReservation;

  Future<void>? completionFor(String runSyncId) {
    return _lifecycleRegistry.completionFor(runSyncId);
  }

  StreamController<AgentRunLiveTraceSnapshot> _liveTraceControllerFor(
    String runSyncId,
  ) {
    return _liveTraceControllers.putIfAbsent(
      runSyncId,
      () => StreamController<AgentRunLiveTraceSnapshot>.broadcast(),
    );
  }

  void _emitLiveTrace(String runSyncId, AgentRunLiveTraceEntry entry) {
    if (!_canWrite()) return;
    final snapshot =
        (_liveTraceSnapshots[runSyncId] ??
                AgentRunLiveTraceSnapshot.empty(runSyncId))
            .upsert(entry);
    _liveTraceSnapshots[runSyncId] = snapshot;
    final controller = _liveTraceControllerFor(runSyncId);
    if (!controller.isClosed) {
      controller.add(snapshot);
    }
  }

  void _updateLiveTraceEntry({
    required String runSyncId,
    required String entryId,
    required AgentLiveTraceStatus status,
    Map<String, dynamic>? result,
  }) {
    final snapshot = _liveTraceSnapshots[runSyncId];
    final entry = snapshot?.entry(entryId);
    if (entry == null) return;
    _emitLiveTrace(
      runSyncId,
      entry.copyWith(
        status: status,
        result: _safeLiveTraceFields(result),
        completedAt: DateTime.now(),
      ),
    );
  }

  Future<AgentCapabilityResult> _executeWithPermissionWait({
    required AgentRun run,
    required UnifiedModel model,
    required ToolCall toolCall,
    required AgentCapabilityDefinition definition,
    required AgentCapabilityKernel kernel,
    required AgentCapabilityExecutionScope executionScope,
    required AgentRunCancellationToken token,
    required int remainingToolIterations,
    required Set<String> trustedUrlFetchHosts,
  }) async {
    var activeRun = run;
    for (
      var attempt = 0;
      attempt <= definition.requiredPermissionCategories.length;
      attempt++
    ) {
      if (_strictResumes.contains(activeRun.id)) {
        final pause = await _runRepository.pauses.get(activeRun.id);
        if (pause == null ||
            pause.argumentsDigest !=
                AgentPauseRepository.digestArguments(toolCall.arguments) ||
            pause.toolCallId != toolCall.id ||
            pause.capability != definition.name) {
          throw const _AgentPausePayloadChanged();
        }
        if (!pause.belongsTo(
          token.localDataIdentity ?? _runRepository.localDataIdentity,
        )) {
          throw const _AgentPauseAccountChanged();
        }
        if (!_permissionClock().toUtc().isBefore(pause.deadline.toUtc())) {
          throw const _AgentPauseExpired();
        }
      }
      final result = await kernel.execute(
        _capabilityCall(
          token: token,
          run: activeRun,
          name: toolCall.name,
          arguments: toolCall.arguments,
          executionScope: executionScope,
          toolCallId: toolCall.id,
          // Checked above: the saved pause matches this exact call.
          resumesPausedCall: _strictResumes.contains(activeRun.id),
          modelId: model.id,
          modelSupportsVision: model.supportsVision,
          modelSupportsFiles: model.supportsFiles,
          modelSupportsZdr: model.supportsZdr,
          trustedUrlFetchHosts: trustedUrlFetchHosts,
        ),
      );
      token.throwIfCancelled();
      if (toolCall.name == agentAskUserCapabilityName &&
          result.data['status'] == 'question_pending') {
        if (_strictResumes.contains(activeRun.id)) {
          throw const _AgentPausePayloadChanged();
        }
        final scope = result.data['scope'] as String;
        final updated = await _runRepository.getRun(activeRun.id);
        final waitOutcome = await _waitForPermission(
          run: updated,
          definition: definition,
          category: AgentPermissionCategory.workspaceMetadataList,
          scope: scope,
          toolCall: toolCall,
          token: token,
        );
        token.throwIfCancelled();
        if (waitOutcome != _PermissionWaitOutcome.allow) {
          await _deleteInvocationPause(updated.id, toolCall, token);
          return AgentCapabilityResult.failure('The user did not answer.');
        }
        activeRun = await _runRepository.getRun(updated.id);
        continue;
      }
      if (_isExecutionBoundaryRejection(result)) {
        if (_strictResumes.contains(activeRun.id)) {
          throw const _AgentPausePayloadChanged();
        }
        return result;
      }

      final updated = await _runRepository.getRun(activeRun.id);
      if (updated.status != AgentRunStatus.running &&
          updated.status != AgentRunStatus.queued) {
        token.cancel();
        throw const AgentRunCancelledException();
      }
      final blocker = _permissionBlocker(definition, updated);
      if (!result.hasError ||
          blocker == null ||
          blocker.decision != AgentPermissionDecision.needsConfirmation) {
        if (_strictResumes.contains(activeRun.id) &&
            blocker?.decision == AgentPermissionDecision.deny) {
          throw const _AgentPausePermissionRevoked();
        }
        await _deleteInvocationPause(activeRun.id, toolCall, token);
        _strictResumes.remove(activeRun.id);
        return result;
      }

      if (_strictResumes.contains(activeRun.id)) {
        throw const _AgentPausePayloadChanged();
      }

      final waitOutcome = await _waitForPermission(
        run: updated,
        definition: definition,
        category: blocker.category,
        scope: blocker.scope,
        toolCall: toolCall,
        token: token,
      );
      token.throwIfCancelled();

      if (waitOutcome != _PermissionWaitOutcome.allow) {
        await _deleteInvocationPause(updated.id, toolCall, token);
        return AgentCapabilityResult.failure(
          'Permission denied for ${blocker.category.jsonName}.',
        );
      }

      await _setProgress(updated.id, _progressFor(definition));
      activeRun = await _runRepository.getRun(updated.id);
    }

    return AgentCapabilityResult.failure('Permission confirmation incomplete.');
  }

  _PermissionBlocker? _permissionBlocker(
    AgentCapabilityDefinition definition,
    AgentRun run,
  ) {
    final decoded = _runRepository.decodeMetadataWithValidity(run.metadata);
    final permissions = decoded.isMalformed
        ? AgentPermissionState.failClosed()
        : AgentPermissionState.fromRunMetadata(decoded.metadata);
    _PermissionBlocker? firstConfirmation;
    for (final category in definition.requiredPermissionCategories) {
      final pending = permissions.pendingFor(category);
      final scope = pending?.scope;
      final decision = scope == null
          ? permissions.decisionFor(category)
          : permissions.decisionForScope(category, scope);
      if (decision == AgentPermissionDecision.deny) {
        return _PermissionBlocker(category, decision, scope: scope);
      }
      // The kernel records an actual approval request before returning a
      // permission failure. A scoped grant removes that request while the
      // category can remain ask-first; an ordinary tool error must reach the
      // model instead of creating another wait with no request to approve.
      if (decision == AgentPermissionDecision.needsConfirmation &&
          pending != null) {
        firstConfirmation ??= _PermissionBlocker(
          category,
          decision,
          scope: scope,
        );
      }
    }
    return firstConfirmation;
  }

  Future<_ExternalActionWaitOutcome> _waitForExternalActionDraft({
    required AgentRun run,
    required AgentCapabilityDefinition definition,
    required String draftId,
    required AgentRunCancellationToken token,
  }) async {
    final safeDraftId = sanitizeAgentExternalActionIdentifier(draftId);
    _requireAccountWrite();
    var currentRun = await _runRepository.getRun(run.id);
    final runMetadata = _runRepository.decodeMetadata(currentRun.metadata);
    final autonomy = AgentPermissionState.fromRunMetadata(runMetadata).autonomy;
    final pendingDraft = AgentExternalActionDraftState.fromRunMetadata(
      runMetadata,
    ).draftById(safeDraftId);
    var autonomyConfirmed = false;
    if (autonomy == AgentAutonomyMode.fullyAutonomous &&
        pendingDraft != null &&
        pendingDraft.riskLevel != AgentExternalActionRiskLevel.critical &&
        pendingDraft.status == AgentExternalActionDraftStatus.pending) {
      final confirmation = await _runRepository.confirmExternalActionDraft(
        runId: run.id,
        draftId: safeDraftId,
        confirmationToken: pendingDraft.confirmationToken,
      );
      currentRun = confirmation.run;
      autonomyConfirmed = confirmation.applied;
    }
    if (!autonomyConfirmed) {
      await _setProgress(run.id, AgentOrchestratorProgress.waitingForFeedback);
    }
    final initialDraft = AgentExternalActionDraftState.fromRunMetadata(
      _runRepository.decodeMetadata(currentRun.metadata),
    ).draftById(safeDraftId);
    final actionType = initialDraft?.actionType.jsonName ?? 'external_action';
    final step = await _runRepository.createNextStep(
      runId: run.id,
      title: AgentOrchestratorProgress.waitingForFeedback,
      detail: actionType,
      capability: definition.name,
      status: AgentRunStepStatus.running,
      input: {
        ..._orchestratorSummary(
          action: AgentOrchestratorProgress.waitingForFeedback,
          capability: definition.name,
          fields: {'action_type': actionType},
        ),
        if (autonomyConfirmed) 'confirmedBy': 'autonomy_full',
      },
      markStarted: true,
    );
    token.currentStepId = step.id;

    final syncId = run.syncId ?? run.id.toString();
    StreamSubscription<AgentRun?>? subscription;
    final completer = Completer<_ExternalActionWaitOutcome>();
    Timer? timer;
    var closed = false;

    void complete(_ExternalActionWaitOutcome outcome) {
      if (!completer.isCompleted) {
        completer.complete(outcome);
      }
    }

    void completeError(Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) {
        completer.completeError(error, stackTrace);
      }
    }

    void inspectRun(AgentRun updated) {
      token.throwIfCancelled();
      if (updated.status == AgentRunStatus.cancelled) {
        throw const AgentRunCancelledException();
      }
      final state = AgentExternalActionDraftState.fromRunMetadata(
        _runRepository.decodeMetadata(updated.metadata),
      );
      final draft = state
          .draftById(safeDraftId)
          ?.effectiveAt(_permissionClock());
      if (draft == null) {
        complete(_ExternalActionWaitOutcome.missing);
        return;
      }
      switch (draft.status) {
        case AgentExternalActionDraftStatus.confirmed:
          complete(_ExternalActionWaitOutcome.confirmed);
        case AgentExternalActionDraftStatus.rejected:
          complete(_ExternalActionWaitOutcome.rejected);
        case AgentExternalActionDraftStatus.expired:
          complete(_ExternalActionWaitOutcome.expired);
        case AgentExternalActionDraftStatus.executed ||
            AgentExternalActionDraftStatus.executing ||
            AgentExternalActionDraftStatus.outcomeUnknown:
          complete(_ExternalActionWaitOutcome.executed);
        case AgentExternalActionDraftStatus.pending:
          if (draft.isExpiredAt(_permissionClock())) {
            complete(_ExternalActionWaitOutcome.expired);
          }
      }
    }

    // An expiring draft changes nothing in the run, so the wait must look by
    // itself. A failure ends the wait through the completer.
    Future<void> check() async {
      try {
        final updated = await _runRepository.getRun(run.id);
        if (closed || completer.isCompleted) return;
        inspectRun(updated);
        if (completer.isCompleted) return;
        final left = initialDraft!.expiresAt.difference(_permissionClock());
        final floor = _permissionRecheckFloor.inSeconds;
        final wait = Duration(seconds: left.inSeconds.clamp(floor, 60));
        timer?.cancel();
        timer = _permissionTimer(wait, () => unawaited(check()));
      } catch (e, st) {
        if (e is! AgentRunCancelledException) {
          _logger.event(
            LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              e,
              source: 'agent_orchestrator_service',
              operation: 'check_external_action_draft',
              category: 'agent',
            ),
          );
        }
        completeError(e, st);
      }
    }

    try {
      inspectRun(currentRun);
      if (!completer.isCompleted) {
        subscription = _runRepository
            .watchRunBySyncId(syncId)
            .listen(
              (updated) {
                try {
                  if (updated == null) return;
                  inspectRun(updated);
                } catch (e, st) {
                  completeError(e, st);
                }
              },
              onError: (Object error, StackTrace stack) {
                AppLogger.instance.event(
                  error is TimeoutException
                      ? LogEvents.agentRuntimeObservationTimedOut
                      : LogEvents.agentRuntimeObservationDegraded,
                  fields: asyncFailureFields(
                    error,
                    source: 'agent_orchestrator_service',
                    operation: 'wait_for_external_action_draft',
                    category: 'agent',
                  ),
                );
                return completeError(error, stack);
              },
              onDone: () {
                if (!completer.isCompleted) {
                  completer.completeError(const AgentRunCancelledException());
                }
              },
              cancelOnError: true,
            );
      }

      final decided = Future.any<_ExternalActionWaitOutcome>([
        completer.future,
        _throwOnAgentSignal<_ExternalActionWaitOutcome>(
          token.cancelled,
          const AgentRunCancelledException(),
        ),
      ]);
      if (!completer.isCompleted) {
        (_permissionChecks[run.id] ??= {}).add(check);
        unawaited(check());
      }
      final outcome = await decided;
      token.throwIfCancelled();
      if (outcome == _ExternalActionWaitOutcome.expired) {
        _requireAccountWrite();
        await _runRepository.expireExternalActionDraft(
          runId: run.id,
          draftId: safeDraftId,
          now: _permissionClock(),
        );
      }
      await _completeExternalActionWaitStep(
        stepId: step.id,
        definition: definition,
        actionType: actionType,
        outcome: outcome,
      );
      return outcome;
    } finally {
      closed = true;
      timer?.cancel();
      _permissionChecks[run.id]?.remove(check);
      _permissionChecks.removeWhere((_, checks) => checks.isEmpty);
      await subscription?.cancel();
      token.finishStep(step.id);
    }
  }

  Future<void> _completeExternalActionWaitStep({
    required int stepId,
    required AgentCapabilityDefinition definition,
    required String actionType,
    required _ExternalActionWaitOutcome outcome,
  }) async {
    final status = outcome == _ExternalActionWaitOutcome.confirmed
        ? AgentRunStepStatus.completed
        : AgentRunStepStatus.skipped;
    _requireAccountWrite();
    await _runRepository.updateStepIfActive(
      id: stepId,
      status: status,
      output: _orchestratorSummary(
        action: AgentOrchestratorProgress.waitingForFeedback,
        capability: definition.name,
        status: status,
        fields: {
          'action_type': actionType,
          'external_action_decision': outcome.name,
        },
      ),
      markCompleted: true,
    );
  }

  /// Records the latest connector-auth failure in run metadata so run detail
  /// and the chat run card can render a "Connect Google" shortcut. No pause,
  /// no status change; a later connector-auth failure overwrites the key.
  Future<void> _recordConnectorAuthRecovery({
    required int runId,
    required AgentConnectorAuthRecovery recovery,
  }) async {
    _logger.event(
      LogEvents.agentConnectorAuthObserved,
      fields: {
        if (recovery.capabilityName case final name?)
          'name': LogValue.token(name),
        'reason': LogValue.token(recovery.reason.jsonName),
        'family': LogValue.token(recovery.family.jsonName),
        'scopeClass': LogValue.token(recovery.scopeClass.jsonName),
      },
    );
    _requireAccountWrite();
    await _runRepository.updateActiveRunMetadata(
      id: runId,
      update: (metadata) {
        metadata[agentConnectorAuthRecoveryMetadataKey] = recovery.toJson();
        return metadata;
      },
    );
  }

  Future<AgentCapabilityResult> _waitForBrowserRecovery({
    required AgentRun run,
    required AgentCapabilityDefinition definition,
    required AgentBrowserRecovery recovery,
    required AgentRunCancellationToken token,
  }) async {
    final pending = recovery.copyWith(
      id:
          recovery.id ??
          'browser-recovery-${run.id}-${DateTime.now().millisecondsSinceEpoch}',
      createdAt: DateTime.now(),
    );
    // Arm before publishing: the live panel offers Continue as soon as the
    // pending recovery is visible, so the pause must already accept it.
    final ownsPause = !token.isFeedbackPauseRequested;
    if (!token.requestFeedbackPause()) {
      throw const AgentRunCancelledException();
    }
    final AgentRunStep step;
    var published = false;
    try {
      await _setProgress(
        run.id,
        AgentOrchestratorProgress.waitingForBrowserRecovery,
      );
      _requireAccountWrite();
      await _runRepository.updateActiveRunMetadata(
        id: run.id,
        update: (metadata) {
          metadata[AgentRunLifecycle.statusReason] =
              AgentRunLifecycle.browserRecoveryPending;
          metadata[agentBrowserRecoveryMetadataKey] = pending.toJson();
          return metadata;
        },
      );
      _requireAccountWrite();
      step = await _runRepository.createNextStep(
        runId: run.id,
        title: AgentOrchestratorProgress.waitingForBrowserRecovery,
        detail: pending.reason.jsonName,
        capability: definition.name,
        status: AgentRunStepStatus.running,
        input: _orchestratorSummary(
          action: AgentOrchestratorProgress.waitingForBrowserRecovery,
          capability: definition.name,
          fields: _browserRecoverySummaryFields(pending),
        ),
        markStarted: true,
      );
      published = true;
    } finally {
      // A failed setup must surface as itself, not as a feedback pause.
      if (!published && ownsPause) token.withdrawFeedbackPause();
    }
    token.currentStepId = step.id;

    final browserSessions = _ref?.read(agentBrowserSessionServiceProvider);
    try {
      if (pending.sessionId case final sessionId?) {
        await browserSessions?.requestTakeover(
          sessionId,
          pending.reason.jsonName,
        );
      }
      final feedback = await Future.any<String>([
        token.takeFeedback(),
        _throwOnAgentSignal<String>(
          token.cancelled,
          const AgentRunCancelledException(),
        ),
      ]);
      token.throwIfCancelled();
      final feedbackBytes = utf8.encode(feedback).length;
      final resolved = pending.markResolved(
        now: DateTime.now(),
        feedbackByteCount: feedbackBytes,
      );
      _requireAccountWrite();
      await _runRepository.updateStep(
        id: step.id,
        status: AgentRunStepStatus.completed,
        output: _orchestratorSummary(
          action: AgentOrchestratorProgress.waitingForBrowserRecovery,
          capability: definition.name,
          status: AgentRunStepStatus.completed,
          fields: {
            ..._browserRecoverySummaryFields(resolved),
            'feedbackByteCount': feedbackBytes,
          },
        ),
        markCompleted: true,
      );
      _requireAccountWrite();
      await _runRepository.updateActiveRunMetadata(
        id: run.id,
        update: (metadata) {
          if (metadata[AgentRunLifecycle.statusReason] ==
              AgentRunLifecycle.browserRecoveryPending) {
            metadata.remove(AgentRunLifecycle.statusReason);
          }
          metadata[agentBrowserRecoveryMetadataKey] = resolved.toJson();
          metadata[AgentRunLifecycle.continuationTextByteCount] = feedbackBytes;
          return metadata;
        },
      );
      return AgentCapabilityResult.ok({
        'status': 'browser_recovery_resolved',
        'browser_recovery_status': AgentBrowserRecoveryStatus.resolved.jsonName,
        'browser_recovery_reason': pending.reason.jsonName,
        'browser_recovery_action': pending.action.jsonName,
        'feedback_byte_count': feedbackBytes,
        if (pending.fallbackUrl != null) ...{
          'fallback_available': true,
          'fallback_url': pending.fallbackUrl.toString(),
        },
        'browser_recovery': resolved.toCapabilityResultJson(),
        'resume_instruction': _browserRecoveryResumeInstruction(pending),
        if (feedback.trim().isNotEmpty) 'user_recovery_response': feedback,
      });
    } finally {
      if (pending.sessionId case final sessionId?) {
        await browserSessions?.endTakeover(sessionId);
      }
      token.finishStep(step.id);
    }
  }

  Future<void> _recordRetry({
    required int runId,
    required String target,
    required int attempt,
    required Object error,
    String? capability,
  }) async {
    await _setProgress(runId, AgentOrchestratorProgress.retrying);
    final source = error;
    final errorType = AgentCapabilityAudit.sanitizeErrorType(
      source.runtimeType.toString(),
    );
    await _recordOrchestratorStep(
      runId: runId,
      action: AgentOrchestratorProgress.retrying,
      status: AgentRunStepStatus.completed,
      capability: capability,
      input: {'target': target, 'attempt': attempt},
      output: {'errorType': errorType, 'nextAttempt': attempt + 1},
      markCompleted: true,
    );
    _logger.event(
      LogEvents.agentOrchestratorRetryDegraded,
      fields: {
        'target': LogValue.token(target),
        'attempt': LogValue.count(attempt),
        'failureType': LogValue.token(errorType),
      },
    );
  }

  Future<void> _delayBeforeRetry(
    AgentRunCancellationToken token,
    int attempt,
    Object error,
  ) async {
    if (_retryDelay == Duration.zero) return;
    final retryAfter = error is DioException
        ? int.tryParse(error.response?.headers.value('retry-after') ?? '')
        : null;
    final baseMs = retryAfter == null
        ? _retryDelay.inMilliseconds * (1 << (attempt - 1).clamp(0, 2))
        : retryAfter * 1000;
    final jitter = retryAfter == null
        ? 0.8 + DateTime.now().microsecondsSinceEpoch.remainder(401) / 1000
        : 1.0;
    await Future.any<void>([
      Future<void>.delayed(Duration(milliseconds: (baseMs * jitter).round())),
      token.cancelled,
    ]);
    token.throwIfCancelled();
  }
}
