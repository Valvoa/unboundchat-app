// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

final _runtimeV2PauseResumers = Expando<RuntimeV2PauseResumer>(
  'runtimeV2PauseResumer',
);
final _runtimeV2PrivacyPolicies = Expando<PrivacyPolicySource>(
  'runtimeV2PrivacyPolicy',
);
final _runtimeV2ModelResolvers =
    Expando<Future<AgentModelService?> Function(UnifiedModel)>(
      'runtimeV2ModelResolver',
    );

// Zones follow async RPC lifetimes; run-keyed callbacks do not.
final _runtimeV2InvocationKey = Object();

final class _RuntimeV2Invocation {
  _RuntimeV2Invocation(this.continuation);
  final Map<String, dynamic> Function() continuation;
  var released = Completer<void>();
  AgentPauseRecord? pause;
}

/// Gives the durable v2 loop the orchestrator's existing wait and cost gates.
extension AgentRuntimeV2Bridge on AgentOrchestratorService {
  /// Runs one kernel call with the legacy permission and draft wait behavior.
  Future<AgentCapabilityResult> runtimeV2Invoke({
    required AgentRun run,
    required UnifiedModel model,
    required AgentCapabilityKernel kernel,
    required AgentCapabilityExecutionScope scope,
    required Map<String, dynamic> kernelToolCall,
    required AgentRunCancellationToken token,
    required Set<String> trustedUrlFetchHosts,
    required Map<String, dynamic> Function() pauseContinuation,
    void Function(bool waiting)? permissionWaitObserver,
  }) async {
    final invocation = _RuntimeV2Invocation(pauseContinuation);
    try {
      final executed = await runZoned(
        () => _turnLoop.executeToolCall(
          run: run,
          model: model,
          rawToolCall: kernelToolCall,
          kernel: kernel,
          executionScope: scope,
          token: token,
          remainingToolIterations: 1 << 30,
          maxCapabilityRetries: 1,
          trustedUrlFetchHosts: trustedUrlFetchHosts,
        ),
        zoneValues: {
          runtimePermissionWaitObserverZoneKey: permissionWaitObserver,
          _runtimeV2InvocationKey: invocation,
        },
      );
      return executed.result;
    } on _AgentPausePayloadChanged {
      await _runtimeV2Settle(
        run,
        'permission_payload_changed',
        AgentRunStatus.failed,
      );
      throw const RuntimeV2RunSettledException('permission_payload_changed');
    } on _AgentPauseExpired {
      await _runtimeV2Settle(
        run,
        AgentRunLifecycle.permissionWaitExpired,
        AgentRunStatus.cancelled,
      );
      throw const RuntimeV2RunSettledException(
        AgentRunLifecycle.permissionWaitExpired,
      );
    } on _AgentPauseAccountChanged {
      await _runtimeV2Settle(
        run,
        'permission_account_changed',
        AgentRunStatus.failed,
      );
      throw const RuntimeV2RunSettledException('permission_account_changed');
    } on _AgentPausePermissionRevoked {
      await _runtimeV2Settle(
        run,
        'permission_denied',
        AgentRunStatus.cancelled,
      );
      throw const RuntimeV2RunSettledException('permission_denied');
    } finally {
      _releasePauseOwner(run.id, invocation);
    }
  }

  Future<void> _acquirePauseOwner(
    int runId,
    _RuntimeV2Invocation invocation,
    AgentRunCancellationToken token,
  ) async {
    while (true) {
      token.throwIfCancelled();
      final owner = _pauseOwners[runId];
      if (owner == null || identical(owner, invocation)) {
        if (owner == null) {
          invocation.released = Completer<void>();
          _pauseOwners[runId] = invocation;
        }
        return;
      }
      await Future.any<void>([owner.released.future, token.cancelled]);
    }
  }

  void _releasePauseOwner(int runId, _RuntimeV2Invocation invocation) {
    if (!identical(_pauseOwners[runId], invocation)) return;
    _pauseOwners.remove(runId);
    invocation.released.complete();
  }

  Future<void> _deleteInvocationPause(
    int runId,
    ToolCall toolCall,
    AgentRunCancellationToken token,
  ) async {
    final invocation =
        Zone.current[_runtimeV2InvocationKey] as _RuntimeV2Invocation?;
    var pause = invocation?.pause;
    // Restart owns the claimed saved call, never a sibling's continuation.
    if (pause == null && _strictResumes.contains(runId)) {
      final saved = await _runRepository.pauses.get(runId);
      if (saved?.toolCallId == toolCall.id &&
          saved?.capability == toolCall.name &&
          saved?.argumentsDigest ==
              AgentPauseRepository.digestArguments(toolCall.arguments)) {
        pause = saved;
      }
    }
    if (pause == null) return;
    await _runRepository.pauses.deleteIfOwned(
      pause,
      canWrite: () => token.accountWritesAllowed && _canWrite(),
    );
    invocation?.pause = null;
  }

  Future<void> _runtimeV2Settle(
    AgentRun run,
    String reason,
    AgentRunStatus status,
  ) => _runRepository.markRunTerminalIfActive(
    id: run.id,
    status: status,
    metadataPatch: {
      AgentRunLifecycle.statusReason: reason,
      agentFailureCategoryMetadataKey:
          AgentFailureCategory.permissionDenied.jsonName,
    },
  );

  /// Reserves a paid generation before a provider request leaves the device.
  ///
  /// A [closing] call gets a bounded bill wait that never throws.
  Future<GenerationAdmissionReservation?> runtimeV2AdmitPaidCall({
    required UnifiedModel model,
    required AgentRunCancellationToken token,
    ClosingAdmission? closing,
  }) => _turnLoop.dispatchPaidAttempt(
    model: model,
    token: token,
    closing: closing,
  );

  /// Records a generation even if its final bill is not yet known.
  Future<void> runtimeV2RecordUsage({
    required int runId,
    required UnifiedModel model,
    String? generationId,
    TokenUsage? usage,
    GenerationAdmissionReservation? admission,
    Object? failure,
    required AgentRunCancellationToken token,
  }) => _turnLoop.recordTurnUsage(
    runId: runId,
    model: model,
    turn: _ModelTurn(
      content: '',
      toolCalls: const [],
      finishReason: null,
      usage: usage,
      generationId: generationId,
      admission: admission,
      failure: failure,
    ),
    admission: admission,
    token: token,
  );

  /// Keeps cancellation and cleanup tied to the run's completion.
  AgentRunLifecycleEntry runtimeV2Register({
    required int runId,
    required String syncId,
    required AgentRunCancellationToken token,
    required Future<void> completion,
  }) {
    final existing = _lifecycleRegistry.byRunId(runId);
    if (existing != null &&
        existing.syncId == syncId &&
        identical(existing.token, token)) {
      return existing;
    }
    final entry = _lifecycleRegistry.register(
      runId: runId,
      syncId: syncId,
      token: token,
      completion: completion,
    );
    unawaited(
      completion
          .then<void>(
            (_) {
              _turnLoop.forgetClosingExemption(runId);
              _lifecycleRegistry.unregister(entry);
            },
            onError: (Object error, StackTrace stack) {
              _turnLoop.forgetClosingExemption(runId);
              // Retain the original failed completion and its owner. Failure
              // cannot authorize token disposal or advertise an idle registry.
              AppLogger.instance.event(
                LogEvents.agentRunCancellationFailed,
                fields: {
                  'runId': LogValue.ref(LogRef.rowId(runId)),
                  'phase': LogValue.token('terminal_cleanup'),
                },
                error: error,
                stackTrace: stack,
              );
            },
          )
          .catchError((Object error, StackTrace stack) {
            AppLogger.instance.event(
              LogEvents.agentRunCancellationFailed,
              fields: {
                'runId': LogValue.ref(LogRef.rowId(runId)),
                'phase': LogValue.token('lifecycle_unregister'),
              },
              error: error,
              stackTrace: stack,
            );
          }),
    );
    return entry;
  }

  /// Retains the run in the background while a user approval is open.
  Future<BackgroundStreamingLease?> runtimeV2AcquireLease({
    required String syncId,
    required String modelName,
    int? conversationId,
  }) => _acquirePermissionResumeLease(syncId, modelName, conversationId);

  /// Checks the same permission state used by the real kernel call.
  AgentPermissionCheckResult runtimeV2Preview({
    required AgentRun run,
    required AgentCapabilityDefinition definition,
    required Map<String, dynamic> arguments,
    required Set<String> trustedUrlFetchHosts,
  }) {
    final ref = _ref;
    if (ref == null) {
      return AgentPermissionCheckResult(
        capabilityName: definition.name,
        category: definition.requiredPermissionCategory,
        decision: AgentPermissionDecision.needsConfirmation,
      );
    }
    return ref
        .read(agentPermissionServiceProvider)
        .check(
          run: run,
          capability: definition,
          arguments: arguments,
          trustedUrlFetchHosts: trustedUrlFetchHosts,
        );
  }

  /// Connects startup repair to the currently installed v2 facade.
  set runtimeV2PauseResumer(RuntimeV2PauseResumer? resumer) {
    _runtimeV2PauseResumers[this] = resumer;
  }

  /// The current facade supplies its identity-bound immutable policy loader.
  set runtimeV2PrivacyPolicy(PrivacyPolicySource? source) {
    _runtimeV2PrivacyPolicies[this] = source;
  }

  /// Resolves a provider during restart, including self-hosted endpoints.
  set runtimeV2ModelResolver(
    Future<AgentModelService?> Function(UnifiedModel)? resolver,
  ) {
    _runtimeV2ModelResolvers[this] = resolver;
  }

  Future<void> _resumeRuntimeV2Pause(
    AgentRun run,
    AgentPauseRecord pause, {
    bool invocationDenied = false,
  }) async {
    final settleDeniedOutput = invocationDenied && pause.isCodeOutputWrite;
    if (_lifecycleRegistry.byRunId(run.id) != null) return;
    final owner = _ParkedResumeOwner(this, run, pause);
    Object? debt;
    StackTrace? debtStack;
    try {
      final saved = pause.continuation;
      final resumer = _runtimeV2PauseResumers[this];
      final resolver = _runtimeV2ModelResolvers[this];
      if (saved == null ||
          saved['version'] != 2 ||
          resumer == null ||
          resolver == null) {
        await owner.cleanup('permission_resume_unavailable');
        return;
      }
      owner.token.throwIfCancelled();
      final privacy = _runtimeV2PrivacyPolicies[this];
      if (privacy == null) {
        throw const AiTransferAdmissionException(
          AiTransferAdmissionFailure.unavailable,
        );
      }
      owner.token.bindPrivacyPolicy(await owner.read(privacy(owner.identity)));
      final model = _decodePausedModel(saved['model']);
      owner.model = model;
      if (model.provider != ApiProviderType.chatGpt &&
          await owner.read(_budgetBlockReader?.call() ?? Future.value(false))) {
        await owner.cleanup('budget_exceeded');
        return;
      }
      if (!_permissionClock().toUtc().isBefore(pause.deadline.toUtc())) {
        await owner.cleanup(
          AgentRunLifecycle.permissionWaitExpired,
          status: AgentRunStatus.cancelled,
        );
        return;
      }
      final service = await owner.read(resolver(model));
      if (service == null || !await owner.revalidate()) {
        await owner.cleanup('permission_resume_unavailable');
        return;
      }
      requireRuntimePrivacyRecipient(owner.token, model, service);
      final operation = service.consentAdmission?.service.beginOperation(
        expectedIdentity: owner.identity,
      );
      if (operation != null) owner.token.bindTransferOperation(operation);
      owner.token.throwIfCancelled();
      await owner.mutate(() async {
        // Drift stores this legacy claim column at whole-second precision.
        owner.claimedAt = DateTime.fromMillisecondsSinceEpoch(
          (_permissionClock().millisecondsSinceEpoch ~/ 1000) * 1000,
          isUtc: true,
        );
        owner.claimed = await _runRepository.pauses.claimForResume(
          expectedRun: run,
          expectedPause: pause,
          now: owner.claimedAt!,
          clock: _permissionClock,
          canWrite: () => owner.current && !owner.token.isCancelled,
        );
      });
      owner.token.throwIfCancelled();
      if (!owner.claimed) {
        if (!_permissionClock().toUtc().isBefore(pause.deadline.toUtc())) {
          await owner.cleanup(
            AgentRunLifecycle.permissionWaitExpired,
            status: AgentRunStatus.cancelled,
          );
        }
        return;
      }
      if (!settleDeniedOutput) _strictResumes.add(run.id);
      owner.handedOff = true;
      await resumer(
        RuntimeV2ResumeTicket(
          run: run,
          pause: pause,
          continuation: {...saved, 'invocationDenied': settleDeniedOutput},
          token: owner.token,
          model: model,
          service: service,
        ),
      );
    } catch (error, stackTrace) {
      _logger.event(
        LogEvents.agentRunLifecycleCleanupDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      if (owner.handedOff && error is! AgentRunCancelledException) {
        debt = error;
        debtStack = stackTrace;
      }
      try {
        await owner.cleanup(
          error is AgentPauseClaimExpiredException
              ? AgentRunLifecycle.permissionWaitExpired
              : error is AgentRunCancelledException
              ? AgentRunLifecycle.cancelled
              : error is FormatException
              ? 'permission_payload_changed'
              : 'permission_resume_unavailable',
          status:
              error is AgentRunCancelledException ||
                  error is AgentPauseClaimExpiredException
              ? AgentRunStatus.cancelled
              : AgentRunStatus.failed,
        );
      } catch (cleanupError, cleanupStack) {
        debt = cleanupError;
        debtStack = cleanupStack;
        _logger.event(
          LogEvents.agentRunLifecycleCleanupDegraded,
          error: cleanupError,
          stackTrace: cleanupStack,
        );
      }
    } finally {
      _strictResumes.remove(run.id);
      owner.settle(debt, debtStack);
    }
    if (debt != null) Error.throwWithStackTrace(debt, debtStack!);
  }
}
