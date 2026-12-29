// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart' show CancelToken;
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/database.dart' show Message;
import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart' as tables;
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/utils/log_ref.dart';
import '../../features/chat/data/repositories/attachment_repository.dart';
import '../../features/chat/domain/repositories/conversation_repository.dart';
import '../../features/chat/domain/repositories/message_repository.dart';
import '../../features/chat/presentation/providers/chat_providers.dart';
import '../../features/models/data/providers/model_settings_provider.dart';
import '../../features/settings/data/providers/budget_provider.dart';
import '../../features/settings/data/providers/budget_warning_localizer.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../../features/models/domain/model_settings.dart';
import '../../features/settings/data/repositories/system_prompt_repository.dart';
import '../../shared/providers/app_localizations_provider.dart';
import '../api/openrouter_service.dart';
import '../api/openrouter/model_retry_scope.dart';
import '../api/streaming_chunk.dart';
import '../analytics/crash_report_classifier.dart';
import '../background/background_streaming_service.dart';
import '../cost/cost_reservation_ledger.dart';
import '../cost/generation_cost_lookup.dart';
import '../free_tier/free_tier_providers.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart' show sqliteResultCode;
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../privacy/privacy_settings_provider.dart';
import '../privacy/ai_transfer_client_admission.dart';
import '../subscription/subscription_providers.dart';
import '../privacy/ai_transfer_consent_provider.dart';
import 'chat_context_budget.dart';
import 'generated_image_attachment_service.dart';
import 'chat_message_history_builder.dart';
import 'chat_history_attachment_cache.dart';
import '../../features/chat/data/providers/chat_service_providers.dart'
    show chatHistoryAttachmentCacheProvider;
import '../../core/utils/hash_utils.dart';
import '../../features/settings/data/repositories/cost_event_repository.dart';
import '../storage/secure_storage_provider.dart';
import '../storage/secure_storage_service.dart' show ApiProvider;
import 'streaming/reasoning_aggregator.dart';
import 'streaming/streaming_orchestrator.dart';
import 'streaming/tool_call_aggregator.dart';
import 'streaming/usage_tracker.dart';
import 'title_generation_service.dart';

part 'chat_streaming_session.dart';
part 'chat_streaming_service_cost.dart';
part 'chat_streaming_failure.dart';
part 'chat_streaming_service_retry.dart';
part 'chat_streaming_service_admission.dart';
part 'chat_streaming_service_title_helpers.dart';
part 'chat_streaming_startup_owner.dart';

enum StreamingStatus { streaming, completed, failed, cancelled }

/// Service that manages chat streaming independently of UI lifecycle.
///
/// Owns the session registry and the public-facing API surface; defers
/// the agentic-tool-call loop (chunk listener, onDone branches, provider
/// dispatch) to [StreamingOrchestrator]. The orchestrator calls back
/// into this service for two side effects вЂ” [_cleanupSession] and
/// [_fetchAndStoreCost] вЂ” via callbacks installed at construction.
///
/// See `docs/tool_execution.md` for the broader streaming flow.
class ChatStreamingService {
  final Ref _ref;
  final ChatHistoryAttachmentCache? _attachmentCache;
  final Map<int, StreamingSession> _activeSessions = {};
  final Map<int, _ChatStreamingStartupOwner> _starting = {};
  final Map<int, _ChatStreamingStartupOwner> _titles = {};
  final Map<int, Future<void>> _cancellationFutures = {};
  final _retryableCloseErrors = Expando<bool>();
  final Set<int> _titleGenerationTriggered = {};
  final _logger = AppLogger.instance;
  late final StreamingOrchestrator _orchestrator;
  final Future<void> Function(Duration)? _costPollDelay;
  final _costLifetime = CostSettlementLifetime();
  int _partitionEpoch = 0;
  bool _disposed = false;

  ChatStreamingService(
    this._ref, {
    Future<void> Function(Duration)? costPollDelay,
    ChatHistoryAttachmentCache? attachmentCache,
  }) : _attachmentCache = attachmentCache,
       _costPollDelay = costPollDelay {
    _ref.listen<LocalDataIdentity>(localDataIdentityProvider, (_, _) {
      _partitionEpoch++;
    });
    _ref.listen<LocalDataPartitionAccess>(localDataPartitionAccessProvider, (
      _,
      _,
    ) {
      _partitionEpoch++;
    });
    _orchestrator = StreamingOrchestrator(
      ref: _ref,
      attachmentCache: _attachmentCache,
      cleanupSession: _cleanupSession,
      fetchAndStoreCost: _fetchAndStoreCost,
      costLifetime: _costLifetime,
    );
  }

  /// Inject locale-aware copy for messages the orchestrator emits into
  /// assistant content (the tool-iteration-limit and repetition-truncation
  /// notices). Called from the UI layer, which has an `AppLocalizations`.
  /// Mirrors `BackgroundStreamingService.setLocalizedStrings`.
  void setLocalizedStrings(StreamingStrings strings) {
    _orchestrator.strings = strings;
  }

  /// Check if a conversation has an active streaming session
  bool hasActiveSession(int conversationId) {
    if (_starting[conversationId]?.isCurrent == true) return true;
    final session = _activeSessions[conversationId];
    return session != null && !session.isComplete && !session.isCancelled;
  }

  /// Get the active session for a conversation (if any)
  StreamingSession? getSession(int conversationId) {
    return _activeSessions[conversationId];
  }

  /// Start a new streaming session.
  ///
  /// Admission or persistence refusal returns null. Provider refusal returns a
  /// terminal session carrying [StreamingSession.startFailure]; cancellation
  /// during initialization returns the cancelled session.
  Future<StreamingSession?> startStreaming({
    required int conversationId,
    required int? assistantMessageId,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required String userMessage,
    LocalDataIdentity? capturedIdentity,
    AiTransferConsentOperation? transferOperation,
    ModelSettings? settings,
    bool webSearchEnabled = false,
    List<Map<String, dynamic>>? tools,
    int maxToolIterations = 5,
    GenerationAdmissionReservation? admissionReservation,
    Future<Message?> Function()? createAssistantMessage,
    Future<void> Function()? onStreamStarted,
  }) async {
    final LocalDataIdentity identity =
        capturedIdentity ?? _ref.read(localDataIdentityProvider);
    _requireCurrentIdentity(identity, admissionReservation);
    final barrier = _ref.read(localDataWorkAdmissionBarrierProvider);
    final registration = barrier.acquire(identity);
    final previous = _starting[conversationId];
    final epoch = _partitionEpoch;
    late final _ChatStreamingStartupOwner owner;
    try {
      owner = _ChatStreamingStartupOwner(
        identity: identity,
        barrier: barrier,
        generation: barrier.captureGeneration(identity),
        current: () =>
            _ref.mounted &&
            !_disposed &&
            _partitionEpoch == epoch &&
            _ref.read(localDataIdentityProvider) == identity,
      );
      owner.reservation = admissionReservation;
      _starting[conversationId] = owner;
      owner.removeCloseHook = barrier.addCloseHook(
        () => _cancelOwnedStartup(conversationId, owner),
        canRetry: (error) =>
            sqliteResultCode(error) != null &&
            _retryableCloseErrors[error] == true,
      );
      previous?.cancel();
    } finally {
      registration.release();
    }
    try {
      // Previous writes/effects must really finish; this is not a readonly race.
      await previous?.completed;
      owner.requireCurrent();
      return await _startStreamingOwned(
        owner: owner,
        conversationId: conversationId,
        assistantMessageId: assistantMessageId,
        model: model,
        messages: messages,
        userMessage: userMessage,
        capturedIdentity: identity,
        transferOperation: transferOperation,
        settings: settings,
        webSearchEnabled: webSearchEnabled,
        tools: tools,
        maxToolIterations: maxToolIterations,
        admissionReservation: admissionReservation,
        createAssistantMessage: createAssistantMessage,
        onStreamStarted: onStreamStarted,
      );
    } finally {
      if (identical(_starting[conversationId], owner)) {
        _starting.remove(conversationId);
      }
      if (owner.session == null) {
        owner.reservation?.release();
        owner.removeCloseHook?.call();
      }
      owner.finish();
    }
  }

  Future<StreamingSession?> _startStreamingOwned({
    required _ChatStreamingStartupOwner owner,
    required int conversationId,
    required int? assistantMessageId,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required String userMessage,
    required LocalDataIdentity capturedIdentity,
    AiTransferConsentOperation? transferOperation,
    ModelSettings? settings,
    bool webSearchEnabled = false,
    List<Map<String, dynamic>>? tools,
    int maxToolIterations = 5,
    GenerationAdmissionReservation? admissionReservation,
    Future<Message?> Function()? createAssistantMessage,
    Future<void> Function()? onStreamStarted,
  }) async {
    final contextOutcome = applyChatContextTokenBudget(
      messages,
      budgetTokens: chatContextTokenBudget(model),
      model: model,
      tools:
          model.provider == ApiProviderType.openRouter ||
              model.provider == ApiProviderType.chatGpt ||
              model.provider == ApiProviderType.selfHosted
          ? tools
          : null,
    );
    if (!contextOutcome.fits) {
      throw ChatHistoryAttachmentException(
        ChatHistoryAttachmentFailure.contextTooLarge,
        [
          for (final message in contextOutcome.messages)
            for (final file in message.files) file.fileName,
        ],
      );
    }
    messages = contextOutcome.messages;
    final LocalDataIdentity originIdentity = capturedIdentity;
    transferOperation ??= _ref
        .read(aiTransferConsentServiceProvider)
        ?.beginOperation(expectedIdentity: originIdentity);
    final policy = await owner.readOnly(
      () => waitForPrivacyPolicy(
        settings: _ref.read(privacySettingsProvider.notifier),
        readProDecision: () => _ref.read(entitlementAccessProvider).pro,
        ownerIsCurrent: () => owner.isCurrent,
      ),
    );
    policy.requireRecipient(
      zeroRetentionQualified:
          model.provider == ApiProviderType.openRouter && model.supportsZdr,
    );
    final admitted = await _admitActiveLocalConversation(
      conversationId: conversationId,
      identity: originIdentity,
      reservation: admissionReservation,
    );
    if (!admitted) return null;
    owner.requireCurrent();

    final budget = admissionReservation == null
        ? _ref.read(budgetProvider.notifier)
        : null;
    final reservation =
        admissionReservation ??
        await budget!.reserveGenerationAdmission(
          identity: originIdentity,
          provider: model.provider,
          modelId: model.id,
        );
    if (reservation == null) {
      throw BudgetExceededException(
        localizeBudgetWarning(
          budget!.getBudgetWarning(),
          _ref.read(appLocalizationsProvider),
        ),
      );
    }
    owner.reservation = reservation;
    owner.requireCurrent();
    _requireCurrentIdentity(originIdentity, reservation);

    // Cancel any existing session for this conversation
    try {
      await _cancelActiveSession(conversationId);
    } catch (e) {
      reservation.release();
      rethrow;
    }
    _requireCurrentIdentity(originIdentity, reservation);
    owner.requireCurrent();

    // Compute API key hash for cost tracking (before session creation)
    String apiKeyHash = 'unknown';
    try {
      final storage = _ref.read(secureStorageProvider);
      final apiKey = await owner.readOnly(
        () => storage.getApiKey(ApiProvider.openRouter),
      );
      if (apiKey != null && apiKey.isNotEmpty) {
        apiKeyHash = hashApiKey(apiKey);
      } else {
        final isFreeTier = await owner.readOnly(
          () => _ref.read(isFreeTierModeProvider.future),
        );
        apiKeyHash = isFreeTier ? 'free_tier' : 'unknown';
      }
    } catch (e) {
      _logger.event(
        LogEvents.chatApiKeyHashDegraded,
        fields: {'errorRuntimeType': LogValue.errorType(e)},
        error: e,
      );
    }
    _requireCurrentIdentity(originIdentity, reservation);
    owner.requireCurrent();

    policy.requireCurrent();
    late final LocalDataWorkAdmissionLease admission;
    try {
      admission = _ref
          .read(localDataWorkAdmissionBarrierProvider)
          .acquire(originIdentity);
    } catch (e) {
      reservation.release();
      rethrow;
    }
    late final StreamingSession session;
    Future<BackgroundStreamingLease?>? backgroundLease;
    try {
      final stillActive = await _isActiveLocalConversation(conversationId);
      _requireCurrentIdentity(originIdentity, reservation);
      owner.requireCurrent();
      if (!stillActive) {
        reservation.release();
        return null;
      }
      var resolvedAssistantMessageId = assistantMessageId;
      final createMessage = createAssistantMessage;
      if (createMessage != null) {
        final created = await createMessage();
        if (created == null) {
          reservation.release();
          return null;
        }
        resolvedAssistantMessageId = created.id;
      }
      if (resolvedAssistantMessageId == null) {
        throw ArgumentError.notNull('assistantMessageId');
      }
      session = StreamingSession(
        conversationId: conversationId,
        assistantMessageId: resolvedAssistantMessageId,
        model: model,
        localDataIdentity: originIdentity,
        transferOperation: transferOperation,
        webSearchEnabled: webSearchEnabled,
        zdrEnabled: policy.zdrEnabled,
        requestIsCurrent: () =>
            owner.isCurrent && !session.isCancelled && policy.isCurrent,
        privacyPolicy: policy,
        apiKeyHash: apiKeyHash,
        maxToolIterations: maxToolIterations,
        admissionReservation: reservation,
      );
      session._messageRepository = _ref.read(messageRepositoryProvider);
      session.generatedImageService = _ref.read(
        generatedImageAttachmentServiceProvider,
      );
      session._stopBackgroundMode = () async {
        // Stop must join an acquisition already dispatched for this session.
        final lease = await backgroundLease;
        await lease?.release(
          showCompletionNotification: true,
          wasSuccessful:
              session.isComplete &&
              !session.isCancelled &&
              session.error == null,
          conversationId: session.conversationId,
          messageId: session.assistantMessageId,
        );
      };
      owner.session = session;
      session._startupOwner = owner;
      session._terminalCallbacksSettled = () => _retireSession(session);
      _activeSessions[conversationId] = session;
    } catch (e) {
      reservation.release();
      rethrow;
    } finally {
      admission.release();
    }
    if (!owner.isCurrent) {
      await _cancelActiveSession(conversationId);
      return session;
    }

    _logger.event(
      LogEvents.chatStreamSessionStarted,
      fields: {
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'maxIterations': LogValue.count(maxToolIterations),
        'webSearchEnabled': LogValue.flag(webSearchEnabled),
      },
    );

    // Preserve system prompt so tool loop re-streams include it
    if (messages.isNotEmpty && messages.first.role == 'system') {
      session.systemPromptMessage = messages.first;
      _logger.event(
        LogEvents.chatSystemPromptPreservationObserved,
        fields: {
          'characterCount': LogValue.count(messages.first.content.length),
        },
      );
    }

    // Each session owns its protection, including acquisition during Stop.
    final background = _ref.read(backgroundStreamingServiceProvider);
    backgroundLease = () async {
      try {
        return await background.acquireStreamingLease(
          key: 'chat:$conversationId:${session.assistantMessageId}',
          userInitiated: true,
          onCancel: () async {
            if (identical(_activeSessions[conversationId], session)) {
              await cancelSession(conversationId);
            }
          },
          modelName: model.name,
          conversationId: conversationId,
        );
      } catch (e, stackTrace) {
        _logger.event(
          LogEvents.chatBackgroundProtectionDegraded,
          fields: {
            'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          },
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        return null;
      }
    }();
    await backgroundLease;
    if (session.isCancelled) return session;

    // Log streaming start
    _logger.event(
      LogEvents.chatApiRequestStarted,
      fields: {
        'modelId': LogValue.token(model.id),
        'messageCount': LogValue.count(messages.length),
        'hasAttachments': LogValue.flag(
          messages.any(
            (message) => message.images.isNotEmpty || message.files.isNotEmpty,
          ),
        ),
      },
    );
    _logger.event(
      LogEvents.chatStreamDurationStarted,
      fields: {'conversationId': LogValue.ref(LogRef.rowId(conversationId))},
    );
    session.streamDuration
      ..reset()
      ..start();

    // Get model settings (use provided settings or fetch from provider)
    final modelSettings =
        settings ??
        _ref.read(modelSettingsProvider.notifier).getSettings(model.uniqueKey);

    // Store context limit for tool loop re-streams
    session.contextMessageLimit = modelSettings.contextMessageLimit;

    try {
      final result = await _orchestrator.createInitialStream(
        session: session,
        model: model,
        messages: messages,
        modelSettings: modelSettings,
        webSearchEnabled: webSearchEnabled,
        tools: tools,
      );
      if (session.isCancelled) {
        await _cancelActiveSession(conversationId);
        return session;
      }
      if (result == null) {
        // createInitialStream wrote session.error before returning null.
        // Mark complete + failed and surface to the caller; the next
        // cancelSession for this conversation will clean up the entry.
        session.isComplete = true;
        session.updateStatus(StreamingStatus.failed);
        try {
          await _ref
              .read(messageRepositoryProvider)
              .deleteMessage(session.assistantMessageId);
        } finally {
          await _cleanupSession(session);
        }
        return session;
      }
      session.isFreeTier = result.isFreeTier;

      _logger.event(
        LogEvents.chatApiStreamStarted,
        fields: {'modelId': LogValue.token(model.id)},
      );
      session.updateStatus(StreamingStatus.streaming);

      final messageRepo = _ref.read(messageRepositoryProvider);
      try {
        await onStreamStarted?.call();
      } catch (error, stackTrace) {
        final discardedSubscription = result.stream.listen(
          null,
          onError: (Object streamError, StackTrace streamStackTrace) {
            _logger.event(
              LogEvents.chatStreamSubscriptionCancelDegraded,
              error: streamError,
              stackTrace: streamStackTrace,
            );
          },
        );
        try {
          await discardedSubscription.cancel();
        } catch (cancelError, cancelStackTrace) {
          _logger.event(
            LogEvents.chatStreamSubscriptionCancelDegraded,
            error: cancelError,
            stackTrace: cancelStackTrace,
          );
        }
        Error.throwWithStackTrace(error, stackTrace);
      }

      _orchestrator.attachChunkListener(
        stream: result.stream,
        session: session,
        messageRepo: messageRepo,
        model: model,
        modelSettings: modelSettings,
        tools: tools,
        webSearchEnabled: webSearchEnabled,
        conversationId: conversationId,
      );

      return session;
    } catch (e, stackTrace) {
      if (session.isCancelled) {
        await _cancelActiveSession(conversationId);
        return session;
      }
      // Log and extract user-friendly message from OpenRouterException
      final suppressionReason = CrashReportClassifier.suppressionReason(
        e,
        stackTrace,
      );
      if (e is AiTransferAdmissionException) {
        session.failure = StreamingFailure.privacyAdmission(e.reason);
        final localizations = _ref.read(appLocalizationsProvider);
        session.error =
            e.reason == AiTransferAdmissionFailure.retentionUnavailable
            ? localizations.zeroRetentionRequestBlocked
            : localizations.aiSharingReviewFailed;
        _logger.event(
          LogEvents.chatApiRequestFailed,
          fields: {'reason': LogValue.name(e.reason)},
          error: e,
        );
      } else if (e is OpenRouterException) {
        if (suppressionReason != null) {
          _logger.event(
            session.isCancelled
                ? LogEvents.chatApiRequestCancelled
                : e.code == ApiErrorCode.timeout
                ? LogEvents.chatApiRequestTimedOut
                : LogEvents.chatApiRequestFailed,
            fields: {
              'reason': LogValue.token(suppressionReason),
              if (e.code != null) 'errorCode': LogValue.errorCode(e.code!),
              'modelId': LogValue.token(model.id),
            },
            error: e,
          );
        } else {
          _logger.event(
            session.isCancelled
                ? LogEvents.chatApiRequestCancelled
                : e.code == ApiErrorCode.timeout
                ? LogEvents.chatApiRequestTimedOut
                : LogEvents.chatApiRequestFailed,
            fields: {
              if (e.code != null) 'errorCode': LogValue.errorCode(e.code!),
              'modelId': LogValue.token(model.id),
            },
            error: e,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
        }
        session.error = e.userMessage;
      } else if (suppressionReason != null) {
        _logger.event(
          session.isCancelled
              ? LogEvents.chatApiRequestCancelled
              : e is TimeoutException
              ? LogEvents.chatApiRequestTimedOut
              : LogEvents.chatApiRequestFailed,
          fields: {
            'reason': LogValue.token(suppressionReason),
            'modelId': LogValue.token(model.id),
          },
          error: e,
        );
        session.error = 'Streaming failed';
      } else {
        _logger.event(
          session.isCancelled
              ? LogEvents.chatApiRequestCancelled
              : e is TimeoutException
              ? LogEvents.chatApiRequestTimedOut
              : LogEvents.chatApiRequestFailed,
          fields: {
            'modelId': LogValue.token(model.id),
            'errorRuntimeType': LogValue.errorType(e),
          },
          error: e,
          stackTrace: stackTrace,
          localErrorDetail: true,
        );
        session.error = 'Streaming failed';
      }
      final timedOut =
          e is TimeoutException ||
          (e is OpenRouterException && e.code == ApiErrorCode.timeout);
      _logger.event(
        session.isCancelled
            ? LogEvents.chatStreamStatusCancelled
            : timedOut
            ? LogEvents.chatStreamStatusTimedOut
            : LogEvents.chatStreamStatusFailed,
        fields: {'conversationId': LogValue.ref(LogRef.rowId(conversationId))},
      );
      session.streamDuration.stop();
      _logger.event(
        session.isCancelled
            ? LogEvents.chatStreamDurationCancelled
            : timedOut
            ? LogEvents.chatStreamDurationTimedOut
            : LogEvents.chatStreamDurationFailed,
        fields: {
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'elapsedMs': LogValue.elapsed(session.streamDuration.elapsed),
        },
      );

      session.isComplete = true;
      session.updateStatus(StreamingStatus.failed);
      try {
        await _ref
            .read(messageRepositoryProvider)
            .deleteMessage(session.assistantMessageId);
      } finally {
        await _cleanupSession(session);
      }
      return session;
    }
  }

  /// Cancel an active session
  Future<void> cancelSession(int conversationId) {
    final title = _titles[conversationId];
    title?.cancel();
    final starting = _starting[conversationId];
    final stream = starting != null
        ? _cancelOwnedStartup(conversationId, starting)
        : _cancelActiveSession(conversationId);
    return title == null
        ? stream
        : Future.wait<void>([stream, title.completed]).then((_) {});
  }

  Future<void> _cancelOwnedStartup(
    int conversationId,
    _ChatStreamingStartupOwner owner,
  ) {
    owner.cancel();
    return owner.cancellation ??=
        Future.wait<void>([
          _cancelActiveSession(conversationId),
          owner.completed,
        ]).then<void>(
          (_) {},
          onError: (Object error, StackTrace stack) {
            // _cancelActiveSession reports the failure; keep the owner registered
            // but allow a later departure attempt to retry its persistence debt.
            owner.cancellation = null;
            Error.throwWithStackTrace(error, stack);
          },
        );
  }

  Future<void> _cancelActiveSession(int conversationId) {
    final activeCancellation = _cancellationFutures[conversationId];
    if (activeCancellation != null) return activeCancellation;

    final session = _activeSessions[conversationId];
    if (session == null) return Future<void>.value();

    // Install the shared future before cancellation begins so even synchronous
    // re-entry observes the operation already in flight.
    final completion = Completer<void>();
    final cancellation = completion.future;
    _cancellationFutures[conversationId] = cancellation;
    final operation = _cancelSession(session);
    unawaited(
      operation.then<void>(
        (_) {
          if (identical(_cancellationFutures[conversationId], cancellation)) {
            _cancellationFutures.remove(conversationId);
          }
          completion.complete();
        },
        onError: (Object error, StackTrace stackTrace) {
          AppLogger.instance.event(
            asyncFailureIsTimeout(error)
                ? LogEvents.chatStreamStatusTimedOut
                : LogEvents.chatStreamStatusFailed,
            fields: asyncFailureFields(
              error,
              source: 'chat_streaming_service',
              operation: 'cancel_active_session',
              category: 'chat',
            ),
          );

          // The registered session retains the debt and departure hook. Only
          // concurrent callers share an attempt; a later Stop must retry I/O.
          if (identical(_cancellationFutures[conversationId], cancellation)) {
            _cancellationFutures.remove(conversationId);
          }
          completion.completeError(error, stackTrace);
        },
      ),
    );
    return cancellation;
  }

  Future<void> _cancelSession(StreamingSession session) async {
    // Publish cancellation before the first await so a concurrently
    // initializing registered session cannot start provider work afterward.
    final alreadyTerminal = session.isComplete;
    session._cancellationInProgress = true;
    final messageRepo = session._messageRepository!;
    if (session._cancellationStage == null) {
      await _stopSessionWork(session);
      if (!alreadyTerminal) {
        await session.pendingContentFlush;
        await session.pendingReasoningFlush;
        await _orchestrator.persistPartialImages(session, messageRepo);
        session._cancellationStage = _CancellationStage.content;
      }
    }
    if (!alreadyTerminal) {
      await _settleCancelledMessage(session, messageRepo);
      session.isComplete = true;
    }
    session._cancellationInProgress = false;
    await _cleanupSession(session);
    session._acknowledgeTerminalPersistenceDebt();
    _retireSession(session);
  }

  Future<void> _stopSessionWork(StreamingSession session) async {
    final conversationId = session.conversationId;
    session.isCancelled = true;
    _logger.event(
      LogEvents.chatStreamStatusCancelled,
      fields: {'conversationId': LogValue.ref(LogRef.rowId(conversationId))},
    );
    session.streamDuration.stop();
    _logger.event(
      LogEvents.chatStreamDurationCancelled,
      fields: {
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'elapsedMs': LogValue.elapsed(session.streamDuration.elapsed),
      },
    );

    // Stop batch timer
    session.dbBatchTimer?.cancel();
    session.dbBatchTimer = null;
    // Stop paid upstream work immediately, even while local storage is stalled.
    session.cancelProviderRequest();
    await session.cancelSubscription();
    await session._joinOutstandingTerminalCallbacks();
  }

  Future<void> _settleCancelledMessage(
    StreamingSession session,
    MessageRepository messageRepo,
  ) async {
    final conversationId = session.conversationId;
    final retryingStatus =
        session._cancellationStage == _CancellationStage.status;
    // Once a phase succeeds, a later SQL refusal must not replay it. In
    // particular, cost settlement can release the direct generation's hold.
    switch (session._cancellationStage!) {
      case _CancellationStage.content:
        // Stop may beat the batch timer. Keep the final in-memory snapshot
        // before marking the message sent.
        if (session.content.isNotEmpty) {
          final persisted = await _settleMessageSql(
            () => messageRepo.updateContent(
              session.assistantMessageId,
              session.content,
            ),
          );
          if (!persisted) {
            _logDeletedConversation(session);
            session.persistenceDropped = true;
          }
        }
        session._cancellationStage = _CancellationStage.reasoning;
        continue reasoning;
      reasoning:
      case _CancellationStage.reasoning:
        if (!session.persistenceDropped &&
            (session.reasoning.isDirty || session.thinkingContent.isNotEmpty)) {
          final persisted = await _settleMessageSql(
            () => messageRepo.updateThinkingContent(
              session.assistantMessageId,
              session.thinkingContent,
            ),
          );
          if (!persisted) {
            _logDeletedConversation(session);
            session.persistenceDropped = true;
          }
        }
        session._cancellationStage = _CancellationStage.costs;
        continue costs;
      costs:
      case _CancellationStage.costs:
        await session.cancelSubscription();
        await _orchestrator.settleCapturedCosts(
          session: session,
          model: session.model,
          conversationId: conversationId,
        );
        session.updateStatus(StreamingStatus.cancelled);
        session._cancellationStage = _CancellationStage.status;
        continue status;
      status:
      case _CancellationStage.status:
        if (session.content.isNotEmpty && !session.persistenceDropped) {
          final id = session.assistantMessageId;
          final persisted = await _settleMessageSql(() async {
            // A direct Stop may retry after the live row was deleted.
            if (retryingStatus &&
                (await messageRepo.getMessage(id))?.isDeleted != false) {
              return false;
            }
            return messageRepo.updateStatus(id, tables.MessageStatus.sent);
          });
          if (!persisted) {
            _logDeletedConversation(session);
            session.persistenceDropped = true;
          }
          return;
        }
        // With no retained response, mark the triggering user message
        // cancelled before removing the empty assistant placeholder.
        final messages = await messageRepo.getMessages(conversationId);
        for (var index = messages.length - 1; index >= 0; index--) {
          if (messages[index].role == tables.MessageRole.user) {
            await messageRepo.updateStatus(
              messages[index].id,
              tables.MessageStatus.cancelled,
            );
            break;
          }
        }
        session._cancellationStage = _CancellationStage.removeEmptyReply;
        continue removeEmptyReply;
      removeEmptyReply:
      case _CancellationStage.removeEmptyReply:
        await messageRepo.deleteMessage(session.assistantMessageId);
    }
  }

  Future<bool> _settleMessageSql(Future<bool> Function() write) async {
    try {
      return await write();
    } on Exception catch (error) {
      // The cancellation boundary reports the original error. Only these
      // final snapshot writes qualify for Retry, including SQLite failures
      // carried through Drift's background-isolate wrapper.
      if (sqliteResultCode(error) != null) _retryableCloseErrors[error] = true;
      rethrow;
    }
  }

  /// Cancel every active stream and await its final database writes.
  ///
  /// Account partition switches use this before closing the old database so
  /// no stream can retain a repository from the previous identity.
  Future<void> cancelAllSessionsAndWait() async {
    final conversationIds = {
      ..._starting.keys,
      ..._titles.keys,
      ..._activeSessions.keys,
    }.toList();
    for (final conversationId in conversationIds) {
      await cancelSession(conversationId);
    }
  }

  Future<void> _cleanupSession(StreamingSession session) async {
    // A callback cancelled by Stop leaves terminal publication/cleanup to Stop.
    if (session._cancellationInProgress ||
        !identical(_activeSessions[session.conversationId], session)) {
      return;
    }
    try {
      await (session._cleanupFuture ??= _cleanupOwnedSession(session));
    } catch (error) {
      // The terminal callback/cancellation owner reports the original error.
      // Retain the session, while allowing failed background cleanup to retry.
      session._cleanupFuture = null;
      rethrow;
    }
    _retireSession(session);
  }

  Future<void> _cleanupOwnedSession(StreamingSession session) async {
    await session.cancelSubscription();
    await session._stopBackgroundMode!();
    session._retirementRequested = true;
    _retireSession(session);
  }

  void _retireSession(StreamingSession session) {
    if (!session._retirementRequested ||
        session._cancellationInProgress ||
        session._terminalCallbacks.isNotEmpty ||
        !identical(_activeSessions[session.conversationId], session)) {
      return;
    }
    _activeSessions.remove(session.conversationId);
    session._startupOwner?.removeCloseHook?.call();
    session._terminalCallbacksSettled = null;
    session.dispose();
  }

  void _logDeletedConversation(StreamingSession session) {
    _logger.event(
      LogEvents.chatMessagePersistenceBlocked,
      fields: {
        'phase': LogValue.token('mid_stream'),
        'conversationId': LogValue.ref(LogRef.rowId(session.conversationId)),
        'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
      },
    );
  }

  /// Trigger title generation for a new conversation
  /// Call this once when the first user message is sent, regardless of response status
  /// For voice messages, pass the audioPath to attempt audio-based title generation
  /// [parentAdmission] is the admission of the send that triggered the title.
  Future<void> triggerTitleGeneration({
    required int conversationId,
    required String userMessage,
    TitleRecipient? recipient,
    String? audioPath,
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    PrivacyPolicyRequest? privacyPolicy,
    bool Function()? requestIsCurrent,
    Future<void>? cancellationSignal,
  }) async {
    if (_disposed || requestIsCurrent?.call() == false) return;
    final identity = _ref.read(localDataIdentityProvider);
    final barrier = _ref.read(localDataWorkAdmissionBarrierProvider);
    final registration = barrier.acquire(identity);
    final epoch = _partitionEpoch;
    late final _ChatStreamingStartupOwner owner;
    try {
      // One owner covers readonly startup, real paid work and title publication.
      if (_titles.containsKey(conversationId)) return;
      owner = _ChatStreamingStartupOwner(
        identity: identity,
        barrier: barrier,
        generation: barrier.captureGeneration(identity),
        current: () =>
            _ref.mounted &&
            !_disposed &&
            _partitionEpoch == epoch &&
            _ref.read(localDataIdentityProvider) == identity &&
            (requestIsCurrent?.call() ?? true),
      );
      _titles[conversationId] = owner;
      owner.removeCloseHook = barrier.addCloseHook(() {
        owner.cancel();
        return owner.completed;
      });
    } finally {
      registration.release();
    }
    final parentCancellation = cancellationSignal;
    if (parentCancellation != null) {
      unawaited(parentCancellation.then<void>((_) => owner.cancel()));
    }
    try {
      await _triggerTitleGenerationOwned(
        owner: owner,
        recipient: recipient,
        conversationId: conversationId,
        userMessage: userMessage,
        audioPath: audioPath,
        transferOperation: transferOperation,
        parentAdmission: parentAdmission,
        privacyPolicy: privacyPolicy,
      );
    } finally {
      if (identical(_titles[conversationId], owner)) {
        _titles.remove(conversationId);
      }
      owner.removeCloseHook?.call();
      owner.finish();
    }
  }

  Future<void> _triggerTitleGenerationOwned({
    required _ChatStreamingStartupOwner owner,
    required int conversationId,
    required String userMessage,
    TitleRecipient? recipient,
    String? audioPath,
    AiTransferConsentOperation? transferOperation,
    GenerationAdmissionReservation? parentAdmission,
    PrivacyPolicyRequest? privacyPolicy,
  }) async {
    transferOperation ??= _ref
        .read(aiTransferConsentServiceProvider)
        ?.beginOperation(
          expectedIdentity: _ref.read(localDataIdentityProvider),
        );
    // Skip if already triggered for this conversation
    if (_titleGenerationTriggered.contains(conversationId)) {
      return;
    }

    try {
      final conversationRepo = _ref.read(conversationRepositoryProvider);
      final conversation = await owner.readOnly(
        () => conversationRepo.getConversation(conversationId),
      );
      if (conversation == null ||
          conversation.isDeleted ||
          conversation.kind != tables.ConversationKind.local) {
        return;
      }
      if (_titleGenerationTriggered.contains(conversationId)) return;
      _titleGenerationTriggered.add(conversationId);

      // Only generate if still has a default title. Agent Mode creates
      // conversations with the localized newChat string, so compare against
      // every shipped default placeholder instead of just English.
      if (_isDefaultConversationTitle(conversation.title)) {
        final titleService = _ref.read(titleGenerationServiceProvider);

        TitleGenerationResult? result;

        // A voice send already has a transcript. Never retry a failed audio
        // request with text or let a provider retry a paid title internally.
        try {
          if (userMessage.isNotEmpty || audioPath != null) {
            result = await ModelRetryScope.run(
              () => userMessage.isNotEmpty
                  ? titleService.generateTitleAndEmoji(
                      userMessage,
                      recipient: recipient,
                      transferOperation: transferOperation,
                      parentAdmission: parentAdmission,
                      privacyPolicy: privacyPolicy,
                      requestIsCurrent: () => owner.isCurrent,
                      cancellationSignal: owner.cancellationSignal,
                    )
                  : titleService.generateTitleFromAudio(
                      audioPath!,
                      recipient: recipient,
                      transferOperation: transferOperation,
                      parentAdmission: parentAdmission,
                      privacyPolicy: privacyPolicy,
                      requestIsCurrent: () => owner.isCurrent,
                      cancellationSignal: owner.cancellationSignal,
                    ),
              toolDelta: () {},
            );
          }
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.chatTitleGenerationDegraded,
            fields: {
              'phase': LogValue.token('title_request'),
              'errorRuntimeType': LogValue.errorType(error),
            },
            error: error,
          );
        }

        owner.requireCurrent();
        if (result != null) {
          await conversationRepo.updateTitleAndEmoji(
            conversationId,
            result.title,
            result.emoji,
          );
          final iconKind = result.emoji == null
              ? 'none'
              : (result.emoji!.startsWith('phosphor:') ? 'phosphor' : 'emoji');
          AppLogger.instance.event(
            LogEvents.chatTitleGenerationTrace,
            fields: {
              'phase': LogValue.token('conversation_updated'),
              'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
              'iconKind': LogValue.token(iconKind),
            },
          );
        } else {
          await _updateFallbackTitle(
            conversationRepo: conversationRepo,
            conversationId: conversationId,
            userMessage: userMessage,
          );
        }
      }
    } catch (e) {
      // Title generation failure is not critical - log and continue
      AppLogger.instance.event(
        LogEvents.chatTitleGenerationDegraded,
        fields: {
          'phase': LogValue.token('conversation_update'),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: e,
      );
    }
  }

  /// Wait for the main free-tier stream before spending another free-tier
  /// request on title generation. Failed or cancelled streams use the local
  /// fallback title and never call the title model.
  void triggerTitleGenerationAfterStream({
    required StreamingSession? session,
    required int conversationId,
    required String userMessage,
    String? audioPath,
    AiTransferConsentOperation? transferOperation,
    PrivacyPolicyRequest? privacyPolicy,
  }) {
    void handleTerminalStatus(StreamingStatus status) {
      if (status == StreamingStatus.completed &&
          session?.error == null &&
          session?.isCancelled == false) {
        unawaited(
          triggerTitleGeneration(
            recipient: session?.titleRecipient,
            conversationId: conversationId,
            userMessage: userMessage,
            audioPath: audioPath,
            transferOperation: transferOperation ?? session?.transferOperation,
            privacyPolicy: privacyPolicy ?? session?.privacyPolicy,
          ).catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.chatTitleGenerationDegraded,
              fields: {
                'phase': LogValue.token('terminal_dispatch'),
                'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
              },
              error: error,
              stackTrace: stackTrace,
            );
          }),
        );
      } else {
        unawaited(
          triggerFallbackTitle(
            conversationId: conversationId,
            userMessage: userMessage,
          ).catchError((Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              LogEvents.chatTitleGenerationDegraded,
              fields: {
                'phase': LogValue.token('fallback_dispatch'),
                'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
              },
              error: error,
              stackTrace: stackTrace,
            );
          }),
        );
      }
    }

    if (session == null) {
      handleTerminalStatus(StreamingStatus.failed);
      return;
    }
    if (session.isCancelled) {
      handleTerminalStatus(StreamingStatus.cancelled);
      return;
    }
    if (session.isComplete || session.error != null) {
      handleTerminalStatus(
        session.error == null
            ? StreamingStatus.completed
            : StreamingStatus.failed,
      );
      return;
    }

    late final StreamSubscription<StreamingStatus> subscription;
    subscription = session.statusStream.listen((status) {
      if (status != StreamingStatus.completed &&
          status != StreamingStatus.failed &&
          status != StreamingStatus.cancelled) {
        return;
      }
      runDetachedAction(
        event: LogEvents.chatStreamSubscriptionCancelDegraded,
        within: InteractionBudgets.storage,
        action: subscription.cancel,
      );
      handleTerminalStatus(status);
    });
  }

  /// Apply the existing non-AI title fallback without spending a model request.
  Future<void> triggerFallbackTitle({
    required int conversationId,
    required String userMessage,
  }) async {
    if (_titleGenerationTriggered.contains(conversationId)) {
      return;
    }

    try {
      final conversationRepo = _ref.read(conversationRepositoryProvider);
      final conversation = await conversationRepo.getConversation(
        conversationId,
      );
      if (conversation == null ||
          conversation.isDeleted ||
          conversation.kind != tables.ConversationKind.local) {
        return;
      }
      if (_titleGenerationTriggered.contains(conversationId)) return;
      _titleGenerationTriggered.add(conversationId);
      if (_isDefaultConversationTitle(conversation.title)) {
        await _updateFallbackTitle(
          conversationRepo: conversationRepo,
          conversationId: conversationId,
          userMessage: userMessage,
        );
      }
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.chatTitleGenerationDegraded,
        fields: {
          'phase': LogValue.token('fallback_apply'),
          'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
          'errorRuntimeType': LogValue.errorType(e),
        },
        error: e,
      );
    }
  }

  Future<void> _updateFallbackTitle({
    required ConversationRepository conversationRepo,
    required int conversationId,
    required String userMessage,
  }) async {
    final fallbackTitle = userMessage.length > 40
        ? '${userMessage.substring(0, 40).trim()}...'
        : userMessage.trim();
    await conversationRepo.updateTitleAndEmoji(
      conversationId,
      fallbackTitle,
      null,
    );
    AppLogger.instance.event(
      LogEvents.chatTitleGenerationTrace,
      fields: {
        'phase': LogValue.token('fallback_updated'),
        'conversationId': LogValue.ref(LogRef.rowId(conversationId)),
        'titleLength': LogValue.count(fallbackTitle.length),
      },
    );
  }

  /// Clean up title generation tracking for a deleted conversation
  void clearTitleGenerationTracking(int conversationId) {
    _titleGenerationTriggered.remove(conversationId);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _costLifetime.dispose();
    _partitionEpoch++;
    for (final title in _titles.values) {
      title.cancel();
    }
    for (final owner in _starting.values) {
      owner.cancel();
    }
    for (final conversationId in _activeSessions.keys.toList()) {
      // Capture repositories/background handles when the session is created;
      // retirement can then join dispatched effects without reading retired Ref.
      unawaited(
        _cancelActiveSession(conversationId).catchError((
          Object error,
          StackTrace stackTrace,
        ) {
          _logger.event(
            LogEvents.chatStreamSubscriptionCancelDegraded,
            error: error,
            stackTrace: stackTrace,
          );
        }),
      );
    }
  }
}

/// Selects the same replay branch and count-limited history for preparation and
/// dispatch. A pending user row reserves one slot without manufacturing DB data.
List<Message> selectChatContextMessages(
  List<Message> messages,
  int? limit, {
  int? resendUserMessageId,
  int? failedMessageId,
  bool pendingUserMessage = false,
  bool includeHistory = true,
}) {
  if (!includeHistory) return const [];
  if (resendUserMessageId != null && failedMessageId != null) {
    throw ArgumentError('Only one chat replay target is allowed');
  }
  final cutoffId = resendUserMessageId ?? failedMessageId;
  var selected = messages;
  if (cutoffId != null) {
    final index = messages.indexWhere((message) => message.id == cutoffId);
    if (index < 0) throw StateError('Chat context message unavailable');
    selected = messages
        .take(index + (resendUserMessageId == null ? 0 : 1))
        .toList(growable: false);
  }
  return trimMessagesToLimit(
    selected,
    limit,
    pendingTrailingEntries: pendingUserMessage ? 1 : 0,
  );
}

/// Trim a list of DB messages to the last [limit] entries,
/// removing orphan tool messages from the start.
/// Returns the full list if limit is null or 0 (unlimited).
/// [pendingTrailingEntries] reserves slots for not-yet-persisted user rows during
/// content-free consent planning, using the same tool-chain trimming rules.
List<Message> trimMessagesToLimit(
  List<Message> messages,
  int? limit, {
  int pendingTrailingEntries = 0,
}) {
  if (pendingTrailingEntries < 0) {
    throw ArgumentError.value(pendingTrailingEntries, 'pendingTrailingEntries');
  }
  if (limit == null ||
      limit <= 0 ||
      messages.length + pendingTrailingEntries <= limit) {
    return messages;
  }

  AppLogger.instance.event(
    LogEvents.chatContextTrimObserved,
    fields: {
      'messageCount': LogValue.count(messages.length),
      'limit': LogValue.count(limit),
    },
  );

  final retained = (limit - pendingTrailingEntries).clamp(0, messages.length);
  var trimmed = messages.sublist(messages.length - retained);

  // Remove orphan tool messages at the start вЂ” they'd reference
  // tool_call_ids from assistant messages that were trimmed away
  while (trimmed.isNotEmpty && trimmed.first.role == tables.MessageRole.tool) {
    trimmed = trimmed.sublist(1);
  }

  // Also remove a leading assistant message with tool_calls if its
  // tool results were trimmed (it would create an incomplete chain)
  if (trimmed.isNotEmpty &&
      trimmed.first.role == tables.MessageRole.assistant &&
      trimmed.first.toolCalls != null &&
      (trimmed.length < 2 || trimmed[1].role != tables.MessageRole.tool)) {
    trimmed = trimmed.sublist(1);
  }

  return trimmed;
}

final chatStreamingServiceProvider = Provider<ChatStreamingService>((ref) {
  final service = ChatStreamingService(
    ref,
    attachmentCache: ref.read(chatHistoryAttachmentCacheProvider),
  );
  ref.onDispose(() => service.dispose());
  return service;
});

/// Provider to watch streaming status for a specific conversation
final streamingSessionProvider = Provider.family<StreamingSession?, int>((
  ref,
  conversationId,
) {
  final service = ref.watch(chatStreamingServiceProvider);
  return service.getSession(conversationId);
});
