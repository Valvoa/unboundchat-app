// SPDX-License-Identifier: MIT
import '../contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:math' as math;

import '../../agent_run_lifecycle.dart' show AgentRunCancelledException;
import '../compression/closing_context_trim.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/async/bounded.dart';
import '../../../../features/agent/data/repositories/agent_run_repository.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/settings/data/providers/budget_provider.dart';
import '../../../api/model_server_tools.dart';
import '../../../api/openrouter/openrouter_client.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../compression/context_compressor.dart' show logForcedCompactionSkipped;
import '../contracts/capability_gateway.dart';
import '../contracts/model_call.dart';
import '../contracts/prompt_types.dart';
import '../contracts/session_store.dart';
import '../contracts/turn_types.dart';
import '../prompt/prompt_assembler.dart';
import '../research/research_completion.dart';
import '../research/research_evidence.dart';
import '../research/turn_work_budget.dart';
import '../research/turn_stop_report.dart';
import '../../trace/agent_trace.dart';
import 'loop_nudges.dart';
import 'model_call_runner.dart';
import 'prepared_model_request.dart';
import 'tool_guardrails.dart';
import 'tool_dispatcher.dart' show runWithToolRequestModel;
import 'tool_round_executor.dart';
import 'turn_resume.dart';

/// Serializes messages and compresses context for the turn loop.
abstract interface class TurnLoopContext {
  Future<List<ChatMessage>> serialize(
    TurnRequest request,
    List<SessionMessage> active,
    UnifiedModel model,
  );
  Future<bool> maybeCompress(
    TurnRequest request, {
    required UnifiedModel model,
    required bool forced,
  });
}

/// Runs one durable agent turn through model replies and tool rounds.
class TurnLoopImpl implements TurnLoop {
  TurnLoopImpl({
    required this.store,
    required this.models,
    required this.gateway,
    required this.rounds,
    required this.context,
    required this.texts,
    this.firstTokenObserver,
    this.recordFeature,
    this.researchLimits = const ResearchLimits(),
    this.researchStrings = researchLocalizations,
    this.resume,
    this.retryDelay,
    this.stalledToolCallNotice = stalledToolCallNoticeEnglish,
    this.now,
    this.runs,
    this.traceWriter = const NoopAgentTraceWriter(),
  });

  /// Injectable clock for active-work deadline tests.
  final FirstTokenObserver? firstTokenObserver;
  final void Function(String)? recordFeature;
  final DateTime Function()? now;

  /// Optional only for isolated loop harnesses; product loops persist stages.
  final AgentRunRepository? runs;

  /// Closes standalone run traces after delivery and terminal recording.
  final AgentTraceWriter traceWriter;
  final ResearchLimits researchLimits;
  final AppLocalizations Function() researchStrings;
  final SessionStore store;
  final AgentModelResolver models;
  final RuntimeCapabilityGateway gateway;
  final ToolRoundExecutor rounds;
  final TurnLoopContext context;
  final HermesPromptTexts texts;
  final RuntimeTurnResume? resume;
  final Future<void> Function(Duration)? retryDelay;

  /// The user's-language warning added to an answer whose tool call was cut
  /// off mid-stream; receives the formatted tool names.
  final String Function(String tools) stalledToolCallNotice;

  @override
  TurnHandle start(TurnRequest request) {
    final controller = StreamController<TurnEvent>.broadcast();
    final outcome = _run(request, controller).whenComplete(controller.close);
    return _TurnHandle(request, controller.stream, outcome);
  }

  Future<TurnOutcome> _run(
    TurnRequest request,
    StreamController<TurnEvent> events,
  ) async {
    final turn = request.scope;
    final runId = turn.run.id;
    final budget = TurnWorkBudget.begin(
      turn,
      request.policy,
      now: now,
      runs: runs,
    );
    void emit(TurnEvent event) {
      if (!events.isClosed &&
          (event is TurnFinished || !turn.token.isCancelled)) {
        budget.observe(event);
        events.add(event);
      }
    }

    // Retain ownership until the transcript commit acknowledges these inputs.
    final unpersistedSteers = <PendingSteer>[];
    var counters = turn.session.counters;
    var iterations = 0;
    var calls = 0;
    var reviewMemory = false;
    var reviewSkills = false;
    var reason = TurnStopReason.modelFailed;
    String? finalText;
    String? errorCode;
    AiTransferAdmissionFailure? admissionFailure;
    int? finalId;
    var citations = <ModelCitation>[];
    var partial = '';
    var lengthCount = 0;
    var emptyCount = 0;
    var droppedCount = 0;
    var reasoningCount = 0;
    var compressionCount = 0;
    var freeTierContextLimit = false;
    var freeTierAuthFailure = false;
    ProviderRateLimit? rateLimit;
    var truncatedToolRetries = 0;
    var lastInterim = '';
    var lastWasTool = false;
    _ClosingCall? closing;
    String? filteredText;
    void blockFiltered(ModelCallFailure failure) {
      reason = TurnStopReason.contentPolicy;
      errorCode = AppErrorCode.providerContentPolicyViolation;
      finalText = null;
      filteredText = failure.partialText;
      partial = joinTruncatedParts(partial, filteredText ?? '');
    }

    final research = ResearchCompletion.begin(request, researchLimits);
    final guard = ToolCallGuardrailController(
      hardStopEnabled: request.policy.hardStopGuardrails || research != null,
    );
    final runner = ModelCallRunner(
      firstTokenObserver: firstTokenObserver,
      recordFeature: recordFeature,
      now: now,
      models: models,
      gateway: gateway,
      delay: retryDelay,
    );
    try {
      final current = await store.getSession(turn.session.id);
      if (current?.activeTurnRunId != null &&
          !(request.resumeTicket != null &&
              current?.activeTurnRunId == runId)) {
        throw StateError('turn_already_active');
      }
      await store.patchSession(
        turn.session.id,
        AgentSessionStatePatch(activeTurnRunId: runId),
      );
      emit(TurnStarted(runId: runId, at: DateTime.now()));
      if (request.resumeTicket case final ticket?) {
        if (resume == null || !await resume!.resumeParked(turn, ticket)) {
          throw const _PauseSettled();
        }
      }
      if (request.newInput.isNotEmpty) {
        var memoryCounter = counters.turnsSinceMemory;
        if (turn.kind == TurnKind.live &&
            turn.surface.modelVisibleToolNames.contains('memory') &&
            (turn.settings.memoryEnabled || turn.settings.userProfileEnabled)) {
          memoryCounter++;
          if (memoryCounter >= 10) {
            reviewMemory = true;
            memoryCounter = 0;
          }
        }
        counters = counters.copyWith(
          userTurnCount: counters.userTurnCount + 1,
          turnsSinceMemory: memoryCounter,
        );
        await _append(request, request.newInput);
      }
      while (true) {
        if (turn.token.isCancelled) {
          reason = TurnStopReason.cancelled;
          break;
        }
        if (budget.exhausted) {
          reason = research == null
              ? TurnStopReason.budgetExhausted
              : TurnStopReason.timeCapNoSummary;
          break;
        }
        if (lastWasTool &&
            (await store.lastActive(turn.session.id))?.role ==
                SessionRole.tool) {
          await _injectSteers(request, emit, unpersistedSteers);
        }
        if (iterations >= request.policy.maxIterations ||
            research?.mustSynthesize == true) {
          if (research != null) {
            reason =
                iterations < request.policy.maxIterations &&
                    research.remaining == Duration.zero
                ? TurnStopReason.timeCapNoSummary
                : TurnStopReason.iterationCapNoSummary;
            break;
          }
          if (!request.policy.graceCallAtCap) {
            reason = TurnStopReason.iterationCapNoSummary;
            break;
          }
          emit(GraceCallStarted(runId: runId, at: DateTime.now()));
          await _nudge(request, maxIterationsSummaryRequest);
          ModelCallResult result;
          try {
            result = await _model(
              request,
              runner,
              emit,
              iteration: iterations + 1,
              grace: true,
            );
            if (result.text.isEmpty) {
              result = await _model(
                request,
                runner,
                emit,
                iteration: iterations + 1,
                grace: true,
              );
            }
          } on ModelCallFailure catch (failure) {
            if (failure.kind == ModelCallFailureKind.contentPolicy) {
              blockFiltered(failure);
              break;
            }
            admissionFailure = failure.admissionFailure;
            reason = failure.kind == ModelCallFailureKind.cancelled
                ? TurnStopReason.cancelled
                : TurnStopReason.iterationCapNoSummary;
            break;
          }
          if (result.text.isNotEmpty) {
            finalText = result.text;
            finalId = await _assistant(
              request,
              result.text,
              reasoning: result.reasoning,
            );
            reason = TurnStopReason.iterationCapSummary;
          } else {
            reason = TurnStopReason.iterationCapNoSummary;
          }
          break;
        }
        if (research != null) research.decisions++;
        iterations++;
        if (turn.surface.modelVisibleToolNames.contains('skill_manage')) {
          counters = counters.copyWith(
            itersSinceSkill: counters.itersSinceSkill + 1,
          );
        }
        ModelCallResult result;
        try {
          result = await _model(request, runner, emit, iteration: iterations);
        } on ModelCallFailure catch (failure) {
          if (failure.kind == ModelCallFailureKind.contentPolicy) {
            blockFiltered(failure);
            break;
          }
          admissionFailure = failure.admissionFailure;
          errorCode = _failureErrorCode(failure);
          rateLimit = failure.rateLimit;
          freeTierAuthFailure =
              failure.freeTierRejection?.isFreeTierAuthFailure ?? false;
          if (failure.kind == ModelCallFailureKind.contextOverflow) {
            freeTierContextLimit =
                failure.freeTierRejection?.isFreeTierContextOverflow ?? false;
            if (!freeTierContextLimit &&
                compressionCount < request.policy.maxCompressionAttempts) {
              compressionCount++;
              final applied = await _compress(
                request,
                model: runner.activeModel(turn.model),
                forced: true,
              );
              if (applied) {
                iterations--; // A context-error re-request is not a new loop iteration.
                continue;
              }
              // The compressor reported why it left the session unchanged.
            } else {
              // Free tier: its client already trimmed history to the budget,
              // so condensing cannot make the newest turn fit. Otherwise
              // every allowed forced compaction has already run.
              logForcedCompactionSkipped(
                reason: freeTierContextLimit
                    ? 'free_tier'
                    : 'attempts_exhausted',
                freeTier: freeTierContextLimit,
                activeCount: (await store.activeMessages(
                  turn.session.id,
                )).length,
              );
            }
          }
          reason = switch (failure.kind) {
            ModelCallFailureKind.contextOverflow =>
              TurnStopReason.contextOverflow,
            ModelCallFailureKind.contentPolicy => TurnStopReason.contentPolicy,
            ModelCallFailureKind.budget => TurnStopReason.budgetBlocked,
            ModelCallFailureKind.consent => TurnStopReason.consentBlocked,
            ModelCallFailureKind.cancelled => TurnStopReason.cancelled,
            ModelCallFailureKind.timedOut => TurnStopReason.timeCapNoSummary,
            _ => TurnStopReason.modelFailed,
          };
          if (budget.exhausted &&
              (failure.kind == ModelCallFailureKind.cancelled ||
                  failure.kind == ModelCallFailureKind.timedOut)) {
            reason = research == null
                ? TurnStopReason.budgetExhausted
                : TurnStopReason.timeCapNoSummary;
            break;
          }
          if (failure.kind == ModelCallFailureKind.cancelled &&
              failure.partialText?.isNotEmpty == true) {
            partial = joinTruncatedParts(partial, failure.partialText!);
            finalId = await _assistant(request, failure.partialText!);
          }
          break;
        }
        citations = result.citations;
        // Retain the delivered text before optional accounting writes.
        if (result.toolCalls.isEmpty &&
            result.text.isNotEmpty &&
            result.streamEndedCleanly &&
            result.finishReason != 'length' &&
            result.finishReason != 'tool_calls') {
          finalText = joinTruncatedParts(partial, result.text);
        }
        try {
          // Model identity is only an estimate anchor, never replay authority.
          if (utf8.encode(jsonEncode(result.modelUsed.uniqueKey)).length >
              1024) {
            throw ArgumentError('Usage anchor exceeds its byte budget.');
          }
          await store.patchSession(
            turn.session.id,
            AgentSessionStatePatch(
              lastModelCallAt: DateTime.now(),
              lastPromptTokens: result.usage?.promptTokens,
              clearModelUsage: result.usage?.promptTokens == null,
              stateUpdates: result.usage?.promptTokens == null
                  ? const {}
                  : {
                      'lastModelSeq': result.sentThroughSeq,
                      'lastModelKey': result.modelUsed.uniqueKey,
                    },
            ),
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeBookkeepingDegraded,
            releaseVisible: true,
            fields: {
              'phase': LogValue.token('usage_anchor'),
              'causeCode': LogValue.errorCode(
                error is LoggableError
                    ? error.errorCode
                    : error is ArgumentError
                    ? AppErrorCode.agentSessionBookkeepingTooLarge
                    : AppErrorCode.agentSessionPersistFailed,
              ),
            },
          );
          // A stale provider count would under-estimate the next prompt.
          // Fall back to the transcript estimator even when this write fails.
          try {
            await store.patchSession(
              turn.session.id,
              const AgentSessionStatePatch(clearModelUsage: true),
            );
          } catch (clearError) {
            AppLogger.instance.event(
              LogEvents.agentRuntimeBookkeepingDegraded,
              releaseVisible: true,
              fields: {
                'phase': LogValue.token('usage_anchor_clear'),
                'causeCode': LogValue.errorCode(
                  clearError is LoggableError
                      ? clearError.errorCode
                      : clearError is ArgumentError
                      ? AppErrorCode.agentSessionBookkeepingTooLarge
                      : AppErrorCode.agentSessionPersistFailed,
                ),
              },
            );
          }
        }
        if (result.toolCalls.isNotEmpty) {
          final incomplete = result.toolCalls.any((call) {
            try {
              return jsonDecode(call.argumentsJson) is! Map;
              // log-hygiene: ignore malformed args are retried
              // then persisted as a tool error row
            } on FormatException {
              return true;
            }
          });
          if (incomplete &&
              result.finishReason == 'length' &&
              truncatedToolRetries <
                  request.policy.maxTruncatedToolCallRetries) {
            truncatedToolRetries++;
            iterations--;
            continue;
          }
          if (result.text.isNotEmpty) lastInterim = result.text;
          // Attribute faults to the reply's model without changing the user's
          // chosen scope used by tools and durable approval continuations.
          final round = await runWithToolRequestModel(
            turn.run.id,
            result.modelUsed,
            () => budget.operation(
              turn,
              (scope) => rounds.execute(
                turn: scope,
                rawCalls: result.toolCalls,
                interimText: result.text,
                reasoning: result.reasoning,
                replay: result.providerReplay,
                serverToolQueries: result.serverToolQueries,
                policy: request.policy,
                guard: guard,
                emit: (event) {
                  if (!scope.token.isCancelled) emit(event);
                },
              ),
            ),
          );
          calls += round.callCount;
          if (round.memoryUsed) {
            counters = counters.copyWith(turnsSinceMemory: 0);
          }
          if (round.skillUsed) counters = counters.copyWith(itersSinceSkill: 0);
          // maxIterations counts reasoning/model decisions: distinct successful
          // execute_code-only batches are intentionally refunded. It is not an
          // aggregate model/tool-call cap. Cancellation, paid budgets and code
          // execution ownership still apply to every refunded request.
          if (round.allExecuteCode && iterations > 0) iterations--;
          if (round.admissionFailure != null) {
            admissionFailure = round.admissionFailure;
            reason = TurnStopReason.consentBlocked;
            break;
          }
          await _injectSteers(request, emit, unpersistedSteers);
          if (round.halted) {
            reason = TurnStopReason.guardrailHalt;
            break;
          }
          if (incomplete && result.finishReason == 'length') {
            await _nudge(
              request,
              lengthContinuationDroppedTools(
                result.toolCalls.map((call) => call.name).toList(),
              ),
            );
          }
          lastWasTool = true;
          emptyCount = 0;
          continue;
        }
        lastWasTool = false;
        if ((result.finishReason == 'length' || !result.streamEndedCleanly) &&
            result.text.isNotEmpty) {
          var text = result.text;
          if (result.droppedToolNames.isNotEmpty) {
            // Hermes agent/chat_completion_helpers.py partial stub: the
            // warning joins the answer and streams to the user at once.
            final warning =
                '\n\n${stalledToolCallNotice(formatDroppedToolNames(result.droppedToolNames))}';
            text += warning;
            emit(
              AssistantTextDelta(
                runId: runId,
                at: DateTime.now(),
                iteration: iterations,
                delta: warning,
              ),
            );
          }
          partial = joinTruncatedParts(partial, text);
          finalId = await _assistant(
            request,
            text,
            reasoning: result.reasoning,
            serverToolQueries: result.serverToolQueries,
          );
          if (++lengthCount <= request.policy.maxLengthContinuations) {
            // Hermes agent/conversation_loop.py `_get_continuation_prompt`.
            await _nudge(
              request,
              result.streamEndedCleanly
                  ? lengthContinuationOutputLimit
                  : result.droppedToolNames.isNotEmpty
                  ? lengthContinuationDroppedTools(result.droppedToolNames)
                  : lengthContinuationNetworkStub,
            );
            continue;
          }
          // Research still owes its reserved report after a cut-off reply.
          if (research == null) finalText = partial;
          reason = result.streamEndedCleanly
              ? TurnStopReason.outputLimit
              : result.timedOut
              ? TurnStopReason.timeCapNoSummary
              : TurnStopReason.networkInterrupted;
          break;
        }
        if (result.text.isEmpty && result.reasoning?.isNotEmpty == true) {
          await _assistant(request, '', reasoning: result.reasoning);
          if (++reasoningCount >= 3) {
            if (runner.usingFallback || request.fallbackModel == null) {
              reason = TurnStopReason.modelFailed;
              break;
            }
            runner.activateFallback(
              request.fallbackModel,
              turn.model,
              turn,
              emit,
            );
            reasoningCount = 0;
          }
          await _nudge(request, codexIncompleteNudge);
          continue;
        }
        if (result.finishReason == 'tool_calls') {
          if (++droppedCount <= request.policy.maxDroppedToolCallNudges) {
            await _nudge(request, droppedToolcallNudge);
            continue;
          }
        }
        if (result.text.isEmpty) {
          if (++emptyCount <= request.policy.emptyResponseRetryBudget) {
            if ((await store.lastActive(turn.session.id))?.role ==
                SessionRole.tool) {
              await _nudge(request, emptyToolResponseNudge);
            }
            continue;
          }
          if (!runner.usingFallback && request.fallbackModel != null) {
            runner.activateFallback(
              request.fallbackModel,
              turn.model,
              turn,
              emit,
            );
            emptyCount = 0;
            continue;
          }
          if (lastInterim.isNotEmpty && research == null) {
            finalText = lastInterim;
            finalId = await _assistant(request, lastInterim);
            reason = TurnStopReason.completed;
            break;
          }
          reason = TurnStopReason.modelFailed;
          break;
        }
        final report = research == null
            ? result.text
            : research.decorate(
                // A prose prefix must not disguise a structured final reply.
                ResearchEvidence.isStructured(result.text)
                    ? result.text
                    : joinTruncatedParts(partial, result.text),
                researchStrings(),
              );
        finalText = research == null
            ? joinTruncatedParts(partial, report)
            : report;
        // Joining any earlier segment moves this reply's citation positions.
        if (research != null &&
            (partial.isNotEmpty || !report.startsWith(result.text))) {
          citations = const [];
        }
        finalId = await _assistant(
          request,
          report,
          reasoning: result.reasoning,
          replay: result.providerReplay,
          citations: citations,
          serverToolQueries: result.serverToolQueries,
        );
        reason = TurnStopReason.completed;
        break;
      }
      // log-hygiene: ignore pauseSettled is returned in TurnOutcome to
      // the chat facade
    } on _PauseSettled {
      reason = TurnStopReason.pauseSettled;
    } on SessionPersistenceException {
      reason = TurnStopReason.persistenceFailed;
      errorCode = AppErrorCode.agentSessionPersistFailed;
      // log-hygiene: ignore budgetBlocked is returned in TurnOutcome to the facade
    } on BudgetExceededException {
      reason = TurnStopReason.budgetBlocked;
    } on AiTransferAdmissionException catch (error) {
      admissionFailure = error.reason;
      reason = TurnStopReason.consentBlocked;
    } on TimeoutException catch (error) {
      if (research == null) {
        AppLogger.instance.event(
          agentOrchestratorFailureEvent(error),
          fields: failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentOrchestratorFailed,
          ),
        );
      }
      reason = budget.exhausted && research == null
          ? TurnStopReason.budgetExhausted
          : TurnStopReason.timeCapNoSummary;
    } catch (error) {
      AppLogger.instance.event(
        agentOrchestratorFailureEvent(error),
        fields: failureReasonFields(
          error,
          fallbackCode: AppErrorCode.agentOrchestratorFailed,
        ),
      );
      if (turn.token.isCancelled) {
        reason = TurnStopReason.cancelled;
      } else if (error is LoggableError &&
          error.errorCode == AppErrorCode.agentSessionStateTooLarge) {
        reason = TurnStopReason.persistenceFailed;
        errorCode = AppErrorCode.agentSessionPersistFailed;
      } else {
        reason = TurnStopReason.modelFailed;
      }
    } finally {
      if (budget.exhausted &&
          finalText == null &&
          research == null &&
          !turn.token.isCancelled &&
          turn.token.requestIsCurrent &&
          !const {
            TurnStopReason.persistenceFailed,
            TurnStopReason.consentBlocked,
            TurnStopReason.contentPolicy,
            TurnStopReason.pauseSettled,
          }.contains(reason)) {
        reason = TurnStopReason.budgetExhausted;
        budget.beginSummary();
        citations = const [];
        final call = closing = _ClosingCall(budget, research: false);
        try {
          emit(GraceCallStarted(runId: runId, at: budget.now()));
          await _nudge(request, turnBudgetSummaryRequest);
          final result = await _closingModel(
            request,
            runner,
            emit,
            iteration: iterations + 1,
            closing: call,
          );
          if (result.text.trim().isNotEmpty && result.toolCalls.isEmpty) {
            finalText = result.text;
            citations = result.citations;
            call.answered();
          } else {
            call.fail('empty');
          }
          // log-hygiene: ignore call.log() below reports the closing cause
        } on ModelCallFailure catch (failure) {
          if (failure.kind == ModelCallFailureKind.contentPolicy) {
            blockFiltered(failure);
          }
          call.failed(failure);
          // log-hygiene: ignore call.log() below reports the closing cause
        } catch (error) {
          call.failed(error);
        }
        if (!turn.token.isCancelled &&
            turn.token.requestIsCurrent &&
            reason != TurnStopReason.contentPolicy) {
          finalText ??= turnStopReport(budget, researchStrings());
          try {
            finalId = await _assistant(
              request,
              finalText!,
              citations: citations,
            );
          } catch (error) {
            AppLogger.instance.event(
              LogEvents.agentRuntimeSessionWriteFailed,
              fields: failureReasonFields(
                error,
                fallbackCode: AppErrorCode.agentSessionPersistFailed,
              ),
            );
            reason = TurnStopReason.persistenceFailed;
            call.persistFailed();
          }
        } else if (turn.token.isCancelled) {
          call.fail('cancelled');
        }
        call.log();
      }
      if (research != null &&
          errorCode != AppErrorCode.providerModelNotFound &&
          errorCode != AppErrorCode.providerFreeTierBadRequest &&
          errorCode != AppErrorCode.providerFreeTierAttachmentLimit &&
          finalText == null &&
          !turn.token.isCancelled &&
          turn.token.requestIsCurrent &&
          !const {
            TurnStopReason.persistenceFailed,
            TurnStopReason.consentBlocked,
            TurnStopReason.accountChanged,
            TurnStopReason.pauseSettled,
            TurnStopReason.contentPolicy,
          }.contains(reason)) {
        // The watchdog or model runner can time out before research's own
        // operation handler. Keep the gap even when that handler loses the race.
        if (reason == TurnStopReason.timeCapNoSummary) research.timedOut = true;
        budget.beginSummary();
        research.stopWork();
        // Earlier provider spans belong to a different answer, not the report.
        citations = const [];
        final call = closing = _ClosingCall(budget, research: true);
        try {
          String? report;
          if (reason == TurnStopReason.budgetBlocked) {
            call.fail('budget_blocked');
          } else if (errorCode == AppErrorCode.agentModelAuthFailed ||
              freeTierAuthFailure) {
            // The same refused credential would answer the closing call.
            call.fail('model_unavailable');
          } else {
            emit(GraceCallStarted(runId: runId, at: DateTime.now()));
            await _nudge(request, research.synthesisRequest);
            try {
              final result = await _closingModel(
                request,
                runner,
                emit,
                iteration: iterations + 1,
                closing: call,
              );
              if (result.text.trim().isNotEmpty && result.toolCalls.isEmpty) {
                report = research.decorate(result.text, researchStrings());
                citations = report.startsWith(result.text)
                    ? result.citations
                    : const [];
                // A structured reply is replaced by the model-free fallback.
                if (ResearchEvidence.isStructured(result.text)) {
                  call.fail('empty');
                } else {
                  call.answered();
                }
              } else {
                call.fail('empty');
              }
            } on ModelCallFailure catch (failure) {
              call.failed(failure);
              admissionFailure = failure.admissionFailure;
              if (failure.kind == ModelCallFailureKind.cancelled) {
                reason = TurnStopReason.cancelled;
              } else if (failure.kind == ModelCallFailureKind.consent) {
                reason = TurnStopReason.consentBlocked;
              } else if (failure.kind == ModelCallFailureKind.budget) {
                reason = TurnStopReason.budgetBlocked;
              } else if (failure.kind == ModelCallFailureKind.contentPolicy) {
                blockFiltered(failure);
              }
              report = research.fallback(researchStrings());
              // log-hygiene: ignore the closing event below names the timeout
            } on TimeoutException catch (error) {
              call.failed(error);
              report = research.fallback(researchStrings());
              // log-hygiene: ignore call.log() below reports the closing cause
            } catch (error) {
              call.failed(error);
              report = research.fallback(researchStrings());
            }
          }
          if (!turn.token.isCancelled &&
              turn.token.requestIsCurrent &&
              !const {
                TurnStopReason.consentBlocked,
                TurnStopReason.cancelled,
                TurnStopReason.contentPolicy,
              }.contains(reason)) {
            finalText = report ?? research.fallback(researchStrings());
            finalId = await _assistant(
              request,
              finalText!,
              citations: citations,
            );
            // The model already streamed its text; the facade publishes the
            // saved final answer, including fallback evidence and gaps.
            if (reason == TurnStopReason.iterationCapNoSummary) {
              reason = TurnStopReason.iterationCapSummary;
            } else if (reason == TurnStopReason.timeCapNoSummary) {
              reason = TurnStopReason.timeCapSummary;
            }
          } else if (turn.token.isCancelled) {
            call.fail('cancelled');
          }
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeSessionWriteFailed,
            fields: failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentSessionPersistFailed,
            ),
          );
          reason = TurnStopReason.persistenceFailed;
          errorCode = AppErrorCode.agentSessionPersistFailed;
          call.persistFailed();
        }
        call
          ..sourceCount = research.sourceCount
          ..log();
      }
      if (reason == TurnStopReason.contentPolicy &&
          filteredText?.isNotEmpty == true &&
          !turn.token.isCancelled &&
          turn.token.requestIsCurrent) {
        try {
          finalId = await _assistant(
            request,
            filteredText!,
            outcome: SessionToolOutcome.denied,
          );
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.agentRuntimeSessionWriteFailed,
            fields: failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentSessionPersistFailed,
            ),
          );
          reason = TurnStopReason.persistenceFailed;
          errorCode = AppErrorCode.agentSessionPersistFailed;
        }
      }
      research?.close(turn);
      if (turn.surface.modelVisibleToolNames.contains('skill_manage') &&
          counters.itersSinceSkill >= 10) {
        reviewSkills = true;
        counters = counters.copyWith(itersSinceSkill: 0);
      }
      try {
        await store.patchSession(
          turn.session.id,
          AgentSessionStatePatch(counters: counters, clearActiveTurn: true),
        );
      } on SessionPersistenceException {
        reason = TurnStopReason.persistenceFailed;
        errorCode = AppErrorCode.agentSessionPersistFailed;
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.agentRuntimeSessionWriteFailed,
          releaseVisible: true,
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.agentSessionPersistFailed,
            ),
            'phase': LogValue.token('turn_state_cleanup'),
            'causeCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.agentSessionPersistFailed,
            ),
          },
        );
        reason = TurnStopReason.persistenceFailed;
        errorCode = AppErrorCode.agentSessionPersistFailed;
      }
    }
    // Stop can arrive after a cost error while session cleanup is running.
    // Keep real transcript write failures visible, but let Stop own the turn.
    if (turn.token.isCancelled && reason != TurnStopReason.persistenceFailed) {
      reason = TurnStopReason.cancelled;
    }
    if (reason != TurnStopReason.persistenceFailed && finalId == null) {
      try {
        final tail = await store.lastActive(turn.session.id);
        final notice = switch (reason) {
          TurnStopReason.cancelled => (
            'turn_cancelled',
            'agentRuntimeTurnCancelled',
          ),
          TurnStopReason.iterationCapNoSummary => (
            iterationCapNoSummaryNotice(request.policy.maxIterations),
            'agentRuntimeIterationCapNoSummary',
          ),
          TurnStopReason.timeCapNoSummary => (
            'turn_time_limit',
            'agentRuntimeTimeCapNoSummary',
          ),
          _ when tail?.role == SessionRole.user => (
            calls > 0 ? partialFailedTurnNotice : failedTurnNotice,
            calls > 0
                ? 'agentRuntimeTurnPartiallyFailed'
                : 'agentRuntimeTurnFailed',
          ),
          _ => null,
        };
        if (notice != null) {
          await _append(request, [
            SessionMessageDraft(
              role: SessionRole.notice,
              kind: SessionMessageKind.notice,
              content: [SessionTextPart(notice.$1)],
              turnRunId: runId,
              display: SessionDisplayMetadata(
                hidden: true,
                extra: {'runtimeNoticeKey': notice.$2},
              ),
            ),
          ]);
        }
      } catch (error) {
        AppLogger.instance.event(
          LogEvents.agentOrchestratorRunDegraded,
          fields: failureReasonFields(
            error,
            fallbackCode: AppErrorCode.agentSessionPersistFailed,
          ),
        );
        reason = TurnStopReason.persistenceFailed;
      }
    }
    final pending = [...unpersistedSteers, ...request.steering.drain()];
    final summary = TurnOutcomeSummary(
      reason: reason,
      iterationsUsed: iterations,
      toolCallCount: calls,
      errorCode: errorCode,
    );
    turn.trace.record(
      AgentTraceKind.delivery,
      data: {
        'answerChars': finalText?.length ?? partial.length,
        'delivered': finalId != null,
        'stage': budget.stage,
      },
    );
    emit(TurnFinished(runId: runId, at: DateTime.now(), summary: summary));
    if (!budget.facadeOwned) {
      if (reason == TurnStopReason.budgetExhausted) {
        await budget.persistOutcome(reason);
      }
      budget.end(reason, steps: iterations);
      await boundedOr<void>(
        traceWriter.close(turn.trace.runId),
        fallback: null,
        within: const Duration(seconds: 2),
        onFailure: LogEvents.agentRuntimeBookkeepingDegraded,
      );
    }
    return TurnOutcome(
      reason: reason,
      finalText: finalText,
      iterationsUsed: iterations,
      toolCallCount: calls,
      reviewMemory: reviewMemory,
      reviewSkills: reviewSkills,
      citations: citations,
      errorCode: errorCode,
      admissionFailure: admissionFailure,
      pendingSteers: pending,
      finalAssistantMessageId: finalId,
      // Cancellation owns the answer boundary even when no answer exists.
      // Empty text forbids the facade from recovering streamed tool planning.
      partialText:
          finalText == null &&
              (partial.trim().isNotEmpty || reason == TurnStopReason.cancelled)
          ? partial
          : null,
      freeTierContextLimit:
          reason == TurnStopReason.contextOverflow && freeTierContextLimit,
      freeTierAuthFailure: _freeTierAuthStop(freeTierAuthFailure, errorCode),
      closing: closing?.outcome ?? TurnClosing.none,
      closingCause: closing?.cause,
      rateLimit: rateLimit,
    );
  }

  /// A free-tier credential refusal names the stop only while the turn still
  /// carries its code. A failed write that sets
  /// [AppErrorCode.agentSessionPersistFailed] (the research report or the
  /// turn-state cleanup) replaces that code, and the person sees the storage
  /// failure. A failed save of the work-budget closing answer or of the hidden
  /// failure notice keeps the code, so the person still sees the refusal, the
  /// cause they can act on. A paid key's refusal behaves the same way.
  static bool _freeTierAuthStop(bool refused, String? errorCode) =>
      refused && errorCode == AppErrorCode.providerAuthenticationFailed;

  /// The stable code a failed model call leaves on the turn. A free-tier
  /// refusal keeps its own code; other failures are named by their kind.
  static String _failureErrorCode(ModelCallFailure failure) =>
      failure.freeTierRejection?.errorCode ??
      switch (failure.kind) {
        ModelCallFailureKind.auth => AppErrorCode.agentModelAuthFailed,
        ModelCallFailureKind.contextOverflow =>
          AppErrorCode.providerContextLengthExceeded,
        ModelCallFailureKind.contentPolicy =>
          AppErrorCode.providerContentPolicyViolation,
        // A rate or quota refusal is not a connection to check.
        ModelCallFailureKind.transport
            when const {
              AppErrorCode.providerRateLimited,
              AppErrorCode.providerFreeTierBusy,
              AppErrorCode.providerFreeTierClientLimit,
            }.contains(failure.errorCode) =>
          failure.errorCode,
        ModelCallFailureKind.transport => AppErrorCode.providerNetworkError,
        _ => failure.errorCode,
      };

  /// Compresses when needed and, once earlier tool results are summarized
  /// away, lets skill_view serve full content again (Hermes resets its
  /// skill_view dedup on the same compression hook).
  Future<bool> _compress(
    TurnRequest request, {
    required bool forced,
    UnifiedModel? model,
  }) async {
    final applied = await context.maybeCompress(
      request,
      model: model ?? request.scope.model,
      forced: forced,
    );
    if (applied) request.scope.skillViews.resetDedup();
    return applied;
  }

  Future<ModelCallResult> _model(
    TurnRequest request,
    ModelCallRunner runner,
    void Function(TurnEvent) emit, {
    required int iteration,
    bool grace = false,
    _ClosingCall? closing,
  }) {
    final budget = TurnWorkBudget.forTurn(request.scope)!;
    return budget.operation(request.scope, (scope) {
      final scoped = researchScopedRequest(request, scope);
      final research = ResearchCompletion.forTurn(scope);
      void guardedEmit(TurnEvent event) {
        if (!scope.token.isCancelled) emit(event);
      }

      if (research == null) {
        return _modelCall(
          scoped,
          runner,
          guardedEmit,
          iteration: iteration,
          grace: grace,
          closing: closing,
        );
      }
      return research.operation(
        scope,
        (researchScope) => _modelCall(
          researchScopedRequest(scoped, researchScope),
          runner,
          (event) {
            if (!researchScope.token.isCancelled) guardedEmit(event);
          },
          iteration: iteration,
          grace: grace,
          closing: closing,
        ),
      );
    });
  }

  /// The closing call: at most two requests, one more at half the target if
  /// the provider still reports the context as too large.
  Future<ModelCallResult> _closingModel(
    TurnRequest request,
    ModelCallRunner runner,
    void Function(TurnEvent) emit, {
    required int iteration,
    required _ClosingCall closing,
  }) async {
    try {
      return await _model(
        request,
        runner,
        emit,
        iteration: iteration,
        grace: true,
        closing: closing,
      );
    } on ModelCallFailure catch (failure) {
      final target = closing.lastTarget;
      if (failure.kind != ModelCallFailureKind.contextOverflow ||
          closing.requests == 0 ||
          closing.requests >= _ClosingCall.maxRequests ||
          target == null ||
          closing.target != null) {
        rethrow;
      }
      closing.target = target ~/ 2;
      return _model(
        request,
        runner,
        emit,
        iteration: iteration,
        grace: true,
        closing: closing,
      );
    }
  }

  Future<ModelCallResult> _modelCall(
    TurnRequest request,
    ModelCallRunner runner,
    void Function(TurnEvent) emit, {
    required int iteration,
    bool grace = false,
    _ClosingCall? closing,
  }) async {
    final research = ResearchCompletion.forTurn(request.scope);
    final summary =
        grace &&
        (research != null ||
            TurnWorkBudget.forTurn(request.scope)?.summarizing == true);
    return runner.run(
      scope: request.scope,
      prepare: (selected) async {
        if (!summary) await _compress(request, model: selected, forced: false);
        request.scope.token.throwIfCancelled();
        final active = await store.activeMessages(request.scope.session.id);
        TurnWorkBudget.forTurn(request.scope)?.captureHistory(active);
        var messages = await context.serialize(request, active, selected);
        request.scope.token.throwIfCancelled();
        final profile = models.profileFor(selected);
        if (summary) {
          // The closing call skips compression; trim it without a model.
          final target =
              closing?.target ??
              closingContextTarget(
                contextLength: profile.contextLength,
                maxOutputTokens: profile.maxOutputTokens,
              );
          final trim = trimClosingContext(
            messages,
            target: target,
            keepImages: profile.supportsVision,
          );
          closing?.trimmed(trim, target);
          if (!trim.fits) {
            throw const ModelCallFailure(ModelCallFailureKind.contextOverflow);
          }
          messages = trim.messages;
        }
        return PreparedModelRequest(
          messages: messages,
          tools:
              profile.supportsTools &&
                  !(summary ||
                      (grace && selected.provider == ApiProviderType.chatGpt))
              ? request.prompt.toolSchemas
              : const [],
          serverTools: profile.supportsServerWebSearch && !summary
              ? request.scope.surface.serverTools
              : const [],
          cache: PromptAssembler.cacheForModel(
            prompt: request.prompt,
            model: selected,
            sessionUuid: request.scope.session.sessionUuid,
            kind: request.scope.kind,
            route: profile.cacheRoute,
          ),
          sentThroughSeq: active.lastOrNull?.seq,
        );
      },
      model: request.scope.model,
      fallback: request.fallbackModel,
      emit: (event) {
        if (event is ModelCallStarted) closing?.requests++;
        emit(event);
      },
      iteration: iteration,
      isGraceCall: grace,
      maxAttempts: summary || research != null
          ? _ClosingCall.maxRequests
          : request.policy.apiMaxAttempts,
      // At most two closing requests in all, whatever the runner retries.
      requestLimit: summary
          ? _ClosingCall.maxRequests - (closing?.requests ?? 0)
          : ModelCallRunner.totalAttemptLimit,
      plainWebSearch: request.plainWebSearch && !summary,
      dropTools:
          summary ||
          (grace &&
              runner.activeModel(request.scope.model).provider ==
                  ApiProviderType.chatGpt),
    );
  }

  Future<int> _assistant(
    TurnRequest request,
    String text, {
    String? reasoning,
    Map<String, Object?>? replay,
    List<ModelCitation> citations = const [],
    List<String> serverToolQueries = const [],
    SessionToolOutcome? outcome,
  }) async {
    final rows = await _append(request, [
      SessionMessageDraft(
        role: SessionRole.assistant,
        kind: SessionMessageKind.normal,
        content: [SessionTextPart(text)],
        reasoningText: reasoning,
        providerReplay: replay,
        turnRunId: request.scope.run.id,
        // Every continuation segment belongs to the same visible answer.
        chatMessageId: request.scope.run.assistantMessageId,
        display: SessionDisplayMetadata(
          outcome: outcome,
          serverToolQueries: serverToolQueries,
          citations: citations
              .map(
                (c) => SessionCitation(
                  url: c.url,
                  title: c.title,
                  startIndex: c.startIndex,
                  endIndex: c.endIndex,
                ),
              )
              .toList(),
        ),
      ),
    ]);
    return rows.single.id;
  }

  Future<List<SessionMessage>> _append(
    TurnRequest request,
    List<SessionMessageDraft> drafts,
  ) async {
    if (TurnWorkBudget.forTurn(request.scope)?.fenced == true) {
      throw const SessionPersistenceException('fenced');
    }
    try {
      return await store.append(request.scope.session.id, drafts);
    } catch (error) {
      throw const SessionPersistenceException('append');
    }
  }

  Future<void> _nudge(TurnRequest request, String text) => _append(request, [
    SessionMessageDraft(
      role: SessionRole.user,
      kind: SessionMessageKind.runtimeNudge,
      content: [SessionTextPart(text)],
      turnRunId: request.scope.run.id,
    ),
  ]).then((_) {});

  Future<void> _injectSteers(
    TurnRequest request,
    void Function(TurnEvent) emit,
    List<PendingSteer> unpersisted,
  ) async {
    final pending = request.steering.drain();
    if (pending.isEmpty) return;
    unpersisted.addAll(pending);
    final joined = pending.map((item) => item.text).join('\n');
    final rows = await _append(request, [
      SessionMessageDraft(
        role: SessionRole.user,
        kind: SessionMessageKind.steer,
        content: [SessionTextPart(texts.formatSteerMarker(joined).trimLeft())],
        chatMessageId: pending.first.chatMessageId,
        turnRunId: request.scope.run.id,
        display: SessionDisplayMetadata(
          extra: {
            'chatMessageIds': pending
                .skip(1)
                .map((item) => item.chatMessageId)
                .toList(),
          },
        ),
      ),
    ]);
    unpersisted.clear();
    emit(
      SteerAccepted(
        runId: request.scope.run.id,
        at: DateTime.now(),
        messageId: rows.single.id,
      ),
    );
  }
}

class _PauseSettled implements Exception {
  const _PauseSettled();
}

/// One closing call at the time limit: who answered, why not, and what the
/// call used, logged once as the closing event and a trace record.
final class _ClosingCall {
  _ClosingCall(this.budget, {required this.research})
    : _startedAt = budget.active;

  /// Closing requests allowed in all, retries and fallback included.
  static const maxRequests = 2;

  final TurnWorkBudget budget;
  final bool research;
  final Duration _startedAt;

  /// Requests started, counted before admission so the cap is conservative.
  int requests = 0;

  /// A smaller trim target after the provider still reported an overflow.
  int? target;
  int? lastTarget;
  int _trimmedRows = 0;
  int _droppedAttachments = 0;
  bool _answered = false;
  Object? _failure;

  /// Stable token for why no model answer was delivered.
  String? cause;

  /// Links the fallback could list; research keeps its own.
  int sourceCount = 0;

  TurnClosing get outcome => _answered ? TurnClosing.model : TurnClosing.canned;

  void trimmed(ClosingContextTrim trim, int target) {
    lastTarget = target;
    _trimmedRows = math.max(_trimmedRows, trim.trimmedRows);
    _droppedAttachments = math.max(
      _droppedAttachments,
      trim.droppedAttachments,
    );
  }

  void answered() {
    _answered = true;
    cause = null;
  }

  void fail(String value) {
    if (!_answered) cause ??= value;
  }

  /// The answer, model-written or not, could not be saved.
  void persistFailed() {
    _answered = false;
    cause = 'persist_failed';
  }

  void failed(Object error) {
    _failure ??= error;
    fail(switch (error) {
      ModelCallFailure(kind: ModelCallFailureKind.budget) ||
      BudgetExceededException() => 'budget_blocked',
      ModelCallFailure(kind: ModelCallFailureKind.consent) ||
      AiTransferAdmissionException() => 'consent',
      ModelCallFailure(kind: ModelCallFailureKind.contentPolicy) =>
        'content_policy',
      ModelCallFailure(kind: ModelCallFailureKind.cancelled) ||
      AgentRunCancelledException() => 'cancelled',
      ModelCallFailure(kind: ModelCallFailureKind.contextOverflow) =>
        'context_overflow',
      ModelCallFailure(kind: ModelCallFailureKind.transport) => 'transport',
      ModelCallFailure(kind: ModelCallFailureKind.timedOut) ||
      TimeoutException() => 'timeout',
      ModelCallFailure() => 'model_unavailable',
      SessionPersistenceException() => 'persist_failed',
      // Any other error (admission, store, serializer): failureType names it.
      _ => 'unexpected',
    });
  }

  void log() {
    final elapsed = budget.active - _startedAt;
    final fields = <String, LogValue>{
      'closing': LogValue.token(outcome.name),
      'cause': LogValue.token(cause ?? 'none'),
      'elapsedMs': LogValue.elapsed(elapsed),
      'reserveMs': LogValue.elapsed(budget.reserve),
      'attempts': LogValue.count(requests),
      'sourceCount': LogValue.count(
        research ? sourceCount : budget.sources.length,
      ),
      'trimmedRows': LogValue.count(_trimmedRows),
      'droppedAttachments': LogValue.count(_droppedAttachments),
      'settlementWait': LogValue.token(budget.closingAdmission.settlement),
      'exemptHold': LogValue.flag(budget.closingAdmission.exemptHold),
      'timeLimit': LogValue.flag(budget.closingAdmission.atTimeLimit),
      'research': LogValue.flag(research),
      if (_failure != null) 'failureType': LogValue.errorType(_failure),
    };
    AppLogger.instance.event(
      _answered
          ? LogEvents.agentRuntimeClosingAnswer
          : LogEvents.agentRuntimeClosingAnswerDegraded,
      releaseVisible: true,
      fields: fields,
    );
    budget.turn.trace.record(
      AgentTraceKind.budget,
      status: _answered ? AgentTraceStatus.ok : AgentTraceStatus.error,
      data: {
        'action': 'closing',
        'closing': outcome.name,
        'cause': cause ?? 'none',
        'closingMs': elapsed.inMilliseconds,
        'attempts': requests,
        'trimmedRows': _trimmedRows,
        'droppedAttachments': _droppedAttachments,
        'settlementWait': budget.closingAdmission.settlement,
        'exemptHold': budget.closingAdmission.exemptHold,
        'timeLimit': budget.closingAdmission.atTimeLimit,
      },
    );
  }
}

class _TurnHandle implements TurnHandle {
  const _TurnHandle(this.request, this.events, this.outcome);
  final TurnRequest request;
  @override
  int get runId => request.scope.run.id;
  @override
  String get runSyncId =>
      request.scope.run.syncId ?? request.scope.token.syncId;
  @override
  final Stream<TurnEvent> events;
  @override
  final Future<TurnOutcome> outcome;
  @override
  void cancel() => request.scope.token.cancel();
}
