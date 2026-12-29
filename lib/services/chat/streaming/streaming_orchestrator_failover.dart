// SPDX-License-Identifier: MIT
part of 'streaming_orchestrator.dart';

/// Same-model failover for Gemini-direct sends.
///
/// When Google keeps refusing a request as overloaded or rate limited after
/// [GeminiService]'s own retries, and nothing has been streamed yet, the turn
/// is re-sent once to the identical model through OpenRouter. That needs the
/// model in the loaded OpenRouter catalog and a user OpenRouter key (never
/// the free tier). The reply carries a [ProviderFailoverNotice] so the user
/// can see which provider answered.
///
/// Money follows the provider that answered: Google's refused attempt
/// produced no generation, so its hold is released as unbilled, and the
/// OpenRouter request is admitted and durably dispatched under its own hold
/// like any OpenRouter send. The OpenRouter client runs its own AI-transfer
/// consent fence for the new destination; a refusal there sends nothing,
/// releases that hold, and surfaces Google's original error.
extension _StreamingOrchestratorFailover on StreamingOrchestrator {
  /// [primary], plus the OpenRouter failover when it applies.
  ///
  /// Built on a controller rather than `async*` so Stop cancels whichever
  /// provider stream is active at once instead of waiting for its next event.
  Stream<StreamingChunk> _withGeminiFailover({
    required StreamingSession session,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required ModelSettings modelSettings,
    required Stream<StreamingChunk> primary,
  }) {
    final controller = StreamController<StreamingChunk>();
    StreamSubscription<StreamingChunk>? active;
    var emitted = false;
    var failingOver = false;

    void fail(Object error, StackTrace stackTrace) {
      if (controller.isClosed) return;
      controller.addError(error, stackTrace);
      unawaited(controller.close());
    }

    void attach(StreamSubscription<StreamingChunk> subscription) {
      if (!controller.hasListener) {
        unawaited(subscription.cancel());
        return;
      }
      active = subscription;
    }

    controller
      ..onListen = () {
        active = primary.listen(
          (chunk) {
            emitted = true;
            controller.add(chunk);
          },
          onError: (Object error, StackTrace stackTrace) {
            AppLogger.instance.event(
              asyncFailureIsTimeout(error)
                  ? LogEvents.chatStreamStatusTimedOut
                  : LogEvents.chatStreamStatusFailed,
              fields: asyncFailureFields(
                error,
                source: 'streaming_orchestrator_failover',
                operation: 'with_gemini_failover',
                category: 'chat',
              ),
            );

            if (failingOver) return;
            if (error is GeminiException &&
                !emitted &&
                error.isTransientCapacityRejection) {
              failingOver = true;
              active = null;
              _failOverToOpenRouter(
                session: session,
                model: model,
                messages: messages,
                modelSettings: modelSettings,
                error: error,
                stackTrace: stackTrace,
                controller: controller,
                attach: attach,
                fail: fail,
              ).catchError((Object error, StackTrace stack) {
                AppLogger.instance.event(
                  asyncFailureIsTimeout(error)
                      ? LogEvents.chatStreamStatusTimedOut
                      : LogEvents.chatStreamStatusFailed,
                  fields: asyncFailureFields(
                    error,
                    source: 'streaming_orchestrator_failover',
                    operation: 'with_gemini_failover',
                    category: 'chat',
                  ),
                );
                return fail(error, stack);
              });
              return;
            }
            controller.addError(error, stackTrace);
          },
          onDone: () {
            if (!failingOver && !controller.isClosed) {
              unawaited(controller.close());
            }
          },
        );
      }
      ..onPause = () {
        active?.pause();
      }
      ..onResume = () {
        active?.resume();
      }
      ..onCancel = () {
        final subscription = active;
        active = null;
        return subscription?.cancel();
      };
    return controller.stream;
  }

  Future<void> _failOverToOpenRouter({
    required StreamingSession session,
    required UnifiedModel model,
    required List<ChatMessage> messages,
    required ModelSettings modelSettings,
    required GeminiException error,
    required StackTrace stackTrace,
    required StreamController<StreamingChunk> controller,
    required void Function(StreamSubscription<StreamingChunk>) attach,
    required void Function(Object, StackTrace) fail,
  }) async {
    final twin = await _admitGeminiFailover(
      session: session,
      model: model,
      error: error,
    );
    if (twin == null) {
      fail(error, stackTrace);
      return;
    }
    final service = await _ref.read(asyncOpenRouterServiceProvider.future);
    if (service == null || session.isCancelled || !controller.hasListener) {
      if (service == null) {
        _logFailoverBlocked(model, error, 'openrouter_unavailable');
      }
      // Nothing reached OpenRouter, so its hold is known to be unbilled.
      _abandonFailover(session);
      await _flushCostHolds(session);
      fail(error, stackTrace);
      return;
    }
    _logger.event(
      LogEvents.chatProviderFailoverStarted,
      fields: {
        'fromProvider': LogValue.name(model.provider),
        'toProvider': LogValue.name(twin.provider),
        'modelId': LogValue.token(twin.id),
        if (error.statusCode case final statusCode?)
          'statusCode': LogValue.number(statusCode),
        'errorCode': LogValue.errorCode(error.errorCode),
        'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
      },
    );
    var fallbackEmitted = false;
    var refused = false;
    late final StreamSubscription<StreamingChunk> subscription;
    subscription = service
        .streamMessage(
          transferPurpose: AiTransferPurpose.chat,
          transferOperation: session.transferOperation,
          requestIsCurrent: session.requestIsCurrent,
          modelId: twin.id,
          messages: messages,
          // Only what Google would have received: no tools or web search.
          temperature: modelSettings.temperature,
          maxTokens: modelSettings.maxTokens,
          supportsImageGeneration: twin.supportsImageGeneration,
          zdrEnabled: session.zdrEnabled,
          cancelToken: session.beginProviderRequest(),
        )
        .listen(
          (chunk) {
            if (fallbackEmitted) {
              controller.add(chunk);
              return;
            }
            fallbackEmitted = true;
            // Save the notice before the first words appear, so the reply
            // is never shown without saying who answered it.
            subscription.pause();
            unawaited(
              _recordFailoverNotice(session, twin).whenComplete(() {
                controller.add(chunk);
                subscription.resume();
              }),
            );
          },
          onError: (Object streamError, StackTrace streamStackTrace) {
            if (streamError is! AiTransferAdmissionException ||
                fallbackEmitted) {
              controller.addError(streamError, streamStackTrace);
              return;
            }
            // The consent fence refused before any byte left the device.
            refused = true;
            _logger.event(
              LogEvents.chatProviderFailoverBlocked,
              fields: {
                'reason': LogValue.token('transfer_refused'),
                'refusal': LogValue.name(streamError.reason),
                'toProvider': LogValue.name(twin.provider),
              },
              error: streamError,
            );
            _abandonFailover(session);
            unawaited(
              _flushCostHolds(
                session,
              ).whenComplete(() => fail(error, stackTrace)),
            );
          },
          onDone: () {
            // A refusal ends the turn with Google's error once holds settle.
            if (!refused && !controller.isClosed) {
              unawaited(controller.close());
            }
          },
        );
    attach(subscription);
  }

  /// Checks every failover precondition and, when they hold, moves the
  /// session's cost hold from Google to the OpenRouter twin and dispatches
  /// it. Returns the twin, or null when the Google error must surface.
  Future<UnifiedModel?> _admitGeminiFailover({
    required StreamingSession session,
    required UnifiedModel model,
    required GeminiException error,
  }) async {
    if (session.isCancelled) return null;
    final twin = findOpenRouterCatalogTwin(_ref.read(allModelsProvider), model);
    final blockedReason = twin == null
        ? 'catalog_model_missing'
        : session.zdrEnabled && !twin.supportsZdr
        ? 'zdr_unsupported'
        : !await _hasOpenRouterKey()
        ? 'openrouter_key_missing'
        : null;
    if (blockedReason != null) {
      _logFailoverBlocked(model, error, blockedReason);
      return null;
    }
    if (session.isCancelled) return null;

    // Google answered with an error status and generated nothing, so its
    // dispatched hold is released as unbilled before OpenRouter is admitted.
    session.takeAdmissionReservation()?.releaseRefusedDispatch();
    await _flushCostHolds(session);
    final admission = await _ref
        .read(budgetProvider.notifier)
        .reserveGenerationAdmission(
          identity: session.localDataIdentity,
          provider: twin!.provider,
          modelId: twin.id,
        );
    if (admission == null) {
      _logFailoverBlocked(model, error, 'budget_admission');
      return null;
    }
    if (session.isCancelled) {
      admission.release();
      return null;
    }
    session.admissionReservation = admission;
    session.failoverModel = twin;
    if (!await _preparePaidDispatch(session)) {
      // Stop landed while the hold was saved. Nothing was sent to OpenRouter.
      _abandonFailover(session);
      await _flushCostHolds(session);
      return null;
    }
    return twin;
  }

  /// Chat copy for a failed Gemini-direct stream. A capacity rejection names
  /// Google and its status so it is not mistaken for an OpenRouter failure;
  /// a rate limit also says what to do and, when Google sent Retry-After,
  /// about how long to wait.
  String _geminiErrorMessage(GeminiException error) {
    if (error is GeminiHttpAccessDenied) {
      return _ref.read(appLocalizationsProvider).runtimeFault403;
    }
    if (error.code == 'content_policy_violation') {
      return _ref
          .read(appLocalizationsProvider)
          .runtimeActivityFailedContentPolicy;
    }
    final statusCode = error.statusCode;
    if (!error.isTransientCapacityRejection || statusCode == null) {
      return error.userMessage;
    }
    final l10n = _ref.read(appLocalizationsProvider);
    final provider = providerFailoverBrandName(ApiProviderType.google.name);
    if (error.code != 'rate_limit') {
      return l10n.providerTemporarilyUnavailable(provider, '$statusCode');
    }
    final requestedWait = error.requestedWait ?? Duration.zero;
    if (requestedWait <= Duration.zero) {
      return l10n.providerRateLimited(provider, '$statusCode');
    }
    // Rounded up, so the shown wait is never shorter than Google asked for.
    final seconds = (requestedWait.inMilliseconds / 1000).ceil();
    final wait = seconds < 60
        ? l10n.secondsFormat(seconds)
        : l10n.minutes((seconds / 60).ceil());
    return l10n.providerRateLimitedWait(provider, '$statusCode', wait);
  }

  Future<bool> _hasOpenRouterKey() async {
    final key = await _ref
        .read(secureStorageProvider)
        .getApiKey(ApiProvider.openRouter);
    return key != null && key.isNotEmpty;
  }

  /// Returns the turn to Google's error after an unsent OpenRouter attempt:
  /// its hold is released and settlement no longer follows the twin.
  void _abandonFailover(StreamingSession session) {
    session.takeAdmissionReservation()?.releaseRefusedDispatch();
    session.failoverModel = null;
  }

  Future<void> _flushCostHolds(StreamingSession session) =>
      _ref.read(costReservationLedgerProvider).flush(session.localDataIdentity);

  void _logFailoverBlocked(
    UnifiedModel model,
    GeminiException error,
    String reason,
  ) {
    _logger.event(
      LogEvents.chatProviderFailoverBlocked,
      fields: {
        'reason': LogValue.token(reason),
        'fromProvider': LogValue.name(model.provider),
        'modelId': LogValue.token(model.id),
        'errorCode': LogValue.errorCode(error.errorCode),
      },
    );
  }

  /// Persists the notice once OpenRouter has actually started answering.
  /// A failed write is logged and the reply still streams.
  Future<void> _recordFailoverNotice(
    StreamingSession session,
    UnifiedModel twin,
  ) async {
    final notice = ProviderFailoverNotice(
      fromProvider: session.model.provider.name,
      toProvider: twin.provider.name,
      modelId: twin.id,
    );
    final repo = _ref.read(messageRepositoryProvider);
    try {
      final message = await repo.getMessage(session.assistantMessageId);
      if (message == null) return;
      final merged = notice.mergeInto(message.requestMetadata);
      if (merged == null) {
        _logger.event(
          LogEvents.chatProviderFailoverDegraded,
          fields: {
            'phase': LogValue.token('notice_metadata_not_object'),
            'messageId': LogValue.ref(LogRef.rowId(message.id)),
          },
        );
        return;
      }
      await repo.updateRequestMetadata(message.id, merged);
    } catch (error, stackTrace) {
      _logger.event(
        LogEvents.chatProviderFailoverDegraded,
        fields: {
          'phase': LogValue.token('notice_write'),
          'messageId': LogValue.ref(LogRef.rowId(session.assistantMessageId)),
          'errorRuntimeType': LogValue.errorType(error),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }
}
