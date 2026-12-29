// SPDX-License-Identifier: MIT
part of 'agent_runtime_facade_impl.dart';

extension _RuntimeTurnWatchdog on AgentRuntimeFacadeImpl {
  Future<void> _followTurn(
    _ActiveRuntimeTurn active,
    int assistantId,
    FrozenPrompt prompt, {
    String? titleUserText,
  }) async {
    final budget = TurnWorkBudget.forTurn(active.scope)!;
    final finished = await Future.any<bool>([
      _followTurnOwned(
        active,
        assistantId,
        prompt,
        titleUserText: titleUserText,
      ).then((_) => true),
      budget.watchdog.then((_) => false),
    ]);
    if (finished) {
      budget.end(
        active.state.lastStopReason ?? TurnStopReason.persistenceFailed,
      );
      await _closeTrace(active);
      return;
    }
    // Fence synchronously, before any storage awaits. Every late event and
    // post-await continuation must consult this owner before publishing.
    active.fenced = true;
    budget.fenced = true;
    budget.stopWork();
    active.scope.token.cancel();
    active.handle?.cancel();
    final answer = active.deliveredAnswer;
    final text = watchdogStopText(answer, budget, localizations());
    final conversationId = active.state.conversationId;
    active.state = RuntimeTurnState(
      conversationId: conversationId,
      active: false,
      runId: active.scope.run.id,
      runSyncId: active.scope.run.syncId,
      streamingText: text,
      lastStopReason: TurnStopReason.watchdogSettled,
    );
    _publish(active.state);
    if (identical(_active[conversationId], active)) {
      _active.remove(conversationId);
    }
    active.steering.close();
    contexts.unbind(active.scope.run.id);
    AppLogger.instance.event(
      LogEvents.agentRuntimeWatchdogTimedOut,
      fields: {
        'activeMs': LogValue.elapsed(budget.active),
        'stage': LogValue.token(budget.stage),
      },
    );
    active.scope.trace.record(
      AgentTraceKind.gap,
      status: AgentTraceStatus.unknown,
      data: {'reason': 'watchdog_fenced_late_work'},
    );
    active.scope.trace.record(
      AgentTraceKind.delivery,
      status: AgentTraceStatus.timeout,
      data: {
        'answerChars': text.length,
        'delivered': true,
        'stage': 'watchdog',
      },
    );
    // These are independent: a stuck metadata writer cannot stop the answer
    // row, and a stuck row writer cannot keep the visible owner alive.
    await Future.wait([
      boundedOr<void>(
        _finishVisibleRow(
          assistantId,
          text: text,
          status: MessageStatus.failed,
          phase: 'watchdog',
        ),
        fallback: null,
        within: const Duration(seconds: 5),
        onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
      ),
      boundedOr<void>(
        () async {
          if (!active.scope.token.accountWritesAllowed) return;
          // The loop may already have saved a terminal run before optional
          // bookkeeping hung. Preserve its metadata and still expose the stop.
          await runs.updateMetadata(
            id: active.scope.run.id,
            update: (metadata) => {
              ...metadata,
              AgentRunLifecycle.statusReason:
                  TurnStopReason.watchdogSettled.name,
              'lastStage': budget.stage,
            },
          );
          await runs.markRunTerminalIfActive(
            id: active.scope.run.id,
            status: AgentRunStatus.failed,
            resultMarkdown: text,
            metadataPatch: {
              AgentRunLifecycle.statusReason:
                  TurnStopReason.watchdogSettled.name,
            },
          );
          await runs.updateRun(id: active.scope.run.id, resultMarkdown: text);
        }(),
        fallback: null,
        within: const Duration(seconds: 5),
        onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
      ),
      boundedOr<void>(
        sessions.patchSession(
          active.scope.session.id,
          AgentSessionStatePatch(
            clearActiveTurn: true,
            stateUpdates: {_resumableRunKey: active.scope.run.syncId},
          ),
        ),
        fallback: null,
        within: const Duration(seconds: 5),
        onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
      ),
    ]);
    budget.end(TurnStopReason.watchdogSettled);
    _releaseFollower(active);
    await _closeTrace(active);
  }

  void _releaseFollower(_ActiveRuntimeTurn active) {
    if (active.followerReleased) return;
    active.refreshFreeTierStatusOnce();
    active.followerReleased = true;
    final conversationId = active.state.conversationId;
    _liveFollowers.remove(active);
    final count = _following[conversationId] ?? 0;
    if (count <= 1) {
      _following.remove(conversationId);
    } else {
      _following[conversationId] = count - 1;
    }
    active.removeCloseHook?.call();
    if (!active.completion.isCompleted) active.completion.complete();
    _retireObservation(conversationId);
    onWorkSettled?.call();
  }

  Future<void> _closeTrace(_ActiveRuntimeTurn active) =>
      !active.scope.trace.enabled
      ? Future<void>.value()
      : boundedOr<void>(
          bootstrap.traceWriter.close(active.scope.trace.runId),
          fallback: null,
          within: const Duration(seconds: 2),
          onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
        );
}
