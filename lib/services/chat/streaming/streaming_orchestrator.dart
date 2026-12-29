// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/async/bounded.dart';
import '../../../core/config/interaction_budgets.dart';
import '../../../core/database/tables.dart' as tables;
import '../../../core/local_data/local_data_identity.dart';
import '../../../core/local_data/local_data_partition_controller.dart';
import '../../../core/metrics/ttfm_metric.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/chat/data/providers/web_search_settings_provider.dart';
import '../../../features/chat/data/repositories/attachment_repository.dart';
import '../../../features/chat/domain/provider_failover_notice.dart';
import '../../../features/chat/presentation/providers/chat_providers.dart'
    show messageRepositoryProvider;
import '../../../features/chat/domain/repositories/message_repository.dart';
import '../../../features/models/data/repositories/model_repository.dart';
import '../../../features/settings/data/providers/budget_provider.dart';
import '../../../features/settings/data/providers/budget_warning_localizer.dart';
import '../../../shared/providers/app_localizations_provider.dart';
import '../../../features/models/domain/model_settings.dart';
import '../../../features/self_hosted/data/providers/self_hosted_providers.dart';
import '../../api/gemini_service.dart';
import '../../api/codex_service.dart';
import '../../api/openrouter_service.dart';
import '../../api/self_hosted_service.dart';
import '../../api/streaming_chunk.dart';
import '../../analytics/crash_report_classifier.dart';
import '../../cost/cost_reservation_ledger.dart';
import '../../cost/generation_cost_recorder.dart';
import '../../free_tier/free_tier_providers.dart';
import '../../free_tier/free_tier_status_refresh.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../privacy/ai_transfer_client_admission.dart'
    show AiTransferAdmissionException, AiTransferAdmissionFailure;
import '../../storage/secure_storage_provider.dart';
import '../../storage/secure_storage_service.dart' show ApiProvider;
import '../chat_message_history_builder.dart';
import '../chat_history_attachment_cache.dart';
import '../openrouter_catalog_id.dart';
import '../chat_streaming_service.dart';
import '../provider_message_converter.dart';
import 'repetition_guard.dart';

part 'streaming_orchestrator_cost.dart';
part 'streaming_orchestrator_settlement.dart';
part 'streaming_orchestrator_continuation_admission.dart';
part 'streaming_orchestrator_initial_stream.dart';
part 'streaming_orchestrator_failover.dart';
part 'streaming_orchestrator_persistence.dart';

/// Cost-fetch callback signature. Implemented by ChatStreamingService —
/// extracted to a typedef so the orchestrator does not need a direct
/// back-reference to the service.
typedef CostFetcher =
    Future<GenerationInfo?> Function({
      required String generationId,
      required int messageId,
      required int conversationId,
      required String apiKeyHash,
      required LocalDataIdentity originIdentity,
      required bool persistMessageCost,
      GenerationInfo? knownGenerationInfo,
      String? modelId,
      TokenUsage? streamedUsage,
    });

/// Localized copy emitted by [StreamingOrchestrator] into assistant
/// content. The orchestrator runs without a `BuildContext`, so it
/// receives copy via this struct instead of calling `AppLocalizations`
/// directly — mirroring the pattern used by
/// `BackgroundStreamingService` for its notification copy.
class StreamingStrings {
  /// Synthetic assistant message shown when the agentic tool-call loop
  /// hits its iteration cap. `cap` is the configured budget — the same
  /// number of executions the loop performed.
  final String Function(int cap) toolIterationLimitReached;

  /// Notice appended to an assistant message when the repetition guard stops a
  /// runaway response (the model got stuck repeating itself). Mirrors
  /// `lib/l10n/app_en.arb#responseTruncatedForRepetition`.
  final String responseTruncatedForRepetition;

  /// Construct a strings bundle. All copy is required to keep this
  /// struct usable as a drop-in replacement when wiring localized
  /// strings from a widget.
  const StreamingStrings({
    required this.toolIterationLimitReached,
    required this.responseTruncatedForRepetition,
  });

  /// English fallback used when no widget has injected locale-aware
  /// copy. Mirrors the matching keys in `lib/l10n/app_en.arb`.
  static StreamingStrings get defaultStrings => StreamingStrings(
    toolIterationLimitReached: (cap) =>
        'Reached the tool-call iteration limit ($cap iterations). '
        'The task may need to be broken into smaller steps.',
    responseTruncatedForRepetition:
        'The response was stopped because the model got stuck repeating '
        'itself.',
  );
}

bool _isProviderTimeout(Object error) =>
    asyncFailureIsTimeout(error) ||
    (error is OpenRouterException && error.code == ApiErrorCode.timeout) ||
    (error is GeminiException && error.code == 'timeout') ||
    (error is SelfHostedException && error.code == 'timeout');

void _requireRetentionRecipient({
  required bool enabled,
  required UnifiedModel model,
  bool freeTier = false,
}) {
  if (enabled &&
      (model.provider != ApiProviderType.openRouter ||
          !model.supportsZdr ||
          freeTier)) {
    throw const AiTransferAdmissionException(
      AiTransferAdmissionFailure.retentionUnavailable,
    );
  }
}

/// Coordinates the agentic-tool-call loop for one streaming session.
///
/// The orchestrator owns three things that used to live as duplicated
/// blocks inside `ChatStreamingService`:
///
/// 1. **Chunk listener wiring** — [attachChunkListener] sets up the
///    `Timer.periodic` batch-flush, then `stream.listen(...)` with a
///    single chunk handler, error handler, and onDone delegation.
///    Replaces the three nearly-identical subscribe blocks (initial
///    listen, re-stream after tool, retry after empty).
///
/// 2. **Provider dispatch** — [createInitialStream] and [createReStream]
///    map an `ApiProviderType` to the right service call, returning a
///    `Stream<StreamingChunk>` plus, for the initial call, the
///    free-tier flag (used at end-of-stream to refresh the counter).
///
/// 3. **Agentic loop onDone** — [handleStreamDone] runs at the end of
///    every stream and decides: execute pending tool calls + re-stream,
///    auto-retry on empty response, or complete normally. Recursive on
///    the tool-call and retry branches.
///
/// See `docs/tool_execution.md` for the full agentic-tool-call contract.
class StreamingOrchestrator {
  final Ref _ref;
  final ChatHistoryAttachmentCache? _attachmentCache;
  final FutureOr<void> Function(StreamingSession session) _cleanupSession;
  final CostFetcher _fetchAndStoreCost;
  final CostSettlementLifetime _costLifetime;
  final AppLogger _logger = AppLogger.instance;

  /// Detects and locates model repetition-loop degeneration so a runaway
  /// response can be cut off mid-stream instead of persisting a wall of
  /// repeated tokens. Stateless/pure — safe to share across sessions.
  static const RepetitionGuard _repetitionGuard = RepetitionGuard();

  /// Only re-run the (bounded) repetition scan after content grows by this
  /// many characters, so the hot path stays cheap.
  static const int _repetitionScanStrideChars = 200;

  /// Localized strings emitted into assistant content (e.g. the synthetic
  /// iteration-limit-reached message). Defaults to the English copy in
  /// [StreamingStrings.defaultStrings]; widgets with a `BuildContext` may
  /// inject locale-aware copy by writing this field directly.
  StreamingStrings strings = StreamingStrings.defaultStrings;

  StreamingOrchestrator({
    required Ref ref,
    ChatHistoryAttachmentCache? attachmentCache,
    required FutureOr<void> Function(StreamingSession) cleanupSession,
    required CostFetcher fetchAndStoreCost,
    CostSettlementLifetime? costLifetime,
  }) : _ref = ref,
       _attachmentCache = attachmentCache,
       _cleanupSession = cleanupSession,
       _fetchAndStoreCost = fetchAndStoreCost,
       _costLifetime = costLifetime ?? CostSettlementLifetime() {
    _ref.onDispose(_costLifetime.dispose);
  }

  /// Retains received image output on every terminal path. A completed prefix
  /// is never re-added; Stop joins a completion write before saving its suffix.
  Future<bool> persistPartialImages(
    StreamingSession session,
    MessageRepository repo,
  ) async {
    final previous = session.pendingImagePersistence;
    if (previous != null) await previous;
    if (session.persistenceDropped) return false;
    if (session.persistedImageCount == session.imageUrls.length) return true;
    final pending = _persistPartialImages(session, repo);
    session.pendingImagePersistence = pending;
    try {
      return await pending;
    } finally {
      session.pendingImagePersistence = null;
    }
  }

  Future<bool> _persistPartialImages(
    StreamingSession session,
    MessageRepository repo,
  ) async {
    // Check the captured repository before touching files. A deleted response
    // must never be recreated by late provider output.
    final row = await repo.getMessage(session.assistantMessageId);
    if (row == null || row.isDeleted) {
      await _dropDeletedConversation(session);
      return false;
    }
    final end = session.imageUrls.length;
    final result = await session.generatedImageService!.saveGeneratedImages(
      messageId: session.assistantMessageId,
      imageUrls: session.imageUrls.sublist(session.persistedImageCount, end),
    );
    final fallbackMarkdown = result.failedUrls
        .map((url) => '![Generated Image]($url)')
        .join('\n');
    var content = session.content.trim().isNotEmpty
        ? session.content
        : result.savedCount > 0
        ? '[Image attached]'
        : session.content;
    if (fallbackMarkdown.isNotEmpty) {
      content = content.trim().isNotEmpty
          ? '$content\n\n$fallbackMarkdown'
          : fallbackMarkdown;
    }
    if (!await _persist(
      session,
      () => repo.updateContent(session.assistantMessageId, content),
    )) {
      return false;
    }
    session.updateContent(content);
    session.persistedImageCount = end;
    return true;
  }

  Future<bool> _persist(
    StreamingSession session,
    Future<bool> Function() write,
  ) async {
    if (session.persistenceDropped) return false;
    final persisted = await write();
    if (!persisted) await _dropDeletedConversation(session);
    return persisted;
  }

  Future<void> _dropDeletedConversation(StreamingSession session) async {
    if (session.persistenceDropped) return;
    session.persistenceDropped = true;
    _logger.event(
      LogEvents.chatMessagePersistenceBlocked,
      fields: {
        'phase': LogValue.token('orchestrator'),
        'conversationId': LogValue.ref(LogRef.rowId(session.conversationId)),
        'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
      },
    );
    session.dbBatchTimer?.cancel();
    session.dbBatchTimer = null;
    session.isCancelled = true;
    session.cancelProviderRequest();
    await session.cancelSubscription();
    await settleCapturedCosts(
      session: session,
      model: session.model,
      conversationId: session.conversationId,
    );
    session.isComplete = true;
    session.updateStatus(StreamingStatus.cancelled);
    await _cleanupSession(session);
  }

  /// Build a re-stream after tool execution or empty-response retry.
  /// Provider dispatch only — no ZDR / webSearch logging, no free-tier
  /// flag. Returns null when the provider's service is unavailable.
  Future<Stream<StreamingChunk>?> createReStream({
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required ModelSettings modelSettings,
    required List<Map<String, dynamic>>? tools,
    required bool webSearchEnabled,
    required bool zdrEnabled,
    CancelToken? cancelToken,
    Future<bool> Function()? beforeDispatch,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
  }) async {
    _requireRetentionRecipient(enabled: zdrEnabled, model: model);
    if (model.provider == ApiProviderType.openRouter) {
      final service = await _ref.read(asyncOpenRouterServiceProvider.future);
      if (service == null) return null;

      _requireRetentionRecipient(
        enabled: zdrEnabled,
        model: model,
        freeTier: service.isFreeTier,
      );

      final webSearchSettings = _ref.read(webSearchSettingsProvider);

      if (beforeDispatch != null && !await beforeDispatch()) return null;
      return service.streamMessage(
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: transferOperation,
        requestIsCurrent: requestIsCurrent,
        modelId: model.id,
        messages: messages,
        temperature: modelSettings.temperature,
        maxTokens: modelSettings.maxTokens,
        reasoningEffort: modelSettings.reasoningEffort,
        topP: modelSettings.topP,
        topK: modelSettings.topK,
        minP: modelSettings.minP,
        topA: modelSettings.topA,
        frequencyPenalty: modelSettings.frequencyPenalty,
        presencePenalty: modelSettings.presencePenalty,
        repetitionPenalty: modelSettings.repetitionPenalty,
        seed: modelSettings.seed,
        stopSequences: modelSettings.stopSequences,
        supportsImageGeneration: model.supportsImageGeneration,
        zdrEnabled: zdrEnabled,
        webSearchEnabled: webSearchEnabled,
        webSearchSettings: webSearchSettings,
        tools: tools,
        cancelToken: cancelToken,
      );
    } else if (model.provider == ApiProviderType.selfHosted) {
      final slashIndex = model.id.indexOf('/');
      if (slashIndex == -1) return null;
      final endpointId = model.id.substring(0, slashIndex);
      final actualModelId = model.id.substring(slashIndex + 1);

      final service = await _ref.read(
        selfHostedServiceProvider(endpointId).future,
      );
      if (service == null) return null;

      final selfHostedMessages = ProviderMessageConverter.toSelfHosted(
        messages,
      );

      if (beforeDispatch != null && !await beforeDispatch()) return null;
      return service.streamMessage(
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: transferOperation,
        requestIsCurrent: requestIsCurrent,
        modelId: actualModelId,
        messages: selfHostedMessages,
        sourceData: {for (final message in messages) ...message.sourceData},
        temperature: modelSettings.temperature,
        maxTokens: modelSettings.maxTokens,
        reasoningEffort: modelSettings.reasoningEffort,
        topP: modelSettings.topP,
        topK: modelSettings.topK,
        frequencyPenalty: modelSettings.frequencyPenalty,
        presencePenalty: modelSettings.presencePenalty,
        tools: tools,
        cancelToken: cancelToken,
      );
    } else if (model.provider == ApiProviderType.chatGpt) {
      final service = await _ref.read(asyncCodexServiceProvider.future);
      if (service == null) return null;
      if (beforeDispatch != null && !await beforeDispatch()) return null;
      return service.streamMessage(
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: transferOperation,
        requestIsCurrent: requestIsCurrent,
        modelId: model.id,
        messages: messages,
        tools: tools,
        webSearchEnabled: webSearchEnabled,
        reasoningEffort: modelSettings.reasoningEffort,
        cancelToken: cancelToken,
      );
    } else if (model.provider == ApiProviderType.openAi) {
      final service = await _ref.read(asyncOpenAIServiceProvider.future);
      if (service == null) return null;

      final openAIMessages = ProviderMessageConverter.toOpenAI(messages);

      if (beforeDispatch != null && !await beforeDispatch()) return null;
      return service.streamMessage(
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: transferOperation,
        requestIsCurrent: requestIsCurrent,
        modelId: model.id,
        messages: openAIMessages,
        temperature: modelSettings.temperature,
        maxTokens: modelSettings.maxTokens,
        reasoningEffort: modelSettings.reasoningEffort,
        cancelToken: cancelToken,
      );
    } else if (model.provider == ApiProviderType.google) {
      final service = await _ref.read(asyncGeminiServiceProvider.future);
      if (service == null) return null;

      String? systemPrompt;
      final chatMessages = <GeminiChatMessage>[];
      for (final m in messages) {
        if (m.role == 'system') {
          systemPrompt = m.content;
        } else {
          final geminiRole = m.role == 'assistant' ? 'model' : m.role;
          chatMessages.add(
            GeminiChatMessage(
              role: geminiRole,
              sourceData: m.sourceData,
              content: m.content,
              images: m.images
                  .map(
                    (img) => GeminiImageAttachment(
                      base64Data: img.base64Data,
                      mimeType: img.mimeType,
                    ),
                  )
                  .toList(),
              files: m.files
                  .map(
                    (f) => GeminiFileAttachment(
                      base64Data: f.base64Data,
                      mimeType: f.mimeType,
                      fileName: f.fileName,
                    ),
                  )
                  .toList(),
            ),
          );
        }
      }

      if (beforeDispatch != null && !await beforeDispatch()) return null;
      return service.streamMessage(
        transferPurpose: AiTransferPurpose.chat,
        transferOperation: transferOperation,
        requestIsCurrent: requestIsCurrent,
        modelId: model.id,
        messages: chatMessages,
        systemPrompt: systemPrompt,
        temperature: modelSettings.temperature,
        maxTokens: modelSettings.maxTokens,
        cancelToken: cancelToken,
      );
    }

    return null;
  }

  /// Wire `stream.listen(...)` to the session: install a periodic batch
  /// flush, the unified chunk handler, the error handler that marks the
  /// message failed, and an onDone that delegates to [handleStreamDone].
  ///
  /// Mutates `session.subscription` and `session.dbBatchTimer`. Replaces
  /// the three duplicate subscribe blocks in the pre-extraction code.
  void attachChunkListener({
    required Stream<StreamingChunk> stream,
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required ModelSettings modelSettings,
    required List<Map<String, dynamic>>? tools,
    required bool webSearchEnabled,
    required int conversationId,
  }) {
    _installBatchTimer(session, messageRepo);
    session.subscription = stream.listen(
      (chunk) {
        _handleChunk(chunk, session);
        // The repetition guard may have flagged a runaway mid-chunk. Consume
        // the one-shot signal here (synchronously, so queued chunks can't
        // schedule the teardown twice) and finish the stream early.
        if (session.repetitionCutoffRequested) {
          session.repetitionCutoffRequested = false;
          session.dispatchTerminalCallback(
            () => _finishAfterRepetitionCutoff(
              session: session,
              messageRepo: messageRepo,
              model: model,
              modelSettings: modelSettings,
              tools: tools,
              webSearchEnabled: webSearchEnabled,
              conversationId: conversationId,
            ),
          );
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          asyncFailureIsTimeout(error)
              ? LogEvents.chatStreamStatusTimedOut
              : LogEvents.chatStreamStatusFailed,
          fields: asyncFailureFields(
            error,
            source: 'streaming_orchestrator',
            operation: 'attach_chunk_listener',
            category: 'chat',
          ),
        );

        session.dispatchTerminalCallback(() async {
          if (session.isCancelled) return;
          // Stop can still settle this admission if message persistence fails.
          _rememberOpenRouterRefusal(
            session,
            session.failoverModel ?? model,
            error,
          );
          session.dbBatchTimer?.cancel();
          session.dbBatchTimer = null;

          final suppressionReason = CrashReportClassifier.suppressionReason(
            error,
            stackTrace,
          );
          // Provider messages can echo prompts. Keep their detail in the UI;
          // local and remote diagnostics use mapped codes and status only.
          if (error is OpenRouterException) {
            if (suppressionReason != null) {
              _logger.event(
                session.isCancelled
                    ? LogEvents.chatApiRequestCancelled
                    : error.code == ApiErrorCode.timeout
                    ? LogEvents.chatApiRequestTimedOut
                    : LogEvents.chatApiRequestFailed,
                fields: {
                  'reason': LogValue.token(suppressionReason),
                  'errorCode': LogValue.errorCode(error.errorCode),
                  'provider': LogValue.name(model.provider),
                },
                error: error,
              );
            } else {
              _logger.event(
                session.isCancelled
                    ? LogEvents.chatApiRequestCancelled
                    : error.code == ApiErrorCode.timeout
                    ? LogEvents.chatApiRequestTimedOut
                    : LogEvents.chatApiRequestFailed,
                fields: {
                  'errorCode': LogValue.errorCode(error.errorCode),
                  'provider': LogValue.name(model.provider),
                },
                error: error,
                stackTrace: stackTrace,
              );
            }
            session.error = error is OpenRouterHttpAccessDenied
                ? _ref.read(appLocalizationsProvider).runtimeFault403
                : error.userMessage;
          } else if (error is GeminiException) {
            if (suppressionReason != null) {
              _logger.event(
                session.isCancelled
                    ? LogEvents.chatApiRequestCancelled
                    : error.code == 'timeout'
                    ? LogEvents.chatApiRequestTimedOut
                    : LogEvents.chatApiRequestFailed,
                fields: {
                  'reason': LogValue.token(suppressionReason),
                  'errorCode': LogValue.errorCode(error.errorCode),
                  'provider': LogValue.name(model.provider),
                },
                error: error,
              );
            } else {
              _logger.event(
                session.isCancelled
                    ? LogEvents.chatApiRequestCancelled
                    : error.code == 'timeout'
                    ? LogEvents.chatApiRequestTimedOut
                    : LogEvents.chatApiRequestFailed,
                fields: {
                  'errorCode': LogValue.errorCode(error.errorCode),
                  'provider': LogValue.name(model.provider),
                },
                error: error,
                stackTrace: stackTrace,
              );
            }
            session.error = _geminiErrorMessage(error);
          } else if (error is SelfHostedException) {
            if (suppressionReason != null) {
              _logger.event(
                session.isCancelled
                    ? LogEvents.chatApiRequestCancelled
                    : error.code == 'timeout'
                    ? LogEvents.chatApiRequestTimedOut
                    : LogEvents.chatApiRequestFailed,
                fields: {
                  'reason': LogValue.token(suppressionReason),
                  'errorCode': LogValue.errorCode(error.errorCode),
                  'provider': LogValue.name(model.provider),
                },
                error: error,
              );
            } else {
              _logger.event(
                session.isCancelled
                    ? LogEvents.chatApiRequestCancelled
                    : error.code == 'timeout'
                    ? LogEvents.chatApiRequestTimedOut
                    : LogEvents.chatApiRequestFailed,
                fields: {
                  'errorCode': LogValue.errorCode(error.errorCode),
                  'provider': LogValue.name(model.provider),
                },
                error: error,
                stackTrace: stackTrace,
              );
            }
            session.error = error.userMessage;
          } else if (suppressionReason != null) {
            _logger.event(
              session.isCancelled
                  ? LogEvents.chatApiRequestCancelled
                  : asyncFailureIsTimeout(error)
                  ? LogEvents.chatApiRequestTimedOut
                  : LogEvents.chatApiRequestFailed,
              fields: {
                'reason': LogValue.token(suppressionReason),
                'provider': LogValue.name(model.provider),
              },
              error: error,
            );
            session.error = 'Streaming failed';
          } else {
            _logger.event(
              session.isCancelled
                  ? LogEvents.chatApiRequestCancelled
                  : asyncFailureIsTimeout(error)
                  ? LogEvents.chatApiRequestTimedOut
                  : LogEvents.chatApiRequestFailed,
              fields: {
                'provider': LogValue.name(model.provider),
                'errorRuntimeType': LogValue.errorType(error),
              },
              error: error,
              stackTrace: stackTrace,
            );
            session.error = 'Streaming failed';
          }
          _logger.event(
            session.isCancelled
                ? LogEvents.chatStreamStatusCancelled
                : _isProviderTimeout(error)
                ? LogEvents.chatStreamStatusTimedOut
                : LogEvents.chatStreamStatusFailed,
            fields: {
              'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
            },
          );
          session.streamDuration.stop();
          _logger.event(
            session.isCancelled
                ? LogEvents.chatStreamDurationCancelled
                : _isProviderTimeout(error)
                ? LogEvents.chatStreamDurationTimedOut
                : LogEvents.chatStreamDurationFailed,
            fields: {
              'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
              'elapsedMs': LogValue.elapsed(session.streamDuration.elapsed),
            },
          );

          session.dbBatchTimer?.cancel();
          session.dbBatchTimer = null;
          await session.pendingContentFlush;
          await session.pendingReasoningFlush;

          // Stop owns the final save once cancellation has started.
          if (!session.isCancelled &&
              session.contentDirty &&
              !await _flushContent(session, messageRepo) &&
              session.persistenceDropped) {
            return;
          }
          if (!session.isCancelled) {
            if (!await persistPartialImages(session, messageRepo)) return;
            if (!await _persist(
              session,
              () => session.reasoning.flush(
                messageRepo,
                session.assistantMessageId,
              ),
            )) {
              return;
            }
          }
          // A logged content-write failure is still a failed stream. Mark its
          // surviving row failed and release the session instead of leaving it
          // running without a timer. Deletion already performed its own cleanup.
          if (!await _persist(
            session,
            () => messageRepo.updateStatus(
              session.assistantMessageId,
              tables.MessageStatus.failed,
            ),
          )) {
            return;
          }
          await settleCapturedCosts(
            session: session,
            model: model,
            conversationId: conversationId,
            terminalError: error,
          );
          if (session.isCancelled) return;
          session.isComplete = true;
          session.updateStatus(StreamingStatus.failed);
          await _cleanupSession(session);
        });
      },
      onDone: () => session.dispatchTerminalCallback(
        () => handleStreamDone(
          session: session,
          messageRepo: messageRepo,
          model: model,
          modelSettings: modelSettings,
          tools: tools,
          webSearchEnabled: webSearchEnabled,
          conversationId: conversationId,
        ),
      ),
      cancelOnError: true,
    );
  }

  /// Unified chunk handler. Used for the initial listen and every
  /// re-stream / retry listen. Builds on the most-complete of the three
  /// pre-extraction versions (initial listener) — re-streams and
  /// retries previously omitted searchImages dedup and/or the
  /// `toolCallsFinishLogged` gate, which is fine: the existing tests
  /// pin behavior at the agentic-loop level and these were inconsistencies
  /// rather than intentional differences.
  void _handleChunk(StreamingChunk chunk, StreamingSession session) {
    if (session.isCancelled) return;
    // Once the repetition guard has trimmed a runaway, ignore any further
    // chunks that arrive before the subscription cancel takes effect — they
    // are more of the same loop and would append after the truncation notice.
    if (session.repetitionTruncated) return;
    session.chunkCount++;

    if (chunk.content != null && chunk.content!.isNotEmpty) {
      // Local TTFM metric: first visible content ever streamed (one-shot,
      // in-memory latch — no per-chunk prefs cost).
      unawaited(
        TtfmMetric.markFirstToken().catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          _logger.event(
            LogEvents.performanceTtfmMarkTrace,
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
      session.appendContent(chunk.content!);
      session.contentDirty = true;
      _maybeGuardRepetition(session);
    }

    if (chunk.imageUrls != null && chunk.imageUrls!.isNotEmpty) {
      session.imageUrls.addAll(chunk.imageUrls!);
    }

    if (chunk.usage != null) {
      session.tokenUsage = chunk.usage;
    }

    if (chunk.generationId != null && session.generationId == null) {
      session.generationId = chunk.generationId;
      runDetachedAction(
        event: LogEvents.analyticsCostSettlementDegraded,
        action: () async {
          await _costLifetime.wait(
            _reserveCapturedCosts(session: session, model: session.model),
          );
        },
      );
      _logger.event(
        LogEvents.chatGenerationCaptureObserved,
        fields: {
          'generationId': LogValue.ref(LogRef.opaque(chunk.generationId)),
        },
      );
    }

    if (chunk.reasoning != null && chunk.reasoning!.isNotEmpty) {
      session.reasoning.append(chunk.reasoning!);
    }

    if (chunk.citations != null && chunk.citations!.isNotEmpty) {
      for (final citation in chunk.citations!) {
        if (!session.citations.any((c) => c.url == citation.url)) {
          session.citations.add(citation);
        }
      }
      session.webSearchUsed = true;
      session.currentGenerationWebSearchUsed = true;
    }

    if (chunk.searchImages != null && chunk.searchImages!.isNotEmpty) {
      for (final image in chunk.searchImages!) {
        if (!session.searchImages.any((i) => i.url == image.url)) {
          session.searchImages.add(image);
        }
      }
      session.webSearchUsed = true;
      session.currentGenerationWebSearchUsed = true;
    }

    if (chunk.hasToolCalls) {
      session.pendingToolCalls = chunk.toolCalls;
      _logger.event(
        LogEvents.chatToolLoopObserved,
        fields: {
          'phase': LogValue.token('calls_captured'),
          'toolCallCount': LogValue.count(chunk.toolCalls!.length),
        },
      );
    }

    if (chunk.finishReason != null) {
      session.finishReason = chunk.finishReason;
      if (chunk.finishReason == 'tool_calls' &&
          !session.toolCallsFinishLogged) {
        session.toolCallsFinishLogged = true;
        _logger.event(
          LogEvents.chatToolLoopObserved,
          fields: {'phase': LogValue.token('finish_reason_tool_calls')},
        );
      }
    }

    if (chunk.webSearchUsed) {
      session.webSearchUsed = true;
      session.currentGenerationWebSearchUsed = true;
    }
  }

  /// Scan the accumulated content for a model repetition-loop runaway and, if
  /// found, trim the degenerate tail, append a truncation notice, and flag the
  /// session so the chunk listener tears the stream down. Throttled to run
  /// only as content grows, and latched so it fires at most once per session.
  ///
  /// Logs counts only — never content — per the logging policy.
  void _maybeGuardRepetition(StreamingSession session) {
    if (session.repetitionTruncated) return;
    if (session.contentLength <
        session.repetitionScanAnchor + _repetitionScanStrideChars) {
      return;
    }
    session.repetitionScanAnchor = session.contentLength;

    final cutoff = _repetitionGuard.analyze(session.content);
    if (cutoff == null) return;

    final kept = session.content.substring(0, cutoff.cutIndex).trimRight();
    final notice = strings.responseTruncatedForRepetition;
    session.updateContent(kept.isEmpty ? notice : '$kept\n\n$notice');
    session.contentDirty = true;
    // Route end-of-stream to normal completion (not the tool-call re-stream)
    // and surface the reason in the completion log.
    session.finishReason = 'repetition';
    session.pendingToolCalls = null;
    session.repetitionTruncated = true;
    session.repetitionCutoffRequested = true;

    _logger.event(
      LogEvents.chatRepetitionGuardDegraded,
      fields: {
        'trimmedCharacters': LogValue.count(cutoff.trimmedChars),
        'keptCharacters': LogValue.count(kept.length),
        'modelId': LogValue.token(session.model.id),
        'chunkCount': LogValue.count(session.chunkCount),
        'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
        'conversationId': LogValue.ref(LogRef.rowId(session.conversationId)),
      },
    );
  }

  /// Abort a runaway stream after the repetition guard trips: cancel the
  /// provider subscription (so no more chunks and no `onDone` fire), then run
  /// the normal end-of-stream path so the already-trimmed content is persisted
  /// and cost is still fetched. Idempotent against late chunks via [isComplete].
  Future<void> _finishAfterRepetitionCutoff({
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required ModelSettings modelSettings,
    required List<Map<String, dynamic>>? tools,
    required bool webSearchEnabled,
    required int conversationId,
  }) async {
    if (session.isComplete || session.isCancelled) return;
    await session.cancelSubscription();
    await handleStreamDone(
      session: session,
      messageRepo: messageRepo,
      model: model,
      modelSettings: modelSettings,
      tools: tools,
      webSearchEnabled: webSearchEnabled,
      conversationId: conversationId,
    );
  }

  /// Unified end-of-stream handler. Routes to one of three branches:
  /// tool-call loop, empty-response retry, or normal completion.
  ///
  /// Each re-stream branch creates a new assistant message, rebuilds
  /// the message history, resets session state, then calls back into
  /// [attachChunkListener] so the next iteration funnels through here
  /// again. The normal-completion branch persists final state and
  /// invokes [_cleanupSession] + [_fetchAndStoreCost].
  Future<void> handleStreamDone({
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required ModelSettings modelSettings,
    required List<Map<String, dynamic>>? tools,
    required bool webSearchEnabled,
    required int conversationId,
  }) async {
    if (session.isCancelled) return;

    // Stop new batches and drain the old snapshot before final persistence.
    session.dbBatchTimer?.cancel();
    session.dbBatchTimer = null;
    await session.pendingContentFlush;
    await session.pendingReasoningFlush;
    if (session.isCancelled) return;

    if (session.contentDirty) {
      if (!await _persist(
        session,
        () => messageRepo.updateContent(
          session.assistantMessageId,
          session.content,
        ),
      )) {
        return;
      }
    }
    if (!await _persist(
      session,
      () => session.reasoning.flush(messageRepo, session.assistantMessageId),
    )) {
      return;
    }

    if (session.isCancelled) return;

    // Stop may have settled this iteration while the final writes awaited.
    // Share its latch so normal completion cannot count the usage again.
    session.usageTracker.settleTerminalUsage(
      usage: session.tokenUsage,
      generationId: session.generationId,
      model: session.failoverModel ?? model,
    );

    // === EMPTY RESPONSE RETRY ===
    // Some models (e.g. Gemini) emit control tokens like <ctrl46>
    // instead of proper tool calls. These get stripped at the SSE
    // level, leaving an empty response. Auto-retry once.
    if (tools != null &&
        session.content.trim().isEmpty &&
        session.imageUrls.isEmpty &&
        session.toolIterations < session.maxToolIterations) {
      if (await _finishIfNextPaidTurnBlocked(
        session: session,
        messageRepo: messageRepo,
        model: model,
        conversationId: conversationId,
      )) {
        return;
      }
      session.toolIterations++;
      _logger.event(
        LogEvents.chatToolLoopDegraded,
        fields: {
          'phase': LogValue.token('empty_response_retry'),
          'iteration': LogValue.count(session.toolIterations),
        },
      );

      // Mark the empty message as sent (it's a valid but empty
      // response from the model, not a failure).
      if (!await _persist(
        session,
        () => messageRepo.updateStatus(
          session.assistantMessageId,
          tables.MessageStatus.sent,
        ),
      )) {
        return;
      }

      await _startNextIteration(
        session: session,
        messageRepo: messageRepo,
        model: model,
        modelSettings: modelSettings,
        tools: tools,
        webSearchEnabled: webSearchEnabled,
        conversationId: conversationId,
        // Skip the empty message we just marked sent so it doesn't
        // appear in the rebuilt context.
        skipEmptyAssistant: true,
        logLabel: 'empty-response retry',
      );
      return;
    }

    // === NORMAL COMPLETION (no tool calls, or iteration cap hit) ===
    // When the cap is hit and the model still wants tools, emit a
    // synthetic message so the user understands why the assistant
    // stopped instead of seeing an empty bubble.
    if (session.finishReason == 'tool_calls' &&
        session.pendingToolCalls != null &&
        session.pendingToolCalls!.isNotEmpty &&
        session.toolIterations >= session.maxToolIterations) {
      final msg = strings.toolIterationLimitReached(session.maxToolIterations);
      session.updateContent(msg);
      if (!await _persist(
        session,
        () => messageRepo.updateContent(session.assistantMessageId, msg),
      )) {
        return;
      }
      _logger.event(
        LogEvents.chatToolLoopDegraded,
        fields: {
          'phase': LogValue.token('iteration_limit'),
          'maxIterations': LogValue.count(session.maxToolIterations),
        },
      );
    }

    await _finishStream(
      session: session,
      messageRepo: messageRepo,
      model: model,
      conversationId: conversationId,
    );
  }

  /// Normal-completion branch: log, persist, fetch costs, cleanup.
  Future<void> _finishStream({
    required StreamingSession session,
    required MessageRepository messageRepo,
    required UnifiedModel model,
    required int conversationId,
  }) async {
    // Reconfirm the backing row before any final attachments, citations, or
    // usage metadata are persisted. The last batch flush may have completed
    // just before the conversation was deleted.
    if (!await _persist(
      session,
      () => messageRepo.updateContent(
        session.assistantMessageId,
        session.content,
      ),
    )) {
      return;
    }

    _logger.event(
      LogEvents.chatApiStreamOk,
      fields: {
        'modelId': LogValue.token(session.model.id),
        if (session.tokenUsage?.totalTokens case final totalTokens?)
          'tokenCount': LogValue.count(totalTokens),
        'hasImages': LogValue.flag(session.imageUrls.isNotEmpty),
        'chunkCount': LogValue.count(session.chunkCount),
        'contentLength': LogValue.count(session.content.length),
        if (session.finishReason case final finishReason?)
          'finishReason': LogValue.token(finishReason),
        'hasGenerationId': LogValue.flag(
          session.usageTracker.hasGenerationIds || session.generationId != null,
        ),
        'hasTokenUsage': LogValue.flag(session.tokenUsage != null),
      },
    );

    if (session.content.isEmpty &&
        session.imageUrls.isEmpty &&
        session.finishReason != 'error') {
      _logger.event(
        LogEvents.chatEmptyResponseDegraded,
        fields: {
          'modelId': LogValue.token(session.model.id),
          'chunkCount': LogValue.count(session.chunkCount),
          if (session.finishReason case final finishReason?)
            'finishReason': LogValue.token(finishReason),
          'hasGenerationId': LogValue.flag(
            session.usageTracker.hasGenerationIds ||
                session.generationId != null,
          ),
          'hasTokenUsage': LogValue.flag(session.tokenUsage != null),
          'toolIterations': LogValue.count(session.toolIterations),
          'webSearchUsed': LogValue.flag(session.webSearchUsed),
          'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        },
      );
    }

    _logger.event(
      LogEvents.chatStreamStatusOk,
      fields: {'conversationId': LogValue.ref(LogRef.rowId(conversationId))},
    );
    session.streamDuration.stop();
    _logger.event(
      LogEvents.chatStreamDurationOk,
      fields: {
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'elapsedMs': LogValue.elapsed(session.streamDuration.elapsed),
      },
    );

    // Refresh free tier counter after a free tier message.
    if (session.isFreeTier) {
      _ref.read(freeTierStatusRefreshProvider)();
    }

    // Log web search response info.
    if (session.webSearchUsed) {
      _logger.event(
        LogEvents.chatWebSearchResponseObserved,
        fields: {
          'characterCount': LogValue.count(session.content.length),
          'citationCount': LogValue.count(session.citations.length),
        },
      );
    }

    // Empty + citations fallback (complex multimodal w/ search).
    if (session.content.isEmpty && session.citations.isNotEmpty) {
      _logger.event(
        LogEvents.chatWebSearchResponseDegraded,
        fields: {
          'phase': LogValue.token('empty_with_citations'),
          'citationCount': LogValue.count(session.citations.length),
        },
      );
      const fallbackMessage =
          'I found some search results but was unable to generate a '
          'response. This can happen with complex requests combining '
          'voice, images, and web search. Please try again or simplify '
          'your request.';
      session.updateContent(fallbackMessage);
      if (!await _persist(
        session,
        () => messageRepo.updateContent(
          session.assistantMessageId,
          fallbackMessage,
        ),
      )) {
        return;
      }
    }

    if (!await persistPartialImages(session, messageRepo)) return;

    // Store accumulated tool calls on the final visible message.
    if (session.toolCalls.isNotEmpty) {
      _logger.event(
        LogEvents.chatToolPersistenceStarted,
        fields: {
          'toolCallCount': LogValue.count(session.toolCalls.count),
          'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
          'iteration': LogValue.count(session.toolIterations),
        },
      );
      await session.toolCalls.persistAccumulated(
        repo: messageRepo,
        messageId: session.assistantMessageId,
      );
    }

    // Save web search data.
    if (session.webSearchUsed) {
      _logger.event(
        LogEvents.chatWebSearchPersistenceStarted,
        fields: {
          'citationCount': LogValue.count(session.citations.length),
          'imageCount': LogValue.count(session.searchImages.length),
          'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
        },
      );

      await messageRepo.updateWebSearchInfo(
        session.assistantMessageId,
        webSearchUsed: true,
        // Will be updated when we fetch generation info.
        searchCost: null,
      );

      for (int i = 0; i < session.citations.length; i++) {
        final citation = session.citations[i];
        await messageRepo.addCitation(
          messageId: session.assistantMessageId,
          url: citation.url,
          title: citation.title,
          snippet: citation.snippet,
          startIndex: citation.startIndex,
          endIndex: citation.endIndex,
          citationIndex: i + 1,
        );
      }

      for (final image in session.searchImages) {
        await messageRepo.addSearchImage(
          messageId: session.assistantMessageId,
          url: image.url,
          thumbnailUrl: image.thumbnailUrl,
          title: image.title,
          sourceUrl: image.sourceUrl,
          sourceName: image.sourceName,
          width: image.width,
          height: image.height,
        );
      }

      _logger.event(
        LogEvents.chatWebSearchPersistenceOk,
        fields: {
          'citationCount': LogValue.count(session.citations.length),
          'imageCount': LogValue.count(session.searchImages.length),
        },
      );
    }

    // Use aggregated token usage across all tool iterations.
    final finalPromptTokens = session.usageTracker.totalPromptTokens;
    final finalCompletionTokens = session.usageTracker.totalCompletionTokens;
    if (finalPromptTokens > 0 || finalCompletionTokens > 0) {
      await messageRepo.updateTokenUsage(
        session.assistantMessageId,
        promptTokens: finalPromptTokens,
        completionTokens: finalCompletionTokens,
      );
      await messageRepo.updateTokenCount(
        session.assistantMessageId,
        finalPromptTokens + finalCompletionTokens,
      );
    } else {
      // Fallback: estimate tokens from text content only, not image URLs.
      final textOnlyContent = session.content.replaceAll(
        RegExp(r'!\[.*?\]\(data:image/[^\)]+\)'),
        '[image]',
      );
      final estimatedTokens = (textOnlyContent.length / 4).ceil();
      await messageRepo.updateTokenCount(
        session.assistantMessageId,
        estimatedTokens,
      );
    }

    // Persist the visible final message before notifying the UI that the
    // in-memory streaming bubble can be cleared.
    if (!await _persist(
      session,
      () => messageRepo.completeStreamingMessage(
        session.assistantMessageId,
        session.content,
      ),
    )) {
      return;
    }

    if (session.isCancelled) return;

    session.usageTracker.captureGenerationUsage(
      session.generationId,
      session.tokenUsage,
    );
    // Persist the recovery key before paid-provider polling is detached. Use
    // the first captured generation, matching the established contract that a
    // multi-generation message keeps its first id (for a single detached paid
    // turn, first == last, so reconciliation is unaffected). All generations
    // are still tracked for settlement via the pending-cost metadata.
    final recoveryGenerationId = session.usageTracker.generationIds.firstOrNull;
    if (recoveryGenerationId != null) {
      await messageRepo.updateGenerationId(
        session.assistantMessageId,
        recoveryGenerationId,
      );
    }

    final settlement = settleCapturedCosts(
      session: session,
      model: model,
      conversationId: conversationId,
    );
    if (session.isFreeTier) {
      // The proxy already supplied authoritative usage.cost, so no provider
      // poll is needed and the local ledger can be committed before cleanup.
      await settlement;
    } else {
      // Partition guards revalidate after paid polling await boundaries.
      runDetachedAction(
        event: LogEvents.chatCostSettlementDegraded,
        within: InteractionBudgets.longOperation,
        action: () async {
          await _costLifetime.wait(settlement);
        },
      );
    }
    if (session.isCancelled) return;
    session.isComplete = true;
    session.updateStatus(StreamingStatus.completed);
    await _cleanupSession(session);
  }
}
