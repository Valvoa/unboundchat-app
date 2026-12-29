// SPDX-License-Identifier: MIT
part of 'agent_runtime_facade_impl.dart';

void _observeRuntimeCompletion(Future<void> completion, String phase) {
  unawaited(
    completion.then<void>(
      (_) {},
      onError: (Object error, StackTrace stack) {
        AppLogger.instance.event(
          agentOrchestratorFailureEvent(error),
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentOrchestratorFailed,
            ),
            'phase': LogValue.token(phase),
          },
          error: error,
          stackTrace: stack,
        );
      },
    ),
  );
}

/// A synchronous owner exists even before bootstrap has created a run.
final class _RuntimeStartReservation {
  _RuntimeStartReservation() {
    _observeRuntimeCompletion(completion.future, 'startup_cleanup');
    _observeRuntimeCompletion(runCompletion.future, 'run_cleanup');
  }
  final cancelled = Completer<void>();
  final completion = Completer<void>();
  final runCompletion = Completer<void>();
  bool registered = false;
  AgentRunCancellationToken? token;
  PrivacyPolicyRequest? privacyPolicy;
  int? assistantId;
  bool handedOff = false;

  /// Copies a replay imported; deleted again unless its resend is accepted.
  final resendImports =
      <({WorkspaceScopeBinding scope, WorkspaceEntry entry})>[];

  void cancel() {
    if (!cancelled.isCompleted) cancelled.complete();
    token?.cancel();
  }

  void requireCurrent() {
    if (cancelled.isCompleted) throw const AgentRunCancelledException();
    token?.throwIfCancelled();
    privacyPolicy?.requireCurrent();
  }

  AgentRunCancellationToken bind(AgentRunCancellationToken value) {
    token = value;
    if (cancelled.isCompleted) value.cancel();
    return value;
  }

  /// Read-only waits may be abandoned; their late errors remain observed.
  Future<T> read<T>(Future<T> future) {
    requireCurrent();
    return Future.any<T>([
      future,
      cancelled.future.then<T>((_) => throw const AgentRunCancelledException()),
      if (token case final token?)
        token.cancelled.then<T>(
          (_) => throw const AgentRunCancelledException(),
        ),
    ]).then((value) {
      requireCurrent();
      return value;
    });
  }
}

extension _RuntimeTurnOwnership on AgentRuntimeFacadeImpl {
  Future<RuntimeSendResult> _sendWithStartup(
    RuntimeSendRequest request, {
    bool queuedInput = false,
  }) async {
    var transferred = false;
    try {
      final result = await _withStartup(
        request.conversationId,
        request.identity,
        (start) => _send(request, start, queuedInput: queuedInput),
      );
      transferred = result.status == RuntimeSendStatus.started;
      return result;
    } finally {
      // Refusals and queued steers never acquire this hold. A started run
      // releases or promotes it through its cancellation token instead.
      if (!transferred) request.admissionReservation?.release();
    }
  }

  /// A fresh send whose files could not be stored leaves nothing behind.
  /// Cleanup errors reach the startup reporter as `turn_prepare`.
  Future<RuntimeSendResult> _dropFailedSend(
    RuntimeSendRequest request,
    int userMessageId,
    int? projectId,
    List<SessionContentPart> parts,
  ) async {
    if (request.existingUserMessageId != null) {
      return RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
        userMessageId: userMessageId,
      );
    }
    // The chat's own delete: sync tombstone, attachment rows, and never a
    // workspace-owned blob.
    await messages.deleteMessage(userMessageId);
    final scope = WorkspaceScopeBinding(
      conversationId: request.conversationId,
      projectId: projectId,
    );
    for (final part in parts) {
      final file = switch (part) {
        SessionImagePart(:final file) ||
        SessionAttachmentPart(:final file) => file,
        _ => null,
      };
      if (file == null) continue;
      // Only this call's copies, by exact lifetime and revision.
      await files.delete(
        scope,
        file.path,
        actor: WorkspaceActor.user,
        expectation: WorkspaceFileExpectation.revision(
          file.revision!,
          fileUuid: file.fileUuid,
        ),
      );
    }
    return const RuntimeSendResult(status: RuntimeSendStatus.persistenceFailed);
  }

  Future<bool> _budgetBlocksStartup(
    RuntimeSendRequest request,
    _RuntimeStartReservation start,
  ) async {
    final admission = request.admissionReservation;
    final invalidAdmission =
        admission != null &&
        (admission.identity != request.identity ||
            !admission.isActive ||
            admission.isDispatched);
    if (invalidAdmission ||
        await start.read(
          admission != null && budgetBlockedForAdmission != null
              ? budgetBlockedForAdmission!(admission)
              : budgetBlocked(),
        )) {
      AppLogger.instance.event(
        LogEvents.agentOrchestratorRunBlocked,
        fields: {
          'phase': LogValue.token('startup_budget_blocked'),
          'conversationId': LogValue.count(request.conversationId),
          'adopted': LogValue.flag(request.adoptExistingUserMessage),
        },
      );
      return true;
    }
    return false;
  }

  Future<RuntimeSendResult> _withStartup(
    int conversationId,
    LocalDataIdentity identity,
    Future<RuntimeSendResult> Function(_RuntimeStartReservation) action,
  ) async {
    LocalDataWorkAdmissionLease? admission;
    void Function()? removeCloseHook;
    final start = _RuntimeStartReservation();
    try {
      if (_disposed) throw const LocalDataWorkAdmissionException();
      barrier.requireGeneration(identity, _graphGeneration);
      admission = barrier.acquire(identity);
      removeCloseHook = barrier.addCloseHook(() {
        start.cancel();
        return start.completion.future;
      });
      if (_starting.containsKey(conversationId)) {
        return const RuntimeSendResult(
          status: RuntimeSendStatus.persistenceFailed,
        );
      }
      _starting[conversationId] = start;
      admission.release();
      admission = null;
      return await action(start);
    } on AiTransferAdmissionException catch (error, stackTrace) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('privacy_admission'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return RuntimeSendResult(
        status: RuntimeSendStatus.blockedConsent,
        admissionFailure: error.reason,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('turn_prepare'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return const RuntimeSendResult(
        status: RuntimeSendStatus.persistenceFailed,
      );
    } finally {
      await _discardResendImports(start);
      var cleaned = true;
      try {
        final token = start.token;
        if (!start.handedOff) {
          final cancelled =
              start.cancelled.isCompleted || token?.isCancelled == true;
          if (start.assistantId case final id?) {
            await _finishVisibleRow(
              id,
              status: cancelled
                  ? MessageStatus.cancelled
                  : MessageStatus.failed,
              phase: 'turn_prepare',
            );
          }
          if (token != null) {
            await runs.markRunTerminalIfActive(
              id: token.runId,
              status: cancelled
                  ? AgentRunStatus.cancelled
                  : AgentRunStatus.failed,
              metadataPatch: {AgentRunLifecycle.statusReason: 'startup_failed'},
            );
            contexts.unbind(token.runId);
            await token.releaseBackgroundLease();
          }
        }
      } catch (error, stack) {
        cleaned = false;
        AppLogger.instance.event(
          agentOrchestratorFailureEvent(error),
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentOrchestratorFailed,
            ),
            'phase': LogValue.token('startup_cleanup'),
          },
          error: error,
          stackTrace: stack,
        );
        if (!start.runCompletion.isCompleted) {
          start.runCompletion.completeError(error, stack);
        }
        if (!start.completion.isCompleted) {
          start.completion.completeError(error, stack);
        }
      } finally {
        if (cleaned && identical(_starting[conversationId], start)) {
          _starting.remove(conversationId);
        }
        if (cleaned) removeCloseHook?.call();
        admission?.release();
        if (!start.handedOff && !start.runCompletion.isCompleted) {
          start.runCompletion.complete();
        }
        if (!start.completion.isCompleted) start.completion.complete();
        _retireObservation(conversationId);
        onWorkSettled?.call();
      }
    }
  }

  Future<void> _registerPreparedOwner(
    _RuntimeStartReservation start,
    RuntimeTurnScope scope,
  ) async {
    await gateway.registerTurn(scope, start.runCompletion.future);
    start.registered = true;
    start.requireCurrent();
    // A direct cancel may have settled the row before bootstrap returned its
    // scope. Register first, then reject that durable terminal state; every
    // cancellation during the fresh read now also reaches the captured token.
    final persisted = await start.read(runs.getRun(scope.run.id));
    if (persisted.isDeleted ||
        {
          AgentRunStatus.cancelled,
          AgentRunStatus.completed,
          AgentRunStatus.failed,
        }.contains(persisted.status)) {
      start.cancel();
      throw const AgentRunCancelledException();
    }
  }

  /// Registers cancellation before startup waits and settles after persistence.
  Future<bool> _startOwnedTurn(
    _ActiveRuntimeTurn active,
    int assistantId,
    FrozenPrompt prompt, {
    required Future<TurnRequest> Function() build,
    bool registered = false,
    String? titleUserText,
    Future<void> Function()? beforeStart,
  }) async {
    final token = active.scope.token;
    try {
      active.removeCloseHook = barrier.addCloseHook(() {
        token.cancel();
        return active.completion.future;
      });
      if (!registered) {
        await gateway.registerTurn(active.scope, active.completion.future);
      }
      token.throwIfCancelled();
      // Future.any observes the late lookup's error as well as its success.
      // This race is only for preparing a request, never for provider effects.
      final request = await Future.any<TurnRequest>([
        build(),
        token.cancelled.then<TurnRequest>(
          (_) => throw const AgentRunCancelledException(),
        ),
      ]);
      token.throwIfCancelled();
      if (!token.accountWritesAllowed) {
        throw const AgentRunCancelledException();
      }
      // A cancelled late acquisition releases its resource inside the token.
      await Future.any<void>([
        token.resumeBackgroundLease(),
        token.cancelled.then<void>(
          (_) => throw const AgentRunCancelledException(),
        ),
      ]);
      token.throwIfCancelled();
      // The acceptance callback checks cancellation inside its transaction.
      // After it commits, cancellation belongs to the accepted turn's loop.
      if (beforeStart != null) await beforeStart();
      TurnWorkBudget.begin(
        active.scope,
        request.policy,
        now: now,
        runs: runs,
        timer: budgetTimer,
      ).facadeOwned = true;
      final handle = loop.start(request);
      active.handle = handle;
      unawaited(
        _followTurn(active, assistantId, prompt, titleUserText: titleUserText),
      );
      return true;
    } catch (error, stackTrace) {
      final cancelled = token.isCancelled;
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: {
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
          'phase': LogValue.token('turn_startup'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      try {
        await _finishVisibleRow(
          assistantId,
          status: cancelled ? MessageStatus.cancelled : MessageStatus.failed,
          phase: 'turn_startup',
        );
        await runs.markRunTerminalIfActive(
          id: active.scope.run.id,
          status: cancelled ? AgentRunStatus.cancelled : AgentRunStatus.failed,
          metadataPatch: {
            AgentRunLifecycle.statusReason: cancelled
                ? 'user_cancelled'
                : 'startup_failed',
          },
        );
        await token.releaseBackgroundLease();
      } catch (cleanupError, cleanupStack) {
        AppLogger.instance.event(
          agentOrchestratorFailureEvent(cleanupError),
          fields: {
            ...failureReasonFields(
              cleanupError,
              fallbackCode: AppErrorCode.agentOrchestratorFailed,
            ),
            'phase': LogValue.token('turn_startup_cleanup'),
          },
          error: cleanupError,
          stackTrace: cleanupStack,
        );
        if (!active.completion.isCompleted) {
          active.completion.completeError(cleanupError, cleanupStack);
        }
        active.steering.close();
        contexts.unbind(active.scope.run.id);
        _publish(
          RuntimeTurnState(
            conversationId: active.state.conversationId,
            active: false,
            lastStopReason: TurnStopReason.persistenceFailed,
          ),
        );
        return false;
      }
      if (identical(_active[active.state.conversationId], active)) {
        _active.remove(active.state.conversationId);
      }
      active.steering.close();
      contexts.unbind(active.scope.run.id);
      active.removeCloseHook?.call();
      _publish(
        RuntimeTurnState(
          conversationId: active.state.conversationId,
          active: false,
          lastStopReason: cancelled
              ? TurnStopReason.cancelled
              : TurnStopReason.persistenceFailed,
        ),
      );
      if (!active.completion.isCompleted) active.completion.complete();
      onWorkSettled?.call();
      return false;
    }
  }
}
