// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

/// A run belongs to one partition session, not just to an account ID.
/// Closing admission ends that session. A -> B -> A creates a new session;
/// returning to A must never reopen this one-way fence for old futures.
class AgentAccountWriteFence {
  /// Binds live checks without retaining a second account identity.
  AgentAccountWriteFence({
    required bool Function() isMounted,
    required bool Function() isReady,
    required LocalDataIdentity Function() activeIdentity,
  }) : _isMounted = isMounted,
       _isReady = isReady,
       _activeIdentity = activeIdentity;

  final bool Function() _isMounted;
  final bool Function() _isReady;
  final LocalDataIdentity Function() _activeIdentity;
  bool _closed = false;
  bool _reported = false;

  /// Permanently revokes writes for this provider lifetime.
  void close() => _closed = true;

  /// Checks the run identity and latches any loss of readiness or lifetime.
  bool allows(LocalDataIdentity identity) {
    if (_closed) {
      if (!_reported) {
        _reported = true;
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunObserved,
          fields: {'account': LogValue.ref(LogRef.opaque(identity.namespace))},
        );
      }
      return false;
    }
    if (!_isMounted() || !_isReady() || _activeIdentity() != identity) {
      close();
      return false;
    }
    return true;
  }
}

AgentAccountWriteFence _providerWriteFence(Ref ref) {
  final fence = AgentAccountWriteFence(
    isMounted: () => ref.mounted,
    isReady: () =>
        ref.read(localDataPartitionAccessProvider) ==
        LocalDataPartitionAccess.ready,
    activeIdentity: () => ref.read(localDataIdentityProvider),
  );
  // Listen without rebuilding: old futures retain a permanently closed fence.
  ref.listen(localDataPartitionAccessProvider, (_, next) {
    if (next != LocalDataPartitionAccess.ready) fence.close();
  });
  ref.listen(localDataIdentityProvider, (previous, next) {
    if (previous != next) fence.close();
  });
  ref.onDispose(fence.close);
  return fence;
}

void _requireAgentAccountWrite(bool Function() canWrite) {
  if (!canWrite()) throw const AgentRunCancelledException();
}

extension _AgentAccountLifecycleWrites on AgentOrchestratorService {
  Future<void> _markCancelled(int runId, String syncId) async {
    final run = await _runRepository.getRun(runId);
    if (run.status == AgentRunStatus.cancelled ||
        run.status == AgentRunStatus.completed ||
        run.status == AgentRunStatus.failed) {
      return;
    }
    await _recordOrchestratorStep(
      runId: runId,
      action: AgentOrchestratorProgress.cancelled,
      status: AgentRunStepStatus.skipped,
      output: {'statusReason': AgentOrchestratorProgress.cancelled},
      errorMessage: 'Agent run cancelled.',
      markCompleted: true,
    );
    _requireAccountWrite();
    final didUpdate = await _runRepository.markRunTerminalIfActive(
      id: runId,
      status: AgentRunStatus.cancelled,
      metadataPatch: {
        'statusReason': AgentOrchestratorProgress.cancelled,
        'safeMessage': AgentRunLifecycle.cancelledSafeMessage,
        agentFailureCategoryMetadataKey:
            AgentFailureCategory.interrupted.jsonName,
      },
    );
    if (didUpdate) {
      _logger.event(
        LogEvents.agentOrchestratorRunObserved,
        fields: {'state': LogValue.token('cancelled')},
      );
    }
  }

  Future<void> _markCancelling(int runId) async {
    final run = await _runRepository.getRun(runId);
    if (run.status != AgentRunStatus.queued &&
        run.status != AgentRunStatus.running) {
      return;
    }
    _requireAccountWrite();
    await _runRepository.updateRun(
      id: runId,
      progressLabel: AgentOrchestratorProgress.cancelling,
      metadata: {
        ..._runRepository.decodeMetadata(run.metadata),
        AgentRunLifecycle.statusReason: AgentRunLifecycle.cancelling,
      },
    );
  }

  Future<void> _markCurrentStepCancelled(
    AgentRunCancellationToken token, {
    Set<int>? capturedStepIds,
  }) async {
    // Mark EVERY still-in-flight step failed/cancelled, not just the most
    // recent one: a cancel can land mid parallel batch with several capability
    // steps running concurrently, and leaving the others "running" forever is a
    // telemetry leak. Snapshot first so finishStep mutations don't disturb the
    // iteration. currentStepId is folded in for backward compatibility.
    final stepIds = <int>{
      ...?capturedStepIds,
      ...token.inFlightStepIds,
      if (token.currentStepId != null) token.currentStepId!,
    };
    if (stepIds.isEmpty) return;
    for (final stepId in stepIds) {
      _requireAccountWrite();
      final updated = await _runRepository.updateStepIfActive(
        id: stepId,
        status: AgentRunStepStatus.failed,
        output: _orchestratorSummary(
          action: AgentOrchestratorProgress.cancelled,
          status: AgentRunStepStatus.failed,
          fields: {'statusReason': AgentOrchestratorProgress.cancelled},
        ),
        errorMessage: AgentRunLifecycle.cancelledSafeMessage,
        markCompleted: true,
      );
      if (updated) {
        token.finishStep(stepId);
      }
    }
  }

  Future<void> _setProgress(int runId, String label) {
    if (!_canWrite()) return Future<void>.value();
    return _runRepository.updateRun(id: runId, progressLabel: label);
  }

  Future<AgentRunStep> _recordOrchestratorStep({
    required int runId,
    required String action,
    required AgentRunStepStatus status,
    Map<String, dynamic>? input,
    Map<String, dynamic>? output,
    String? capability,
    String? errorMessage,
    bool markCompleted = false,
  }) {
    _requireAccountWrite();
    return _runRepository.createNextStep(
      runId: runId,
      title: action,
      detail: action,
      capability: capability ?? 'agent_orchestrator',
      status: status,
      input: _orchestratorSummary(
        action: action,
        capability: capability,
        fields: input,
      ),
      output: output == null
          ? null
          : _orchestratorSummary(
              action: action,
              capability: capability,
              status: status,
              fields: output,
            ),
      errorMessage: errorMessage,
      markCompleted: markCompleted,
    );
  }
}
