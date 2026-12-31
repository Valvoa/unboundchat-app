// SPDX-License-Identifier: MIT
import '../contracts/turn_analytics.dart';
import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:dio/dio.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/errors/provider_authentication.dart';
import '../../../../features/agent/domain/runtime/session_message.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../../../../features/models/data/repositories/model_repository.dart';
import '../../../../features/settings/data/providers/budget_provider.dart';
import '../../../api/model_server_tools.dart';
import '../../../api/openai_service.dart' show OpenAIException;
import '../../../api/openrouter/openrouter_client.dart';
import '../../../api/openrouter/openrouter_errors.dart' show parseRetryAfter;
import '../../../api/streaming_chunk.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../../../privacy/ai_transfer_consent_scope.dart';
import '../../../privacy/ai_transfer_client_admission.dart';
import '../contracts/capability_gateway.dart';
import '../contracts/model_call.dart';
import '../contracts/turn_types.dart';
import '../provider/runtime_privacy_admission.dart';
import '../provider/model_attempt_stream.dart';
import '../provider/model_attempt_trace.dart';
import '../../trace/agent_trace.dart';
import '../../../api/gemini_service.dart';
import '../../trace/agent_tool_fault.dart';
import 'prepared_model_request.dart';
import '../compression/context_compressor.dart';
import '../compression/token_estimator.dart';
import '../research/turn_work_budget.dart';

/// The complete model reply assembled from one streamed request.
class ModelCallResult {
  const ModelCallResult({
    required this.text,
    this.reasoning,
    required this.toolCalls,
    this.finishReason,
    this.usage,
    this.generationId,
    this.providerReplay,
    this.citations = const [],
    this.serverToolQueries = const [],
    required this.streamEndedCleanly,
    this.timedOut = false,
    required this.modelUsed,
    this.droppedToolNames = const [],
    this.sentThroughSeq,
  });
  final String text;
  final String? reasoning;
  final List<SessionToolCall> toolCalls;
  final String? finishReason;
  final TokenUsage? usage;
  final String? generationId;
  final Map<String, Object?>? providerReplay;
  final List<ModelCitation> citations;
  final List<String> serverToolQueries;
  final bool streamEndedCleanly;

  /// Whether a partial stream ended on a provider timeout.
  final bool timedOut;
  final UnifiedModel modelUsed;

  /// Tool calls that were still streaming when the connection dropped.
  ///
  /// None of them ran; the loop asks the model to redo them in smaller
  /// pieces.
  final List<String> droppedToolNames;
  final int? sentThroughSeq;
}

enum ModelCallFailureKind {
  transport,
  timedOut,
  auth,
  contextOverflow,
  contentPolicy,
  budget,
  consent,
  cancelled,
  unavailable,
}

/// A model request outcome that the turn loop must handle explicitly.
class ModelCallFailure with LoggableError implements Exception {
  const ModelCallFailure(
    this.kind, {
    this.partialText,
    this.admissionFailure,
    this.freeTierRejection,
    this.errorCode = AppErrorCode.providerApiError,
    this.rateLimit,
  });

  /// Stable provider refusal retained across the loop and localized UI boundary.
  @override
  final String errorCode;
  final OpenRouterException? freeTierRejection;
  final AiTransferAdmissionFailure? admissionFailure;
  final ModelCallFailureKind kind;
  final String? partialText;

  /// Set when a direct Google or OpenAI key was rate limited.
  final ProviderRateLimit? rateLimit;
}

/// Retries model requests and keeps a fallback model active for the turn.
class ModelCallRunner {
  ModelCallRunner({
    this.firstTokenObserver,
    this.recordFeature,
    required this.models,
    required this.gateway,
    Future<void> Function(Duration)? delay,
    math.Random? random,
    DateTime Function()? now,
  }) : _delay = delay,
       _random = random ?? math.Random(),
       _now = now ?? DateTime.now;
  final FirstTokenObserver? firstTokenObserver;
  final void Function(String)? recordFeature;
  final _analytics = TurnAnalytics();
  final AgentModelResolver models;
  final RuntimeCapabilityGateway gateway;
  final Future<void> Function(Duration)? _delay;
  final math.Random _random;
  final DateTime Function() _now;

  /// All provider dispatches, repairs, resends and fallback share this cap.
  static const totalAttemptLimit = 4;

  /// Retry waiting cannot consume an unbounded part of a turn.
  static const retryWaitLimit = Duration(minutes: 3);
  UnifiedModel? _stickyFallback;

  /// Messages before this index lost their replay to a provider refusal;
  /// later calls in the turn send them without it too.
  int _replayRefusedBefore = 0;

  bool get usingFallback => _stickyFallback != null;
  UnifiedModel activeModel(UnifiedModel primary) => _stickyFallback ?? primary;

  bool _eligibleFallback(UnifiedModel fallback, UnifiedModel primary) {
    final required = models.profileFor(primary);
    final available = models.profileFor(fallback);
    return (!required.supportsTools || available.supportsTools) &&
        (!required.supportsVision || available.supportsVision);
  }

  void activateFallback(
    UnifiedModel? fallback,
    UnifiedModel primary,
    RuntimeTurnScope scope,
    void Function(TurnEvent) emit,
  ) {
    if (_stickyFallback != null ||
        fallback == null ||
        fallback.uniqueKey == primary.uniqueKey ||
        !_eligibleFallback(fallback, primary)) {
      return;
    }
    _stickyFallback = fallback;
    scope.trace.record(
      AgentTraceKind.modelFallback,
      data: {
        'fromModel': primary.id,
        'toModel': fallback.id,
        'cause': 'primary_unavailable',
      },
    );
    emit(
      FallbackActivated(
        runId: scope.run.id,
        at: DateTime.now(),
        fromModelId: primary.id,
        toModelId: fallback.id,
      ),
    );
  }

  Future<ModelCallResult> run({
    required RuntimeTurnScope scope,
    required ModelRequestPreparer prepare,
    required UnifiedModel model,
    UnifiedModel? fallback,
    required void Function(TurnEvent) emit,
    bool dropTools = false,
    int iteration = 1,
    bool isGraceCall = false,
    int maxAttempts = 3,
    bool plainWebSearch = false,
    int requestLimit = totalAttemptLimit,
  }) async {
    // [requestLimit] caps every dispatch of this call: retries, stream
    // resends, replay repairs and the fallback model alike.
    final dispatchLimit = math.min(requestLimit, totalAttemptLimit);
    final choices = <UnifiedModel>[_stickyFallback ?? model];
    if (_stickyFallback == null &&
        fallback != null &&
        fallback.uniqueKey != model.uniqueKey &&
        _eligibleFallback(fallback, model)) {
      choices.add(fallback);
    }
    final analytics = scope.analytics ?? _analytics;
    analytics.turnStartedAt ??= _now();
    var sent = const <ChatMessage>[];
    var replayStripped = false;
    // Preserve immediate fresh-connection resends, but every dispatch now
    // consumes the shared attempt budget, including repairs and fallback.
    var streamResends = 0;
    var lastTransportTimedOut = false;
    // The final failure names the last refusal, so a rate limit is not
    // reported as a lost connection.
    var lastTransportErrorCode = AppErrorCode.providerApiError;
    ProviderRateLimit? lastRateLimit;
    var retryAfterOutlastsTurn = false;
    var totalAttempts = 0;
    var retryWait = Duration.zero;
    for (var modelIndex = 0; modelIndex < choices.length; modelIndex++) {
      final current = choices[modelIndex];
      final service = await Future.any([
        models.serviceFor(current),
        scope.token.cancelled.then((_) {
          throw const ModelCallFailure(ModelCallFailureKind.cancelled);
        }),
      ]);
      _requireCurrent(scope);
      if (service == null) {
        if (modelIndex == 0 && choices.length > 1) {
          activateFallback(choices[1], current, scope, emit);
          continue;
        }
        throw const ModelCallFailure(ModelCallFailureKind.unavailable);
      }
      requireRuntimePrivacyRecipient(scope.token, current, service);
      // Check once before the retry and stream loops. Dart 3.12 AOT can
      // hoist an in-loop field read above its type check and save an invalid
      // reference across await for other service types.
      final usesFreeTier = service is OpenRouterService && service.isFreeTier;
      // The last wait this model's provider named and when, for a later
      // refusal that names none. Kept apart: their sum can pass DateTime.
      ({Duration wait, DateTime at})? namedWait;
      final attemptCap = modelIndex == 0 && choices.length > 1
          ? dispatchLimit - 1
          : dispatchLimit;
      for (
        var attempt = 1;
        attempt <= maxAttempts && totalAttempts < attemptCap;
        attempt++
      ) {
        _requireCurrent(scope);
        final request = await prepare(current);
        _requireCurrent(scope);
        final tools = request.tools;
        final serverTools = request.serverTools;
        sent = withoutProviderReplay(
          request.messages,
          before: _replayRefusedBefore,
        );
        // Final wire projection can include attachment text absent from the
        // session estimate. Route overflow through normal forced compaction
        // instead of sending an unexpectedly huge, slow, expensive request.
        if (const TokenEstimator().request(sent, dropTools ? const [] : tools) >
            effectiveContextTokenCeiling) {
          throw const ModelCallFailure(ModelCallFailureKind.contextOverflow);
        }
        emit(
          ModelCallStarted(
            runId: scope.run.id,
            at: DateTime.now(),
            iteration: iteration,
            modelId: current.id,
            attempt: attempt,
            isGraceCall: isGraceCall,
            isFallback: modelIndex > 0 || _stickyFallback != null,
          ),
        );
        final admission = await gateway
            .admitPaidModelCall(scope, current)
            .onError<BudgetExceededException>(
              (_, _) =>
                  throw const ModelCallFailure(ModelCallFailureKind.budget),
            );
        totalAttempts++;
        final attemptTrace = ModelAttemptTrace(
          trace: scope.trace,
          model: current.id,
          attempt: totalAttempts,
          now: _now,
          provider: current.provider.name,
          messages: sent,
          toolCount: (dropTools ? 0 : tools.length) + serverTools.length,
        );
        String? generationId;
        TokenUsage? usage;
        unawaited(
          scope.token.cancelled.then((_) {
            // Provider cleanup can outlive the work budget. Record revocation
            // before the summary closes the trace; finish is idempotent when
            // the retained provider owner later joins and settles its usage.
            attemptTrace.finish(
              usage: usage,
              generationId: generationId,
              error: const ModelAttemptCancelled(),
              cancelled: true,
              cancelledFault: _cancelledFault(scope),
            );
          }),
        );
        // The provider accepted the request and began streaming.
        var streamStarted = false;
        // Answer text reached the turn during this attempt.
        var textEmitted = false;
        // Tool calls whose arguments began streaming during this attempt.
        final pendingTools = <String>[];
        var settlementStarted = false;
        String? cancelledText;
        try {
          _requireCurrent(scope);
          final text = StringBuffer();
          final reasoning = StringBuffer();
          final calls = <SessionToolCall>[];
          final citations = <ModelCitation>[];
          final recordedSourceUrls = <String>{};
          final citationKeys = <(String, String?, int?, int?)>{};
          final queries = <String>[];
          var observedServerCalls = 0;
          Map<String, Object?>? replay;
          String? finish;
          var clean = true;
          Object? streamFailure;
          var dropped = const <String>[];
          final cancelToken = CancelToken();
          unawaited(scope.token.cancelled.then((_) => cancelToken.cancel()));
          try {
            await for (final chunk in modelAttemptStream(
              () => service.streamMessage(
                modelId: current.id,
                maxTokens: models.profileFor(current).maxOutputTokens,
                transferPurpose: AiTransferPurpose.agent,
                transferOperation: scope.token.transferOperation,
                zdrEnabled: scope.token.zdrEnabled,
                requestIsCurrent: () => scope.token.requestIsCurrent,
                messages: sent,
                promptCache: request.cache,
                captureProviderReplay: true,
                tools: dropTools
                    ? null
                    : tools.map((t) => Map<String, dynamic>.from(t)).toList(),
                serverTools: serverTools
                    .where(
                      (tool) =>
                          current.provider != ApiProviderType.chatGpt ||
                          tool is! ModelWebFetch,
                    )
                    .toList(),
                // The legacy web plugin is the plain path's only search: a
                // turn with tools searches through its server tool instead.
                webSearchEnabled:
                    plainWebSearch &&
                    current.provider == ApiProviderType.openRouter &&
                    tools.isEmpty,
                onServerToolActivity: (activity) {
                  if (activity.count > observedServerCalls) {
                    scope.analytics?.toolCalls +=
                        activity.count - observedServerCalls;
                    observedServerCalls = activity.count;
                  }
                  if (activity.count > 0 && recordFeature != null) {
                    final origin = scope.analytics?.asked == true
                        ? 'asked'
                        : 'auto';
                    recordFeature?.call('tool_web_$origin');
                  }
                  queries.addAll(activity.queries);
                  emit(
                    ServerToolActivityEvent(
                      runId: scope.run.id,
                      at: DateTime.now(),
                      iteration: iteration,
                      count: activity.count,
                      queries: activity.queries,
                    ),
                  );
                },
                cancelToken: cancelToken,
              ),
              cancelToken: cancelToken,
              cancelled: scope.token.cancelled,
              onProgress: attemptTrace.progress,
              onReasoningTokens: (count) =>
                  attemptTrace.reasoningTokens = count,
              workBudget: TurnWorkBudget.forTurn(scope),
              joinCancellation: true,
            )) {
              if (scope.token.isCancelled ||
                  !scope.token.accountWritesAllowed) {
                throw const ModelCallFailure(ModelCallFailureKind.cancelled);
              }
              attemptTrace.observe(chunk);
              streamStarted = true;
              if (chunk.content case final delta?) {
                if (delta.isNotEmpty) {
                  textEmitted = true;
                  if (!analytics.firstTokenSeen &&
                      firstTokenObserver != null &&
                      scope.kind == TurnKind.live) {
                    analytics.firstTokenSeen = true;
                    firstTokenObserver?.call(
                      models.profileFor(scope.model).supportsTools &&
                              !usesFreeTier
                          ? 'agent'
                          : 'plain',
                      usesFreeTier
                          ? 'free'
                          : switch (current.provider) {
                              ApiProviderType.openRouter => 'openrouter',
                              ApiProviderType.openAi => 'openai',
                              ApiProviderType.google => 'google',
                              ApiProviderType.chatGpt => 'chatgpt',
                              ApiProviderType.selfHosted => 'self_hosted',
                            },
                      _now().difference(analytics.turnStartedAt!),
                      const TokenEstimator().request(sent, tools),
                      scope.analytics?.toolCalls ?? 0,
                    );
                  }
                }
                text.write(delta);
                emit(
                  AssistantTextDelta(
                    runId: scope.run.id,
                    at: DateTime.now(),
                    iteration: iteration,
                    delta: delta,
                  ),
                );
              }
              if (chunk.reasoning case final delta?) {
                reasoning.write(delta);
                emit(
                  ReasoningDelta(
                    runId: scope.run.id,
                    at: DateTime.now(),
                    iteration: iteration,
                    delta: delta,
                  ),
                );
              }
              if (chunk.generationId != null) generationId = chunk.generationId;
              if (chunk.usage != null) usage = chunk.usage;
              if (chunk.providerReplay case final captured?) {
                replay = {
                  ...captured,
                  'provider': current.provider.name,
                  'modelId': current.id,
                };
              }
              if (chunk.toolCallStarted case final name?) {
                pendingTools.add(name);
              }
              if (chunk.finishReason != null) finish = chunk.finishReason;
              if (chunk.toolCalls case final raw?) {
                for (final entry in raw) {
                  final function = entry['function'];
                  if (function is! Map) continue;
                  calls.add(
                    SessionToolCall(
                      id: entry['id'] as String? ?? '',
                      name: function['name'] as String? ?? '',
                      argumentsJson: function['arguments'] as String? ?? '{}',
                    ),
                  );
                }
              }
              if (chunk.citations case final raw?) {
                final newSources = <String>[
                  for (final source in raw)
                    if (recordedSourceUrls.add(source.url)) source.url,
                ];
                if (newSources.isNotEmpty) {
                  _requireCurrent(scope);
                  await gateway.recordSearchSourceUrls(scope, newSources);
                  _requireCurrent(scope);
                }
                // Providers may repeat their accumulated annotations on each
                // text chunk. Keep distinct source spans in first-seen order.
                for (final c in raw) {
                  if (citationKeys.add((
                    c.url,
                    c.title,
                    c.startIndex,
                    c.endIndex,
                  ))) {
                    citations.add(
                      ModelCitation(
                        url: c.url,
                        title: c.title,
                        startIndex: c.startIndex,
                        endIndex: c.endIndex,
                      ),
                    );
                  }
                }
              }
            }
          } catch (error) {
            if (scope.token.isCancelled || !scope.token.accountWritesAllowed) {
              if (calls.isEmpty && pendingTools.isEmpty && text.isNotEmpty) {
                cancelledText = text.toString();
              }
              throw ModelCallFailure(
                ModelCallFailureKind.cancelled,
                partialText: cancelledText,
              );
            }
            // Hermes (agent/chat_completion_helpers.py, "Streaming failed
            // after partial delivery, not retrying" and the partial-stream
            // stub): once answer text was delivered, any error keeps that
            // text as a partial answer the loop continues, and a tool call
            // cut mid-stream is never run. Before useful output, the outer
            // handler may retry within the shared budget.
            if (text.isEmpty &&
                reasoning.isEmpty &&
                finish != 'content_filter') {
              // No answer was accepted and no tool was dispatched. Preserve
              // the transport cause so the shared retry budget can resend;
              // the interrupted cohort is local to this discarded attempt.
              rethrow;
            }
            // Useful output was accepted: preserve it without replaying a paid
            // generation, and never dispatch an interrupted tool cohort.
            calls.clear();
            clean = false;
            streamFailure = error;
            dropped = List.unmodifiable(pendingTools);
          }
          if (scope.token.isCancelled || !scope.token.accountWritesAllowed) {
            throw ModelCallFailure(
              ModelCallFailureKind.cancelled,
              partialText: calls.isEmpty && pendingTools.isEmpty
                  ? text.toString()
                  : null,
            );
          }
          final filtered = finish == 'content_filter'
              ? ModelCallFailure(
                  ModelCallFailureKind.contentPolicy,
                  partialText: text.toString(),
                )
              : null;
          attemptTrace.finish(
            usage: usage,
            generationId: generationId,
            error: filtered ?? streamFailure,
            timedOut: streamFailure != null && isTimeout(streamFailure),
          );
          settlementStarted = true;
          await gateway.recordModelCallUsage(
            scope,
            model: current,
            generationId: generationId,
            usage: usage,
            admission: admission,
            failure: filtered ?? streamFailure,
          );
          if (filtered != null) {
            AppLogger.instance.event(
              LogEvents.agentOrchestratorRunDegraded,
              fields: {
                'errorCode': LogValue.errorCode(
                  AppErrorCode.providerContentPolicyViolation,
                ),
                'failureType': LogValue.errorType(filtered),
                'phase': LogValue.token('model_finish'),
              },
            );
            throw filtered;
          }
          return ModelCallResult(
            text: text.toString(),
            reasoning: reasoning.isEmpty ? null : reasoning.toString(),
            toolCalls: calls,
            finishReason: finish,
            usage: usage,
            generationId: generationId,
            citations: citations,
            serverToolQueries: queries,
            streamEndedCleanly: clean,
            timedOut: streamFailure != null && isTimeout(streamFailure),
            modelUsed: current,
            providerReplay: replay,
            droppedToolNames: dropped,
            sentThroughSeq: request.sentThroughSeq,
          );
        } catch (error) {
          attemptTrace.finish(
            usage: usage,
            generationId: generationId,
            error: error,
            timedOut: isTimeout(error),
            cancelled:
                scope.token.isCancelled || !scope.token.accountWritesAllowed,
            cancelledFault: _cancelledFault(scope),
          );
          if (settlementStarted) rethrow;
          settlementStarted = true;
          await gateway.recordModelCallUsage(
            scope,
            model: current,
            generationId: generationId,
            usage: usage,
            admission: admission,
            failure: error,
          );
          // The dropped attempt keeps its own cost hold (recorded just
          // above); a re-sent request is a new admission.
          final resend =
              (streamStarted &&
              !textEmitted &&
              isConnectionLost(error) &&
              streamResends < maxStreamResends &&
              totalAttempts < attemptCap);
          if (resend) {
            streamResends++;
            scope.trace.record(
              AgentTraceKind.modelRetry,
              data: {
                'cause': modelFaultCode(error),
                'delayMs': 0,
                'layer': 'stream_resend',
              },
            );
            emit(
              RetryScheduled(
                runId: scope.run.id,
                at: DateTime.now(),
                attempt: attempt,
                delay: Duration.zero,
                reasonCode: 'stream_resend',
              ),
            );
            attempt--;
            continue;
          }
          if (!replayStripped &&
              totalAttempts < attemptCap &&
              isReplayRejection(error)) {
            final stripped = withoutProviderReplay(sent, before: sent.length);
            if (!identical(stripped, sent)) {
              // A repaired request is still a new paid dispatch. It consumes
              // the same budget as every other retry.
              scope.trace.record(
                AgentTraceKind.modelRetry,
                data: {
                  'cause': 'provider_replay_rejected',
                  'delayMs': 0,
                  'layer': 'request_repair',
                },
              );
              replayStripped = true;
              _replayRefusedBefore = math.max(
                _replayRefusedBefore,
                sent.length,
              );
              sent = stripped;
              AppLogger.instance.event(
                LogEvents.agentRuntimeSerializationDegraded,
                fields: {'repair': LogValue.token('provider_replay_stripped')},
              );
              attempt--;
              continue;
            }
          }
          final kind = _classify(error);
          if (kind == ModelCallFailureKind.transport) {
            lastTransportTimedOut = isTimeout(error);
            lastTransportErrorCode =
                modelFailureErrorCode(error) ?? AppErrorCode.providerApiError;
            lastRateLimit = _directRateLimit(error, current);
            if (lastRateLimit?.wait case final wait?) {
              namedWait = (wait: wait, at: _now());
            } else if ((lastRateLimit, namedWait) case (
              final limit?,
              final named?,
            )) {
              lastRateLimit = ProviderRateLimit(
                provider: limit.provider,
                statusCode: limit.statusCode,
                // Zero or less once it has passed, which the notice omits.
                wait: named.wait - _now().difference(named.at),
              );
            }
          }
          if (kind != ModelCallFailureKind.transport ||
              (attempt == maxAttempts || totalAttempts >= attemptCap)) {
            if (kind != ModelCallFailureKind.transport) {
              throw ModelCallFailure(
                kind,
                errorCode:
                    modelFailureErrorCode(error) ??
                    AppErrorCode.providerApiError,
                freeTierRejection: _freeTierRejection(error),
                admissionFailure: error is AiTransferAdmissionException
                    ? error.reason
                    : error is DioException &&
                          error.error is AiTransferAdmissionException
                    ? (error.error as AiTransferAdmissionException).reason
                    : error is ModelCallFailure
                    ? error.admissionFailure
                    : null,
                partialText: error is ModelCallFailure
                    ? error.partialText
                    : null,
                rateLimit: _directRateLimit(error, current),
              );
            }
            break;
          }
          final wait = _retryDelay(error, totalAttempts);
          if (retryWait + wait > retryWaitLimit) break;
          if (_outlastsTurn(scope, error, wait)) {
            // Report the refusal now instead of sleeping past the budget.
            retryAfterOutlastsTurn = true;
            break;
          }
          retryWait += wait;
          scope.trace.record(
            AgentTraceKind.modelRetry,
            data: {
              'cause': modelFaultCode(error),
              'delayMs': wait.inMilliseconds,
              'layer': 'runner',
            },
          );
          emit(
            RetryScheduled(
              runId: scope.run.id,
              at: DateTime.now(),
              attempt: attempt + 1,
              delay: wait,
              reasonCode: 'provider_retry',
            ),
          );
          await _waitForRetry(scope, wait);
          streamResends = 0;
        }
      }
      streamResends = 0;
      if (modelIndex == 0 &&
          choices.length > 1 &&
          totalAttempts < dispatchLimit) {
        scope.trace.record(
          AgentTraceKind.modelFallback,
          data: {
            'fromModel': current.id,
            'toModel': choices[1].id,
            'cause': 'primary_attempts_exhausted',
          },
        );
        _stickyFallback = choices[1];
        emit(
          FallbackActivated(
            runId: scope.run.id,
            at: DateTime.now(),
            fromModelId: current.id,
            toModelId: choices[1].id,
          ),
        );
      }
    }
    AppLogger.instance.event(
      LogEvents.agentOrchestratorRunDegraded,
      fields: {
        'phase': LogValue.token('model_retries_exhausted'),
        'errorCode': LogValue.errorCode(
          lastTransportTimedOut
              ? AppErrorCode.providerTimeout
              : lastTransportErrorCode,
        ),
        'attempt': LogValue.count(totalAttempts),
        if (retryAfterOutlastsTurn)
          'reason': LogValue.token('retry_after_outlasts_turn'),
      },
    );
    if (lastTransportTimedOut) {
      throw const ModelCallFailure(ModelCallFailureKind.timedOut);
    }
    throw ModelCallFailure(
      ModelCallFailureKind.transport,
      errorCode: lastTransportErrorCode,
      rateLimit: lastRateLimit,
    );
  }

  /// The rate limit [error] reports for the person's own Google or OpenAI
  /// key; null for every other error and provider.
  static ProviderRateLimit? _directRateLimit(Object error, UnifiedModel model) {
    return switch ((model.provider, error)) {
      (
        ApiProviderType.google,
        GeminiException(
          code: 'rate_limit',
          :final statusCode,
          :final requestedWait,
        ),
      ) =>
        ProviderRateLimit(
          provider: model.provider,
          // Google may stream RESOURCE_EXHAUSTED without its number.
          statusCode: statusCode ?? HttpStatus.tooManyRequests,
          wait: requestedWait,
        ),
      (
        ApiProviderType.openAi,
        OpenAIException(
          code: 'rate_limit',
          :final statusCode,
          :final requestedWait,
          :final quotaExhausted,
        ),
      ) =>
        ProviderRateLimit(
          provider: model.provider,
          statusCode: statusCode ?? HttpStatus.tooManyRequests,
          // Waiting does not refill a used-up quota.
          wait: quotaExhausted ? null : requestedWait,
        ),
      _ => null,
    };
  }

  /// The free service's own refusal a final failure keeps for the turn: a
  /// request it refused, or the app credential it did not accept (the
  /// person has no key of their own to check).
  static OpenRouterException? _freeTierRejection(Object error) {
    if (error is ModelCallFailure) return error.freeTierRejection;
    return error is OpenRouterException &&
            (error.code == ApiErrorCode.freeTierBadRequest ||
                error.code == ApiErrorCode.freeTierAttachmentLimit ||
                error.isFreeTierContextOverflow ||
                error.isFreeTierAuthFailure)
        ? error
        : null;
  }

  /// Preserve timeout identity after retries without changing retry admission.
  static bool isTimeout(Object error) => isModelAttemptTimeout(error);

  /// Immediate fresh-connection re-sends per attempt (Hermes
  /// `HERMES_STREAM_RETRIES` default).
  static const maxStreamResends = 2;

  void _requireCurrent(RuntimeTurnScope scope) {
    if (scope.token.isCancelled || !scope.token.accountWritesAllowed) {
      throw const ModelCallFailure(ModelCallFailureKind.cancelled);
    }
    scope.token.requirePrivacyCurrent();
  }

  Future<void> _waitForRetry(RuntimeTurnScope scope, Duration duration) async {
    void requireCurrent() {
      if (scope.token.isCancelled || !scope.token.accountWritesAllowed) {
        throw const ModelCallFailure(ModelCallFailureKind.cancelled);
      }
      scope.token.requirePrivacyCurrent();
    }

    requireCurrent();
    Timer? timer;
    final injected = _delay;
    final Future<void> waiting;
    if (injected != null) {
      waiting = injected(duration);
    } else {
      final elapsed = Completer<void>();
      timer = Timer(duration, elapsed.complete);
      waiting = elapsed.future;
    }
    try {
      // Future.any observes late injected errors after cancellation. The native
      // timer belongs to this wait and is removed before its owner settles.
      await Future.any<void>([
        waiting,
        scope.token.cancelled.then((_) {
          throw const ModelCallFailure(ModelCallFailureKind.cancelled);
        }),
      ]);
      requireCurrent();
    } finally {
      timer?.cancel();
    }
  }

  /// Whether [error] is a lost connection rather than a provider verdict.
  ///
  /// Hermes (agent/error_classifier.py step 8 "Transport / timeout
  /// heuristics"): connection errors, timeouts and stream parse errors are
  /// `FailoverReason.timeout`, retryable. OpenRouterService reports them as
  /// an [OpenRouterException] without a status once it has stopped its own
  /// pre-acceptance retries.
  static bool isConnectionLost(Object error) {
    if (error is OpenRouterException) {
      return error.statusCode == null &&
          (error.code == ApiErrorCode.networkError ||
              error.code == ApiErrorCode.timeout ||
              error.code == 'stream_error');
    }
    if (error is SocketException ||
        error is HttpException ||
        error is TimeoutException) {
      return true;
    }
    return error is DioException &&
        error.response == null &&
        (error.type == DioExceptionType.connectionTimeout ||
            error.type == DioExceptionType.receiveTimeout ||
            error.type == DioExceptionType.sendTimeout ||
            error.type == DioExceptionType.connectionError);
  }

  /// Whether a provider refused the replayed reasoning in the request.
  ///
  /// OpenRouter: encrypted reasoning from another upstream ("can only be
  /// processed by the provider that created it", "from multiple providers").
  /// Hermes (agent/error_classifier.py thinking-signature recovery): an
  /// Anthropic thinking block whose signature no longer matches, or a latest
  /// thinking block that "cannot be modified".
  static bool isReplayRejection(Object error) {
    if (error is! OpenRouterException || error.statusCode != 400) return false;
    final text = '${error.rawMessage ?? ''} ${error.message}'.toLowerCase();
    if (text.contains('encrypted') &&
        (text.contains('reasoning') || text.contains('compaction'))) {
      return true;
    }
    return text.contains('thinking') &&
        (text.contains('signature') ||
            text.contains('cannot be modified') ||
            text.contains('must remain as they were'));
  }

  /// [messages] with provider replay removed from the first [before] rows.
  ///
  /// Returns [messages] itself when none of those rows carried replay.
  static List<ChatMessage> withoutProviderReplay(
    List<ChatMessage> messages, {
    required int before,
  }) {
    final end = math.min(before, messages.length);
    if (messages.take(end).every((message) => message.providerReplay == null)) {
      return messages;
    }
    return [
      for (var i = 0; i < messages.length; i++)
        i >= end || messages[i].providerReplay == null
            ? messages[i]
            : ChatMessage(
                role: messages[i].role,
                content: messages[i].content,
                sourceData: messages[i].sourceData,
                images: messages[i].images,
                files: messages[i].files,
                audioFiles: messages[i].audioFiles,
                toolCalls: messages[i].toolCalls,
                toolCallId: messages[i].toolCallId,
              ),
    ];
  }

  ModelCallFailureKind _classify(Object error) {
    if (error is ModelCallFailure) return error.kind;
    if (error is BudgetExceededException) return ModelCallFailureKind.budget;
    if (error is CompletedFunctionCallFailure) {
      // The provider guard rejected the entire cohort before tool dispatch.
      // Re-admit a bounded request; never repair or execute its malformed calls.
      return ModelCallFailureKind.transport;
    }
    if (error is AiTransferAdmissionException ||
        (error is DioException &&
            error.error is AiTransferAdmissionException)) {
      return ModelCallFailureKind.consent;
    }
    if (error is OpenRouterException &&
        (error.code == ApiErrorCode.freeTierBadRequest ||
            error.code == ApiErrorCode.freeTierAttachmentLimit ||
            // A per-network free-tier quota, not a burst limit: it does not
            // clear within a retry wait (legacy streamMessage never retries
            // it either). Its 429 must not reach the retryable set below.
            error.code == ApiErrorCode.freeTierClientLimit ||
            error.code == ApiErrorCode.freeTierNamingLimit)) {
      return ModelCallFailureKind.unavailable;
    }
    final faultCode = modelFaultCode(error);
    if (faultCode == AgentFaultCode.modelContextOverflow) {
      return ModelCallFailureKind.contextOverflow;
    }
    if (faultCode == AgentFaultCode.quotaExhausted) {
      return ModelCallFailureKind.unavailable;
    }
    if (error is GeminiException && error.isTransientCapacityRejection) {
      return ModelCallFailureKind.transport;
    }
    if ({
      AgentFaultCode.http429,
      AgentFaultCode.http5xx,
      AgentFaultCode.rateLimited,
      AgentFaultCode.timeout,
      AgentFaultCode.networkUnreachable,
    }.contains(faultCode)) {
      return ModelCallFailureKind.transport;
    }
    if (faultCode == AgentFaultCode.http401 ||
        (faultCode == AgentFaultCode.http403 && _refusesCredential(error))) {
      return ModelCallFailureKind.auth;
    }
    if (isConnectionLost(error)) return ModelCallFailureKind.transport;
    if (error is OpenRouterException) {
      if (error.code == ApiErrorCode.contextLength) {
        return ModelCallFailureKind.contextOverflow;
      }
      if (error.code == ApiErrorCode.contentPolicy) {
        return ModelCallFailureKind.contentPolicy;
      }
      if (error.statusCode == 401 ||
          (error.statusCode == 403 && _refusesCredential(error))) {
        return ModelCallFailureKind.auth;
      }
      if ({408, 425, 429, 500, 502, 503, 504, 529}.contains(error.statusCode)) {
        return ModelCallFailureKind.transport;
      }
      // A rate limit or overload the provider reported without a status
      // (Hermes classifies both by message as retryable).
      if (error.statusCode == null &&
          (error.code == ApiErrorCode.rateLimit ||
              error.code == ApiErrorCode.serviceUnavailable)) {
        return ModelCallFailureKind.transport;
      }
      return ModelCallFailureKind.unavailable;
    }
    if (error is SocketException || error is TimeoutException) {
      return ModelCallFailureKind.transport;
    }
    if (error is DioException) {
      if (error.response?.statusCode == 400) {
        final detail = error.response?.data.toString().toLowerCase() ?? '';
        if (detail.contains('context_length') ||
            detail.contains('maximum context') ||
            detail.contains('context window')) {
          return ModelCallFailureKind.contextOverflow;
        }
      }
      if (error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.connectionError ||
          {
            408,
            425,
            429,
            500,
            502,
            503,
            504,
            529,
          }.contains(error.response?.statusCode)) {
        return ModelCallFailureKind.transport;
      }
      if (error.response?.statusCode == 401 ||
          (error.response?.statusCode == 403 && _refusesCredential(error))) {
        return ModelCallFailureKind.auth;
      }
    }
    return ModelCallFailureKind.unavailable;
  }

  /// Whether a 403 names the presented credential (#1288): a typed provider
  /// error says so through [ProviderCredentialRefusal.credentialRejected] or a
  /// free-tier app-credential refusal. A plain 403 (a proxy or web filter
  /// block page, a permission policy) is a generic model failure. A raw
  /// [DioException] with no typed provider error inside carries no such
  /// verdict and keeps its auth meaning.
  static bool _refusesCredential(Object error) {
    final refusal = switch (error) {
      ProviderCredentialRefusal() => error,
      DioException(error: final ProviderCredentialRefusal nested) => nested,
      _ => null,
    };
    return refusal == null ||
        refusal.credentialRejected ||
        (refusal is OpenRouterException && refusal.isFreeTierAuthFailure);
  }

  Duration _retryDelay(Object error, int attempt) {
    final providerWait = switch (error) {
      GeminiException(:final retryAfter?) => retryAfter,
      OpenAIException(:final retryAfter?) => retryAfter,
      _ => null,
    };
    if (providerWait != null) {
      return Duration(
        milliseconds: providerWait.inMilliseconds.clamp(0, 60000),
      );
    }
    if (error is DioException) {
      // An unreadable header falls through to the jitter below.
      final asked = parseRetryAfter(error.response?.headers, now: _now());
      if (asked != null) return asked;
    }
    // Hermes agent/retry_utils.py `jittered_backoff(retry_count,
    // base_delay=2.0, max_delay=60.0)` (agent/conversation_loop.py main
    // retry wait): min(2 * 2^(n-1), 60) plus uniform jitter up to half that.
    final base = math.min(60, 2 * math.pow(2, attempt - 1)).toDouble();
    final jitter = Duration(
      milliseconds: ((base + _random.nextDouble() * 0.5 * base) * 1000).round(),
    );
    // A server that names its wait (the free-tier cooldown, an upstream
    // limit) refuses an earlier retry again, so never come back sooner.
    final asked = error is OpenRouterException ? error.retryAfter : null;
    return asked != null && asked > jitter ? asked : jitter;
  }

  /// Whether a server-named wait reaches past the turn's remaining work, so
  /// a retry could only start after the turn should have ended.
  bool _outlastsTurn(RuntimeTurnScope scope, Object error, Duration wait) {
    if (error is! OpenRouterException || error.retryAfter == null) {
      return false;
    }
    final budget = TurnWorkBudget.forTurn(scope);
    if (budget == null) return false;
    // A closing call has no work time left, only its own window.
    final remaining = budget.summarizing
        ? budget.closingLeft
        : budget.remaining;
    return wait >= remaining;
  }

  /// Why a cancelled attempt was cut, the same at both places that finish it.
  ///
  /// At the work time limit the budget revokes only the call's own token,
  /// after the limit is recorded; a Stop cancels the run's root token and an
  /// account change revokes account writes. Only the first reads as the work
  /// time limit; the attempt stays cancelled either way.
  String _cancelledFault(RuntimeTurnScope scope) {
    final budget = TurnWorkBudget.forTurn(scope);
    return budget != null &&
            budget.exhausted &&
            !budget.turn.token.isCancelled &&
            scope.token.accountWritesAllowed
        ? AgentFaultCode.budgetExhausted
        : AgentFaultCode.cancelled;
  }
}
