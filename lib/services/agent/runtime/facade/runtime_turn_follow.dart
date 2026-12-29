// SPDX-License-Identifier: MIT
part of 'agent_runtime_facade_impl.dart';

final _observedUrlDigestPattern = RegExp(r'^[0-9a-f]{32}$');

/// Carries the admitted model and client through deferred title generation.
typedef RuntimeTitleGeneration =
    Future<void> Function(
      int conversationId,
      String userMessage,
      ({UnifiedModel model, AgentModelService client}) recipient,
      AiTransferConsentOperation? transferOperation,
      GenerationAdmissionReservation? parentAdmission,
      PrivacyPolicyRequest privacyPolicy,
      bool Function() requestIsCurrent,
      Future<void> cancellationSignal,
    );

/// How a finished turn's run record is stored.
///
/// [statusReason] is what the terminal write stores; it names a provider
/// refusal when there was one. [stopReason] is the plain reason the
/// completion fallbacks store when that write could not be confirmed.
typedef RuntimeTurnTerminal = ({
  AgentRunStatus status,
  String statusReason,
  String stopReason,
});

/// The text of a rate-limited turn. A direct Google or OpenAI [limit] names
/// the provider, the next step and any wait; without one it stays general.
String _rateLimitedNotice(AppLocalizations l10n, ProviderRateLimit? limit) {
  if (limit == null) return l10n.agentFailureRateLimitedNotice;
  final provider = providerFailoverBrandName(limit.provider.name);
  final status = '${limit.statusCode}';
  final wait = limit.wait ?? Duration.zero;
  if (wait <= Duration.zero) return l10n.providerRateLimited(provider, status);
  // Rounded up, so the shown wait is never shorter than the provider asked.
  final seconds = (wait.inMicroseconds / Duration.microsecondsPerSecond).ceil();
  return l10n.providerRateLimitedWait(
    provider,
    status,
    seconds < 60
        ? l10n.secondsFormat(seconds)
        : l10n.minutes((seconds / 60).ceil()),
  );
}

/// Decides the stored status and reason of a finished turn's run, so every
/// place that writes the terminal record stores the same answer.
RuntimeTurnTerminal runtimeTurnTerminal(TurnOutcome outcome) {
  final reason = outcome.reason;
  // A closing that ran out of time without a model answer delivered only the
  // canned line. The chat row keeps it as sent, but the run is stored as the
  // no-answer stop that every build since 1.5.170 already reads.
  if (outcome.closing == TurnClosing.canned &&
      (reason == TurnStopReason.budgetExhausted ||
          reason == TurnStopReason.timeCapSummary)) {
    final noAnswer = TurnStopReason.timeCapNoSummary.name;
    return (
      status: AgentRunStatus.failed,
      statusReason: noAnswer,
      stopReason: noAnswer,
    );
  }
  final status = switch (reason) {
    TurnStopReason.completed ||
    TurnStopReason.iterationCapSummary ||
    TurnStopReason.timeCapSummary ||
    TurnStopReason.budgetExhausted => AgentRunStatus.completed,
    TurnStopReason.cancelled => AgentRunStatus.cancelled,
    _ => AgentRunStatus.failed,
  };
  // The app's own credential: the person has no key to check.
  final statusReason = outcome.freeTierAuthFailure
      ? 'freeTierAppVerificationFailed'
      : outcome.errorCode == AppErrorCode.agentModelAuthFailed
      ? 'apiKeyRejected'
      : outcome.errorCode == AppErrorCode.providerModelNotFound
      ? 'modelUnavailable'
      : outcome.errorCode == AppErrorCode.providerFreeTierBadRequest
      ? 'freeTierRejected'
      // Nothing was condensed; the banner says what to do instead.
      : outcome.freeTierContextLimit
      ? 'freeTierContextOverflow'
      // A provider refusal is final, not a model that went quiet
      // through retries; the banner must not claim it retried.
      : reason == TurnStopReason.modelFailed &&
            outcome.errorCode == AppErrorCode.providerInvalidRequest
      ? 'invalidRequest'
      : reason.name;
  return (status: status, statusReason: statusReason, stopReason: reason.name);
}

extension _RuntimeTurnFollowing on AgentRuntimeFacadeImpl {
  /// Queues a handed-off steer on the chat's running turn under its own
  /// persisted row, so the input is neither shown twice nor imported again.
  Future<bool> _steerHandedOffRow(RuntimeSendRequest request) async {
    final active = _active[request.conversationId];
    if (active == null) return false;
    final user = await messages.getMessage(request.existingUserMessageId!);
    return user != null &&
        !user.isDeleted &&
        user.conversationId == request.conversationId &&
        user.role == MessageRole.user &&
        active.steering.push(
          request.text,
          chatMessageId: user.id,
          plainWebSearch: request.plainWebSearch,
        );
  }

  Future<void> _followTurnOwned(
    _ActiveRuntimeTurn active,
    int assistantId,
    FrozenPrompt prompt, {
    String? titleUserText,
  }) async {
    final conversationId = active.state.conversationId;
    _following.update(conversationId, (count) => count + 1, ifAbsent: () => 1);
    _liveFollowers.add(active);
    var titleStarted = false;
    TurnStopReason? deliveredReason;
    RuntimeTurnTerminal? deliveredTerminal;
    String? deliveredText;
    var bookkeepingStep = 'visible_row';
    Future<void>? titleCompletion;
    final streamingText = _RuntimeTextBuffer(active.state.streamingText);
    final reasoningText = _RuntimeTextBuffer(active.state.reasoningText);
    // The live buffer holds only the current model call; the finished row
    // keeps every call's reasoning, as a legacy chat reply keeps its own.
    final turnReasoning = StringBuffer(active.state.reasoningText ?? '');
    var reasoningCallStarted = false;
    Timer? textPublication;
    final activeTools = <String, String>{};
    final serverQueries = <String>[];
    int? textIteration;
    // Text streamed before tool calls is interim work, shown as activity; it
    // is not an answer a failure notice may keep.
    var textIsInterim = false;
    Object? cleanupError;
    StackTrace? cleanupStack;
    var pendingSteers = <PendingSteer>[];
    void startTitle() {
      if (titleStarted ||
          titleUserText == null ||
          active.titleClient == null ||
          triggerTitleGeneration == null) {
        return;
      }
      titleStarted = true;
      titleCompletion = _generateTitle(active, titleUserText);
    }

    void publish() {
      if (active.fenced) return;
      textPublication?.cancel();
      textPublication = null;
      active.update(
        RuntimeTurnState(
          conversationId: conversationId,
          active: true,
          runId: active.state.runId,
          runSyncId: active.state.runSyncId,
          streamingText: streamingText.snapshot,
          reasoningText: reasoningText.snapshot,
          activeToolNames: activeTools.values.toList(growable: false),
          serverToolQueries: serverQueries.toList(growable: false),
        ),
      );
      _publish(active.state);
    }

    Future<void> saveBookkeeping(
      String step,
      Future<void> Function() action, {
      Future<void> Function()? fallback,
    }) async {
      try {
        active.requireOwned();
        await action();
        active.requireOwned();
      } catch (error) {
        if (active.fenced) rethrow;
        // Before an answer is delivered, a failed write still fails the turn
        // through the outer handler, exactly as before.
        if (deliveredReason == null) rethrow;
        final timedOut = error is TimeoutException;
        AppLogger.instance.event(
          LogEvents.agentRuntimeBookkeepingDegraded,
          releaseVisible: true,
          fields: {
            'phase': LogValue.token('after_delivery'),
            'step': LogValue.token(step),
            'timedOut': LogValue.flag(timedOut),
            'causeCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : timedOut
                  ? AppErrorCode.remoteOperationOutcomeUnknownUnclassified
                  : error is SqliteException
                  ? AppErrorCode.agentSessionSqlFailed
                  : AppErrorCode.agentSessionPersistFailed,
            ),
            if (error is SqliteException) ...{
              'sqlResultCode': LogValue.count(error.resultCode),
              'sqlExtendedResultCode': LogValue.count(error.extendedResultCode),
            },
          },
        );
        // A timeout leaves the write outcome unknown. Only a confirmed error
        // may use the completion fallback; neither case replays the turn.
        if (!timedOut && fallback != null) {
          await saveBookkeeping('${step}_fallback', fallback);
        }
      }
    }

    try {
      await for (final event in active.handle!.events) {
        active.requireOwned();
        if (event is AssistantTextDelta ||
            event is ReasoningDelta ||
            event is ToolCallStarted ||
            event is ServerToolActivityEvent) {
          startTitle();
        }
        if (event is ModelCallStarted) {
          active.modelCallStarted = true;
          textIteration = event.iteration;
          streamingText.clear();
          reasoningText.clear();
          reasoningCallStarted = true;
          textIsInterim = false;
        } else if (event is AssistantTextDelta) {
          if (textIteration != event.iteration) {
            textIteration = event.iteration;
            streamingText.clear();
            textIsInterim = false;
          }
          streamingText.append(event.delta);
        } else if (event is ReasoningDelta) {
          reasoningText.append(event.delta);
          if (reasoningCallStarted && turnReasoning.isNotEmpty) {
            turnReasoning.write('\n\n');
          }
          reasoningCallStarted = false;
          turnReasoning.write(event.delta);
        } else if (event is ToolCallStarted) {
          textIsInterim = true;
          activeTools[event.toolCallId] = event.toolName;
        } else if (event is ToolCallFinished) {
          activeTools.remove(event.toolCallId);
        } else if (event is ServerToolActivityEvent) {
          serverQueries.addAll(event.queries);
        }
        if (event is AssistantTextDelta || event is ReasoningDelta) {
          // Only transient text revisions coalesce. Tool/model controls,
          // accounting and durable transcript events stay ordered and immediate.
          textPublication ??= Timer(const Duration(milliseconds: 16), publish);
        } else {
          publish();
        }
      }
      startTitle();
      final outcome = await active.handle!.outcome;
      active.requireOwned();
      final terminal = runtimeTurnTerminal(outcome);
      final done =
          outcome.reason == TurnStopReason.completed ||
          outcome.reason == TurnStopReason.iterationCapSummary ||
          outcome.reason == TurnStopReason.timeCapSummary ||
          outcome.reason == TurnStopReason.budgetExhausted;
      final cancelled = outcome.reason == TurnStopReason.cancelled;
      // A failure after part of the answer streamed keeps that part: the
      // notice follows it instead of replacing what the user already read.
      // A cut-off answer that was being continued lives in the loop's
      // joined parts; the live stream only holds the latest iteration.
      final partial =
          outcome.partialText?.trim() ??
          (textIsInterim ? '' : streamingText.snapshot.trim());
      final answer = outcome.finalText ?? partial;
      final notice = done || cancelled
          ? ''
          : outcome.freeTierContextLimit
          ? localizations().runtimeActivityFailedContextFreeTier
          : outcome.freeTierAuthFailure
          ? localizations().freeTierAppVerificationError
          : outcome.errorCode == AppErrorCode.providerPaymentRequired
          ? localizations().modelVerifyNoCredit
          : outcome.errorCode == AppErrorCode.providerFreeTierExhausted
          ? localizations().freeTierExhaustedError
          : outcome.errorCode == AppErrorCode.providerFreeTierAttachmentLimit
          ? localizations().chatContextTooLarge
          : outcome.errorCode == AppErrorCode.providerModelNotFound
          ? localizations().runtimeActivityFailedModelUnavailable
          : outcome.errorCode == AppErrorCode.providerFreeTierBadRequest
          ? localizations().freeTierUnavailableError
          : outcome.errorCode == AppErrorCode.providerInvalidRequest
          ? localizations().agentFailureRecoveryTryDifferentApproach
          : outcome.errorCode == AppErrorCode.agentModelAuthFailed
          ? localizations().apiKeyRejected
          : outcome.errorCode == AppErrorCode.providerFreeTierBusy
          ? localizations().freeTierBusyError
          : outcome.errorCode == AppErrorCode.providerFreeTierClientLimit
          ? localizations().freeTierClientLimitError
          : outcome.errorCode == AppErrorCode.providerRateLimited
          ? _rateLimitedNotice(localizations(), outcome.rateLimit)
          : outcome.errorCode == AppErrorCode.providerNetworkError
          ? localizations().agentFailureCategoryNetwork
          : _notice(outcome.reason, outcome.admissionFailure);
      final text = done || cancelled
          ? answer
          : answer.isNotEmpty
          ? '$answer\n\n$notice'
          : notice;
      if (turnReasoning.isNotEmpty) {
        // Written while the row is still streaming, so the completed row
        // syncs once with its reasoning. Losing it must not fail the answer.
        try {
          await messages.updateThinkingContent(
            assistantId,
            turnReasoning.toString(),
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeBookkeepingDegraded,
            releaseVisible: true,
            fields: {
              'phase': LogValue.token('reasoning'),
              'causeCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : AppErrorCode.agentSessionPersistFailed,
              ),
            },
          );
        }
      }
      active.requireOwned();
      await _finishVisibleRow(
        assistantId,
        text: text,
        status: done
            ? MessageStatus.sent
            : cancelled
            ? MessageStatus.cancelled
            : MessageStatus.failed,
        phase: 'turn_end',
        requireCurrent: active.requireOwned,
      );
      active.requireOwned();
      // Later metadata cannot revoke an answer already stored as sent.
      if (done) {
        deliveredReason = outcome.reason;
        deliveredTerminal = terminal;
        deliveredText = text;
        active.deliveredAnswer = text;
        pendingSteers = outcome.pendingSteers;
      }
      final admissionFailure = outcome.admissionFailure;
      // The UI reads the terminal record. Store it before optional additions,
      // and keep each addition independent once the answer has been delivered.
      await saveBookkeeping(
        'run_terminal',
        () async {
          await runs.markRunTerminalIfActive(
            id: active.scope.run.id,
            status: terminal.status,
            resultMarkdown: text,
            metadataPatch: {
              AgentRunLifecycle.statusReason: terminal.statusReason,
              if (admissionFailure != null)
                'privacyAdmissionFailure': admissionFailure.name,
              'v2ToolCallCount': outcome.toolCallCount,
              if (!done)
                // `classifyAgentRunFailure` would file the client limit
                // under network ("client" matches its token heuristic).
                if ((const {
                              AppErrorCode.providerRateLimited,
                              AppErrorCode.providerFreeTierBusy,
                              AppErrorCode.providerFreeTierClientLimit,
                            }.contains(outcome.errorCode)
                            ? AgentFailureCategory.rateLimited
                            : null) ??
                        classifyAgentFailureToken(outcome.errorCode) ??
                        classifyAgentRunFailure(errorType: outcome.errorCode) ??
                        (outcome.reason == TurnStopReason.cancelled ||
                                outcome.reason == TurnStopReason.interrupted
                            ? AgentFailureCategory.interrupted
                            : null)
                    case final category?)
                  agentFailureCategoryMetadataKey: category.jsonName,
            },
          );
        },
        fallback: done
            ? () async {
                await runs.markRunTerminalIfActive(
                  id: active.scope.run.id,
                  status: terminal.status,
                  resultMarkdown: text,
                  metadataPatch: {
                    AgentRunLifecycle.statusReason: terminal.stopReason,
                    'v2ToolCallCount': outcome.toolCallCount,
                  },
                );
              }
            : null,
      );
      await saveBookkeeping('citations', () async {
        await persistRuntimeCitations(messages, assistantId, outcome.citations);
      });
      await saveBookkeeping('learning', () async {
        await learning?.onTurnFinished(
          turn: active.scope,
          outcome: outcome,
          prompt: prompt,
        );
      });
      if (admissionFailure != null) {
        await saveBookkeeping('admission_metadata', () async {
          final row = await messages.getMessage(assistantId);
          final metadata = row?.requestMetadata;
          final decoded = metadata == null
              ? <String, dynamic>{}
              : jsonDecode(metadata) as Map<String, dynamic>;
          await messages.updateRequestMetadata(
            assistantId,
            jsonEncode({
              ...decoded,
              'privacyAdmissionFailure': admissionFailure.name,
            }),
          );
        });
      }
      // An incomplete reply leaves every recorded tool call and result in
      // the session, so Retry continues from there without repeating tools.
      final runSyncId = active.scope.run.syncId;
      if ((outcome.reason == TurnStopReason.modelFailed ||
              outcome.reason == TurnStopReason.timeCapNoSummary ||
              outcome.reason == TurnStopReason.budgetExhausted) &&
          runSyncId != null) {
        await saveBookkeeping('resumable_run', () async {
          await sessions.patchSession(
            active.scope.session.id,
            AgentSessionStatePatch(stateUpdates: {_resumableRunKey: runSyncId}),
          );
        });
      }
      await saveBookkeeping('url_digests', () async {
        final persisted = await runs.getRun(active.scope.run.id);
        final digests = runs.decodeMetadata(
          persisted.metadata,
        )[agentObservedUrlDigestsMetadataKey];
        if (digests is! List) return;
        final unique = <String>{};
        for (final digest in digests.reversed.take(2000)) {
          if (digest is String && _observedUrlDigestPattern.hasMatch(digest)) {
            unique.add(digest);
          }
          if (unique.length == 500) break;
        }
        await sessions.patchSession(
          active.scope.session.id,
          AgentSessionStatePatch(
            stateUpdates: {
              agentObservedUrlDigestsMetadataKey: unique
                  .toList()
                  .reversed
                  .toList(),
            },
          ),
        );
      });
      bookkeepingStep = 'turn_settlement';
      active.update(
        RuntimeTurnState(
          conversationId: conversationId,
          active: false,
          runId: active.scope.run.id,
          runSyncId: active.scope.run.syncId,
          streamingText: text,
          lastStopReason: outcome.reason,
          serverToolQueries: serverQueries.toList(growable: false),
        ),
      );
      _publish(active.state);
      _active.remove(conversationId);
      active.steering.close();
      contexts.unbind(active.scope.run.id);
      // No await between closing admission and draining: successful pushes
      // during terminal persistence belong to the successor, with their IDs.
      pendingSteers = [...outcome.pendingSteers, ...active.steering.drain()];
    } catch (error, stackTrace) {
      if (active.fenced) {
        active.scope.trace.record(
          AgentTraceKind.gap,
          data: {'reason': 'late_facade_result'},
        );
        return;
      }
      if (deliveredTerminal != null) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeBookkeepingDegraded,
          releaseVisible: true,
          fields: {
            'phase': LogValue.token('after_delivery'),
            'step': LogValue.token(bookkeepingStep),
            'causeCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : error is SqliteException
                  ? AppErrorCode.agentSessionSqlFailed
                  : AppErrorCode.agentSessionPersistFailed,
            ),
            if (error is SqliteException) ...{
              'sqlResultCode': LogValue.count(error.resultCode),
              'sqlExtendedResultCode': LogValue.count(error.extendedResultCode),
            },
          },
        );
        try {
          await runs.markRunTerminalIfActive(
            id: active.scope.run.id,
            status: deliveredTerminal.status,
            resultMarkdown: deliveredText,
            metadataPatch: {
              AgentRunLifecycle.statusReason: deliveredTerminal.stopReason,
            },
          );
        } catch (terminalError) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeBookkeepingDegraded,
            releaseVisible: true,
            fields: {
              'phase': LogValue.token('after_delivery_terminal'),
              'step': LogValue.token('run_terminal'),
              'causeCode': LogValue.errorCode(
                terminalError is LoggableError
                    ? terminalError.errorCode
                    : terminalError is SqliteException
                    ? AppErrorCode.agentSessionSqlFailed
                    : AppErrorCode.agentSessionPersistFailed,
              ),
              if (terminalError is SqliteException) ...{
                'sqlResultCode': LogValue.count(terminalError.resultCode),
                'sqlExtendedResultCode': LogValue.count(
                  terminalError.extendedResultCode,
                ),
              },
            },
          );
        }
      } else {
        AppLogger.instance.event(
          agentOrchestratorFailureEvent(error),
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentOrchestratorFailed,
            ),
            'phase': LogValue.token('facade_follow'),
          },
          error: error,
          stackTrace: stackTrace,
        );
        try {
          await _finishVisibleRow(
            assistantId,
            status: MessageStatus.failed,
            phase: 'facade_follow',
            requireCurrent: active.requireOwned,
          );
          await runs.markRunTerminalIfActive(
            id: active.scope.run.id,
            status: AgentRunStatus.failed,
            metadataPatch: const {
              AgentRunLifecycle.statusReason: 'persistence_failed',
              'interruptionSource': 'in_process',
            },
          );
        } catch (error, stack) {
          cleanupError = error;
          cleanupStack = stack;
          AppLogger.instance.event(
            agentOrchestratorFailureEvent(error),
            fields: {
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.agentOrchestratorFailed,
              ),
              'phase': LogValue.token('turn_terminal_cleanup'),
            },
            error: error,
            stackTrace: stack,
          );
        }
      }
      _active.remove(conversationId);
      active.steering.close();
      contexts.unbind(active.scope.run.id);
      _publish(
        RuntimeTurnState(
          conversationId: conversationId,
          active: false,
          lastStopReason: deliveredReason ?? TurnStopReason.persistenceFailed,
        ),
      );
    } finally {
      textPublication?.cancel();
      // Provider errors and Stop may still consume quota. Refresh before
      // optional title/cleanup work or queued sends can delay publication.
      active.refreshFreeTierStatusOnce();
      if (!active.fenced) {
        if (identical(_active[conversationId], active)) {
          _active.remove(conversationId);
        }
        active.steering.close();
        if (deliveredReason != null) {
          pendingSteers = [...pendingSteers, ...active.steering.drain()];
        }
        contexts.unbind(active.scope.run.id);
        try {
          await browserCleanup.closeRunSessionsBounded(
            active.scope.run.id,
            preserveTakeover: !active.scope.token.isCancelled,
          );
        } catch (error, stack) {
          // The browser service keeps the close debt and retries it before the
          // next open; failing the turn here would leave the chat "in progress".
          AppLogger.instance.event(
            agentOrchestratorFailureEvent(error),
            fields: {
              ...failureReasonFields(
                error,
                fallbackCode: AppErrorCode.agentOrchestratorFailed,
              ),
              'phase': LogValue.token('turn_browser_cleanup'),
            },
            error: error,
            stackTrace: stack,
          );
        }
        try {
          // Read-only preparation observes cancellation; dispatched effects keep
          // the original turn owner alive until their real Future settles.
          await titleCompletion;
          active.requireOwned();
          await active.scope.token.releaseBackgroundLease();
          active.requireOwned();
          // Only a successful actual predecessor join may hand off user input.
          for (final pending in pendingSteers) {
            // Stop cancels this predecessor, not the already-persisted next user
            // input. Its new startup captures fresh policy and creates a new token.
            // Departure/ABA must still refuse the handoff before any new effects.
            if (_disposed ||
                !active.scope.token.accountWritesAllowed ||
                barrier.graphGeneration != _graphGeneration) {
              break;
            }
            await _sendWithStartup(
              RuntimeSendRequest(
                conversationId: conversationId,
                isNewConversation: false,
                text: pending.text,
                model: active.scope.model,
                identity: active.scope.token.localDataIdentity!,
                transferOperation: active.scope.token.transferOperation,
                existingUserMessageId: pending.chatMessageId,
                plainWebSearch: pending.plainWebSearch,
              ),
              queuedInput: true,
            );
          }
        } catch (error, stack) {
          if (!active.fenced) {
            cleanupError ??= error;
            cleanupStack ??= stack;
            AppLogger.instance.event(
              agentOrchestratorFailureEvent(error),
              fields: {
                ...failureReasonFields(
                  error,
                  fallbackCode: AppErrorCode.agentOrchestratorFailed,
                ),
                'phase': LogValue.token('turn_background_cleanup'),
              },
              error: error,
              stackTrace: stack,
            );
          }
        }
        if (!active.fenced) {
          if (cleanupError case final error?) {
            if (!active.completion.isCompleted) {
              active.completion.completeError(error, cleanupStack!);
            }
          } else {
            _releaseFollower(active);
          }
        }
      }
    }
  }
}
