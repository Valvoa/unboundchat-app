// SPDX-License-Identifier: MIT
part of 'generation_cost_recorder.dart';

/// Billing evidence one paid helper request reports while it streams.
final class PaidGenerationAttempt {
  PaidGenerationAttempt({String? apiKeyHash}) : _apiKeyHash = apiKeyHash;

  final String? _apiKeyHash;
  String? _generationId;
  TokenUsage? _usage;
  Object? _unbilledRefusal;
  bool _responseObserved = false;

  String? get generationId => _generationId;
  TokenUsage? get usage => _usage;

  /// Runs synchronous caller checks before any provider handoff. Never place
  /// provider I/O or retry/continuation checks inside this callback.
  void checkBeforeDispatch(void Function() check) {
    try {
      check();
    } on AiTransferAdmissionException catch (refusal) {
      recordPreDispatchRefusal(refusal);
      rethrow;
    }
  }

  /// Records a refusal only when the caller can prove no provider request was
  /// handed off, including earlier retries. The exception type alone is not
  /// proof: a later continuation can refuse after a billable request.
  void recordPreDispatchRefusal(AiTransferAdmissionException refusal) {
    if (!_responseObserved) _unbilledRefusal = refusal;
  }

  /// Consumes one request, with no retry or continuation. A client consent
  /// refusal therefore precedes the only handoff. Once any chunk arrives,
  /// even a subsequent provider refusal cannot establish zero liability.
  Future<void> consumeSingleStream(
    Stream<StreamingChunk> Function() startStream,
    void Function(StreamingChunk) onChunk,
  ) => ModelRetryScope.run(() async {
    try {
      await for (final chunk in startStream()) {
        capture(chunk.generationId, chunk.usage);
        onChunk(chunk);
      }
    } catch (error) {
      final refused = switch (error) {
        AiTransferAdmissionException() => true,
        OpenRouterException() => error.rejectedBeforeOutput,
        // OpenAI assigns an HTTP status only on a failed HTTP request.
        OpenAIException() => const {
          400,
          401,
          403,
          404,
          429,
          503,
        }.contains(error.statusCode),
        // A streamed error inside HTTP 200 can also carry a numeric code.
        GeminiException() =>
          error.rejectedBeforeOutput ||
              (error.statusCode == 400 && error.code == 'invalid_request') ||
              error.credentialRejected ||
              error is GeminiHttpAccessDenied ||
              (error.statusCode == 404 && error.code == 'not_found'),
        _ => false,
      };
      if (!_responseObserved && refused) _unbilledRefusal = error;
      rethrow;
    }
  }, toolDelta: () {});

  /// Records the provider generation ID and usage reported so far.
  void capture(String? generationId, TokenUsage? usage) {
    _responseObserved = true;
    _unbilledRefusal = null;
    if (generationId != null && generationId.isNotEmpty) {
      _generationId ??= generationId;
    }
    _usage = usage ?? _usage;
  }
}

/// The durable dispatch boundary for helper model calls, shared with chat.
extension _PaidGenerationScope on GenerationCostRecorder {
  Future<T> _runPaid<T>({
    required ApiProviderType provider,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    required OpenRouterService? service,
    required bool free,
    required GenerationAdmissionReservation? parent,
  }) async {
    final identity = _ref.read(localDataIdentityProvider);
    // Snapshot before admission awaits or provider handoff; settlement must
    // never reread a replacement credential, even after delayed cost lookup.
    final attempt = PaidGenerationAttempt(
      apiKeyHash: provider == ApiProviderType.openRouter
          ? await _openRouterApiKeyHash()
          : await _directApiKeyHash(provider),
    );
    if (free) {
      final result = await request(attempt);
      await _recordPaid(provider, modelId, service, attempt, identity, null);
      return result;
    }
    final budget = _ref.read(budgetProvider.notifier);
    final admission = parent == null
        ? await budget.reserveGenerationAdmission(
            identity: identity,
            provider: provider,
            modelId: modelId,
          )
        : await budget.reserveNestedGenerationAdmission(
            parent: parent,
            identity: identity,
            provider: provider,
            modelId: modelId,
          );
    if (admission == null) {
      throw BudgetExceededException(
        localizeBudgetWarning(
          budget.getBudgetWarning(),
          _ref.read(appLocalizationsProvider),
        ),
      );
    }
    Object? failure;
    try {
      if (!_ownsIdentity(identity)) {
        throw StateError('Paid helper account changed before dispatch');
      }
      await admission.dispatch();
      // A saved but unsent hold for a switched account stays held: the old
      // account's ledger is fenced, so it is not rewritten from here.
      if (!_ownsIdentity(identity)) {
        throw StateError('Paid helper account changed before handoff');
      }
      return await request(attempt);
    } catch (error) {
      failure = error;
      rethrow;
    } finally {
      await _settlePaid(
        provider: provider,
        modelId: modelId,
        service: service,
        attempt: attempt,
        admission: admission,
        failure: failure,
      );
    }
  }

  bool _ownsIdentity(LocalDataIdentity identity) =>
      !_lifetime.isDisposed && _ref.read(localDataIdentityProvider) == identity;

  Future<void> _settlePaid({
    required ApiProviderType provider,
    required String modelId,
    required OpenRouterService? service,
    required PaidGenerationAttempt attempt,
    required GenerationAdmissionReservation admission,
    required Object? failure,
  }) async {
    final identity = admission.identity;
    // Never sent, so provably unbilled; this touches no durable state.
    if (!admission.isDispatched) {
      admission.release();
      return;
    }
    if (!_ownsIdentity(identity)) return;
    try {
      final generationId = attempt._generationId;
      final reported = attempt._usage?.cost;
      if (generationId == null &&
          attempt._usage == null &&
          failure != null &&
          identical(failure, attempt._unbilledRefusal)) {
        // The same failure proved that this attempt could not be billed.
        admission.releaseRefusedDispatch();
        await admission.persist();
        return;
      }
      // Direct providers settle under the local operation, as chat does. An
      // OpenRouter reply without an ID can settle only on a reported cost:
      // a local ID is not something the provider can be asked about.
      final settlementId =
          generationId ??
          (provider != ApiProviderType.openRouter ||
                  (reported != null && reported.isFinite && reported > 0)
              ? admission.reservationId
              : null);
      if (settlementId == null) {
        admission.transfer();
        AppLogger.instance.event(
          LogEvents.analyticsCostRecordingBlocked,
          error: failure,
          fields: {
            'reason': LogValue.token('generation_id_unavailable'),
            'provider': LogValue.name(provider),
          },
        );
        return;
      }
      _ref
          .read(budgetProvider.notifier)
          .promoteGenerationAdmission(
            admission: admission,
            generationId: settlementId,
            amount: reported,
            provider: provider,
            modelId: modelId,
          );
      try {
        await admission.persist();
      } catch (error, stackTrace) {
        // The failed write blocks further admission; the provider ID is
        // still known here, so settle it rather than leave it unrecorded.
        AppLogger.instance.event(
          LogEvents.analyticsCostSettlementDegraded,
          error: error,
          stackTrace: stackTrace,
        );
      }
      await _recordPaid(
        provider,
        modelId,
        service,
        attempt,
        identity,
        settlementId,
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.analyticsCostSettlementDegraded,
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  Future<void> _recordPaid(
    ApiProviderType provider,
    String modelId,
    OpenRouterService? service,
    PaidGenerationAttempt attempt,
    LocalDataIdentity identity,
    String? settlementId,
  ) {
    final metadata = GenerationCostMetadata(
      generationId: settlementId ?? attempt._generationId,
      usage: attempt._usage,
      identity: identity,
      apiKeyHash: attempt._apiKeyHash,
    );
    return provider == ApiProviderType.openRouter
        ? recordOpenRouter(
            modelId: modelId,
            metadata: metadata,
            service: service,
          )
        : recordDirect(
            provider: provider,
            modelId: modelId,
            metadata: metadata,
          );
  }
}
