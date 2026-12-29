// SPDX-License-Identifier: MIT
part of '../agent_orchestrator_service.dart';

/// A passed deadline that cannot take effect must not schedule zero-delay
/// timers: every retry waits at least this long.
const _permissionRecheckFloor = Duration(seconds: 1);

/// After this many consecutive overdue observations the wait fails closed
/// instead of retrying an expiry the repository refuses to apply.
const _permissionOverdueRetryLimit = 3;

/// Owns live permission clocks, account lifetime, and safe work resumption.
extension AgentPermissionWaitDeadlines on AgentOrchestratorService {
  // Ignore our own clock writes so each observation cannot wake itself.
  String _permissionDecisionSnapshot(AgentRun? run) {
    final state = AgentPermissionState.fromRunMetadata(
      _runRepository.decodeMetadata(run?.metadata),
    ).toJson();
    for (final request in state['pending'] as List) {
      (request as Map).remove('lastObservedAt');
      request.remove('remainingAtLastObservation');
    }
    return jsonEncode(state);
  }

  /// Rechecks live waits when timers may have been suspended by the OS.
  Future<void> recheckPermissionWaits() async {
    for (final check
        in _permissionChecks.values.expand((checks) => checks).toList()) {
      await check();
    }
    await _recheckParkedPauses();
  }

  void _attachPermissionWaitLifetime(Ref? ref) {
    if (ref == null) return;
    var watcherClosed = false;
    var startupReady = false;
    var pendingRecheck = false;
    void wake() {
      if (watcherClosed) return;
      if (!startupReady) {
        pendingRecheck = true;
        return;
      }
      unawaited(
        recheckPermissionWaits().catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          _logger.event(
            LogEvents.agentRunLifecycleCleanupDegraded,
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    }

    unawaited(
      _runRepository.startupReconciliationComplete.then((_) {
        startupReady = true;
        if (pendingRecheck) wake();
      }),
    );
    final pausedRuns = _runRepository.watchActiveRuns().listen(
      (_) => wake(),
      onError: (Object error, StackTrace stackTrace) {
        _logger.event(
          LogEvents.agentRunLifecycleCleanupDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      },
    );
    ref.onDispose(() {
      watcherClosed = true;
      _parkedPauseTimer?.cancel();
      unawaited(pausedRuns.cancel());
    });
    void close() {
      for (final cancel
          in _permissionClosers.values.expand((closers) => closers).toList()) {
        cancel();
      }
    }

    ref.onDispose(close);
    ref.listen(localDataPartitionAccessProvider, (_, next) {
      if (next != LocalDataPartitionAccess.ready) close();
    });
    ref.listen(localDataIdentityProvider, (previous, next) {
      if (previous != next) close();
    });
  }

  Future<void> _pausePermissionBackground(
    AgentRun run,
    AgentRunCancellationToken token,
    List<AgentRunCancellationToken> paused,
  ) async {
    Future<void> pause(AgentRunCancellationToken owner) async {
      paused.add(owner);
      try {
        await owner.beginBackgroundApprovalWait();
      } catch (error, stackTrace) {
        // Notification copy is best effort; its failure cannot decide an
        // approval or drop the lease protecting the still-live turn.
        _logger.event(
          LogEvents.agentBackgroundProtectionDegraded,
          fields: {'operation': LogValue.token('approval_wait')},
          error: error,
          stackTrace: stackTrace,
        );
      }
    }

    // Code-cell tokens borrow their parent's protection. The registered live
    // turn is the lease owner, even when this wait uses a revocable cell token.
    final owner = _lifecycleRegistry.byRunId(run.id)?.token ?? token;
    await pause(owner);
    var parentId = run.parentRunId;
    final visited = <int>{run.id};
    while (parentId != null && visited.add(parentId)) {
      token.throwIfCancelled();
      final parent = _lifecycleRegistry.byRunId(parentId);
      if (parent == null) break;
      await pause(parent.token);
      parentId = (await _runRepository.getRun(parentId)).parentRunId;
    }
  }

  Future<void> _cancelExpiredLiveRuns() async {
    for (final entry in _lifecycleRegistry.activeEntries) {
      if (!entry.token.accountWritesAllowed) continue;
      final stored = await _runRepository.getRun(entry.runId);
      if (_runRepository.decodeMetadata(
            stored.metadata,
          )[AgentRunLifecycle.statusReason] ==
          AgentRunLifecycle.permissionWaitExpired) {
        entry.token.cancel();
      }
    }
  }

  Future<BackgroundStreamingLease?> _acquirePermissionResumeLease(
    String syncId,
    String modelName,
    int? conversationId,
  ) async {
    _requireAccountWrite();
    try {
      return await _backgroundStreamingService?.call().acquireStreamingLease(
        key: 'agent:$syncId',
        modelName: modelName,
        conversationId: conversationId,
      );
    } catch (error, stackTrace) {
      _logger.event(
        LogEvents.agentBackgroundProtectionDegraded,
        fields: {'operation': LogValue.token('resume')},
        error: error,
        stackTrace: stackTrace,
      );
      return null;
    }
  }

  Future<void> _resumeAfterPermission(
    int runId,
    AgentRunCancellationToken token, {
    AgentPermissionRequest? waitingRequest,
  }) async {
    token.throwIfCancelled();
    final identity = token.localDataIdentity;
    final barrier = token.admissionBarrier;
    if (identity != null && barrier != null) {
      barrier.acquire(identity).release();
    }
    await _runRepository.expirePermissionWaitIfActive(
      id: runId,
      waitingRequest: waitingRequest,
      clock: _permissionClock,
      canWrite: () => token.accountWritesAllowed,
    );
    await _cancelExpiredLiveRuns();
    final run = await _runRepository.getRun(runId);
    token.throwIfCancelled();
    if (run.status != AgentRunStatus.running &&
        run.status != AgentRunStatus.queued) {
      throw const AgentRunCancelledException();
    }
    await token.resumeBackgroundLease();
    await _runRepository.expirePermissionWaitIfActive(
      id: runId,
      waitingRequest: waitingRequest,
      clock: _permissionClock,
      canWrite: () => token.accountWritesAllowed,
    );
    await _cancelExpiredLiveRuns();
    final resumed = await _runRepository.getRun(runId);
    token.throwIfCancelled();
    if (resumed.status != AgentRunStatus.running &&
        resumed.status != AgentRunStatus.queued) {
      token.cancel();
      await token.releaseBackgroundLease();
      throw const AgentRunCancelledException();
    }
    if (identity != null && barrier != null) {
      barrier.acquire(identity).release();
    }
  }

  Future<_PermissionWaitOutcome> _waitForPermission({
    required AgentRun run,
    required AgentCapabilityDefinition definition,
    required AgentPermissionCategory category,
    required AgentRunCancellationToken token,
    required ToolCall toolCall,
    String? scope,
  }) async {
    final value = Zone.current[runtimePermissionWaitObserverZoneKey];
    final observer = value is void Function(bool) ? value : null;
    try {
      observer?.call(true);
      final invocation =
          Zone.current[_runtimeV2InvocationKey] as _RuntimeV2Invocation?;
      if (invocation != null) {
        await _acquirePauseOwner(run.id, invocation, token);
      }
      token.throwIfCancelled();
      final outcome = await _waitForPermissionObserved(
        run: await _runRepository.getRun(run.id),
        definition: definition,
        category: category,
        token: token,
        toolCall: toolCall,
        scope: scope,
      );
      // Once permission is decided, retire this exact continuation before
      // effects start. A crash cannot replay an uncertain effect; nested RPCs
      // can now acquire the one durable slot for their own approval.
      await _deleteInvocationPause(run.id, toolCall, token);
      if (invocation != null) _releasePauseOwner(run.id, invocation);
      return outcome;
    } finally {
      // Setup, the actual wait and all registered cleanup join before leaving
      // the observation. A setup/observer failure cannot detach a live wait.
      observer?.call(false);
    }
  }

  Future<_PermissionWaitOutcome> _waitForPermissionObserved({
    required AgentRun run,
    required AgentCapabilityDefinition definition,
    required AgentPermissionCategory category,
    required AgentRunCancellationToken token,
    required ToolCall toolCall,
    String? scope,
  }) async {
    var waitingRequest = AgentPermissionState.fromRunMetadata(
      _runRepository.decodeMetadata(run.metadata),
    ).pendingFor(category, scope: scope);
    await _setProgress(run.id, AgentOrchestratorProgress.waitingForPermission);
    _requireAccountWrite();
    final step = await _runRepository.createNextStep(
      runId: run.id,
      title: AgentOrchestratorProgress.waitingForPermission,
      detail: category.jsonName,
      capability: definition.name,
      status: AgentRunStepStatus.running,
      input: _orchestratorSummary(
        action: AgentOrchestratorProgress.waitingForPermission,
        capability: definition.name,
        fields: {'category': category.jsonName},
      ),
      markStarted: true,
    );
    token.currentStepId = step.id;

    final invocation =
        Zone.current[_runtimeV2InvocationKey] as _RuntimeV2Invocation?;
    final continuation = invocation?.continuation();
    if (waitingRequest != null && continuation != null) {
      final arguments = toolCall.arguments;
      final argumentDigest = AgentPauseRepository.digestArguments(arguments);
      final requestScope = waitingRequest.scope;
      final pause = AgentPauseRecord(
        runId: run.id,
        accountNamespace: AgentPauseRepository.namespaceFor(
          token.localDataIdentity ?? _runRepository.localDataIdentity,
        ),
        capability: definition.name,
        arguments: arguments,
        argumentsDigest: argumentDigest,
        payloadDigest:
            requestScope != null &&
                RegExp(r'^[0-9a-f]{64}$').hasMatch(requestScope)
            ? requestScope
            : argumentDigest,
        permissionCategory: category.jsonName,
        permissionScope: requestScope,
        deadline: waitingRequest.expiresAt,
        stepId: step.id,
        toolCallId: toolCall.id,
        continuation: continuation,
      );
      final saved = await _runRepository.pauses.saveIfOwned(
        pause,
        expected: invocation?.pause,
        canWrite: () => token.accountWritesAllowed && _canWrite(),
      );
      if (!saved) {
        _logger.event(
          LogEvents.agentRuntimeObservationDegraded,
          fields: asyncFailureFields(
            const AgentRunCancelledException(),
            source: 'permission_wait_deadline',
            operation: 'save_permission_pause_owner_changed',
            category: 'agent',
          ),
        );
        // Refuse this invocation, not the run: terminalizing the run would
        // fire its cleanup trigger and delete the foreign owner's pause.
        throw const AgentRunCancelledException();
      }
      invocation?.pause = pause;
    }

    final pausedBackground = <AgentRunCancellationToken>[];
    final syncId = run.syncId ?? run.id.toString();
    Timer? timeout;
    Timer? deadlineTimer;
    bool closed = false;
    Future<void>? checking;
    StreamSubscription<AgentRun?>? subscription;
    final completer = Completer<Object>();

    void complete(_PermissionWaitOutcome outcome) {
      if (!completer.isCompleted) {
        completer.complete(outcome);
      }
    }

    void completeError(Object error, StackTrace stackTrace) {
      if (!completer.isCompleted) {
        completer.complete((error, stackTrace));
      }
    }

    late final Future<void> Function() check;
    var overdueObservations = 0;
    Future<void> inspect() async {
      token.throwIfCancelled();
      if (closed || completer.isCompleted) return;
      await _runRepository.expirePermissionWaitIfActive(
        id: run.id,
        waitingRequest: waitingRequest,
        clock: _permissionClock,
        canWrite: () => token.accountWritesAllowed,
      );
      await _cancelExpiredLiveRuns();
      final updated = await _runRepository.getRun(run.id);
      token.throwIfCancelled();
      if (closed || completer.isCompleted) return;
      if (updated.status != AgentRunStatus.running &&
          updated.status != AgentRunStatus.queued) {
        token.cancel();
        throw const AgentRunCancelledException();
      }
      final decoded = _runRepository.decodeMetadataWithValidity(
        updated.metadata,
      );
      final permissions =
          decoded.isMalformed ||
              !decoded.metadata.containsKey(agentPermissionsMetadataKey)
          ? AgentPermissionState.failClosed()
          : AgentPermissionState.fromRunMetadata(decoded.metadata);
      waitingRequest =
          permissions.pendingFor(category, scope: scope) ?? waitingRequest;
      final decision = scope == null
          ? permissions.decisionFor(category)
          : permissions.decisionForScope(category, scope);
      if (decision == AgentPermissionDecision.allow) {
        complete(_PermissionWaitOutcome.allow);
      } else if (decision == AgentPermissionDecision.deny) {
        complete(_PermissionWaitOutcome.deny);
      }
      deadlineTimer?.cancel();
      if (completer.isCompleted) return;
      // Bounded wall-clock checks handle clock jumps without extending expiry.
      var remaining = const Duration(minutes: 1);
      final currentRequest = waitingRequest;
      if (currentRequest != null) {
        final until = currentRequest.expiresAt.difference(_permissionClock());
        if (until < remaining) remaining = until;
      }
      for (final request in permissions.pendingRequests) {
        final until = request.expiresAt.difference(_permissionClock());
        if (until < remaining) remaining = until;
      }
      if (remaining > Duration.zero) {
        overdueObservations = 0;
      } else if (++overdueObservations >= _permissionOverdueRetryLimit) {
        // The deadline passed yet expiry did not take (a write it cannot
        // make, or a run it cannot reach): end the wait instead of retrying.
        token.cancel();
        throw const AgentRunCancelledException();
      }
      // Never schedule a zero-delay recheck: an overdue wait would spin.
      if (remaining < _permissionRecheckFloor) {
        remaining = _permissionRecheckFloor;
      }
      deadlineTimer = _permissionTimer(remaining, () {
        unawaited(check());
      });
    }

    var recheck = false;
    check = () {
      if (checking != null) {
        recheck = true;
        return checking!;
      }
      Future<void> drain() async {
        do {
          recheck = false;
          await inspect();
        } while (recheck && !closed && !completer.isCompleted);
      }

      checking = drain()
          .catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              error is TimeoutException
                  ? LogEvents.agentRuntimeObservationTimedOut
                  : LogEvents.agentRuntimeObservationDegraded,
              fields: asyncFailureFields(
                error,
                source: 'permission_wait_deadline',
                operation: 'wait_for_permission_observed',
                category: 'agent',
              ),
            );
            return completeError(error, stackTrace);
          })
          .whenComplete(() {
            checking = null;
          });
      return checking!;
    };

    void close() {
      closed = true;
      timeout?.cancel();
      deadlineTimer?.cancel();
      token.cancel();
      completeError(const AgentRunCancelledException(), StackTrace.current);
    }

    final closeHandle = close;

    try {
      if (_permissionWaitTimeout > Duration.zero) {
        timeout = _permissionTimer(_permissionWaitTimeout, () {
          if (token.isCancelled) return;
          _logger.event(
            LogEvents.agentCapabilityPermissionObserved,
            fields: {
              'name': LogValue.token(definition.name),
              'category': LogValue.name(category),
              'state': LogValue.token('still_waiting'),
              'durationMs': LogValue.elapsed(_permissionWaitTimeout),
            },
          );
        });
      }
      (_permissionChecks[run.id] ??= {}).add(check);
      (_permissionClosers[run.id] ??= {}).add(closeHandle);
      subscription = _runRepository
          .watchRunBySyncId(syncId)
          .distinct(
            (before, after) =>
                before?.status == after?.status &&
                _permissionDecisionSnapshot(before) ==
                    _permissionDecisionSnapshot(after),
          )
          .listen(
            (_) => unawaited(check()),
            onError: (Object error, StackTrace stack) {
              AppLogger.instance.event(
                error is TimeoutException
                    ? LogEvents.agentRuntimeObservationTimedOut
                    : LogEvents.agentRuntimeObservationDegraded,
                fields: asyncFailureFields(
                  error,
                  source: 'permission_wait_deadline',
                  operation: 'wait_for_permission_observed',
                  category: 'agent',
                ),
              );
              return completeError(error, stack);
            },
            onDone: close,
            cancelOnError: true,
          );
      await _pausePermissionBackground(run, token, pausedBackground);
      await check();

      final outcome = await Future.any<Object>([
        completer.future,
        token.cancelled.then<Object>(
          (_) => (const AgentRunCancelledException(), StackTrace.current),
        ),
      ]);
      if (outcome is! _PermissionWaitOutcome) {
        final (error, stackTrace) = outcome as (Object, StackTrace);
        Error.throwWithStackTrace(error, stackTrace);
      }
      await _resumeAfterPermission(
        run.id,
        token,
        waitingRequest: waitingRequest,
      );
      await _completePermissionWaitStep(
        stepId: step.id,
        definition: definition,
        category: category,
        outcome: outcome,
      );
      return outcome;
    } finally {
      closed = true;
      timeout?.cancel();
      deadlineTimer?.cancel();
      if (_permissionChecks[run.id]?.remove(check) ?? false) {
        if (_permissionChecks[run.id]!.isEmpty) {
          _permissionChecks.remove(run.id);
        }
      }
      if (_permissionClosers[run.id]?.remove(closeHandle) ?? false) {
        if (_permissionClosers[run.id]!.isEmpty) {
          _permissionClosers.remove(run.id);
        }
      }
      await subscription?.cancel();
      await checking;
      for (final paused in pausedBackground.reversed) {
        try {
          await paused.endBackgroundApprovalWait();
        } catch (error, stackTrace) {
          _logger.event(
            LogEvents.agentBackgroundProtectionDegraded,
            fields: {'operation': LogValue.token('approval_end')},
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
      if (token.accountWritesAllowed) {
        final stored = await _runRepository.getRun(run.id);
        if (token.accountWritesAllowed &&
            (token.isCancelled ||
                _runRepository.decodeMetadata(
                      stored.metadata,
                    )[AgentRunLifecycle.statusReason] ==
                    AgentRunLifecycle.permissionWaitExpired)) {
          await _runRepository.updateStepIfActive(
            id: step.id,
            status: AgentRunStepStatus.skipped,
            markCompleted: true,
          );
          // A cell can expire while its run stays live. Retire only this wait's
          // request and saved continuation, without changing permission policy.
          final request = waitingRequest;
          if (request != null && token.accountWritesAllowed) {
            await _runRepository.updateActiveRunMetadata(
              id: run.id,
              update: (metadata) {
                if (!token.accountWritesAllowed) return null;
                final state = AgentPermissionState.fromRunMetadata(metadata);
                final pending = state.pendingRequests
                    .where(
                      (candidate) =>
                          candidate.category != request.category ||
                          candidate.scope != request.scope ||
                          candidate.requestedAt != request.requestedAt,
                    )
                    .toList();
                final json = state.toJson();
                json['pending'] = pending.map((item) => item.toJson()).toList();
                metadata[agentPermissionsMetadataKey] = json;
                return metadata;
              },
            );
          }
          if (token.accountWritesAllowed) {
            final pause = await _runRepository.pauses.get(run.id);
            if (token.accountWritesAllowed && pause?.stepId == step.id) {
              await _runRepository.pauses.deleteIfOwned(
                pause!,
                canWrite: () => token.accountWritesAllowed && _canWrite(),
              );
            }
            final current = await _runRepository.getRun(run.id);
            if (token.accountWritesAllowed &&
                current.progressLabel ==
                    AgentOrchestratorProgress.waitingForPermission &&
                !_permissionChecks.containsKey(run.id) &&
                AgentPermissionState.fromRunMetadata(
                  _runRepository.decodeMetadata(current.metadata),
                ).pendingRequests.isEmpty) {
              await _runRepository.updateRun(
                id: run.id,
                clearProgressLabel: true,
              );
            }
          }
        }
      }
      token.finishStep(step.id);
    }
  }

  Future<void> _completePermissionWaitStep({
    required int stepId,
    required AgentCapabilityDefinition definition,
    required AgentPermissionCategory category,
    required _PermissionWaitOutcome outcome,
  }) async {
    final status = outcome == _PermissionWaitOutcome.allow
        ? AgentRunStepStatus.completed
        : AgentRunStepStatus.skipped;
    _requireAccountWrite();
    await _runRepository.updateStepIfActive(
      id: stepId,
      status: status,
      output: _orchestratorSummary(
        action: AgentOrchestratorProgress.waitingForPermission,
        capability: definition.name,
        status: status,
        fields: {
          'category': category.jsonName,
          'permissionDecision': outcome.name,
        },
      ),
      markCompleted: true,
    );
  }
}
