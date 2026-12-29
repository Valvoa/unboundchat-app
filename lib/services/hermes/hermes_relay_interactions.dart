// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

const _hermesInteractionRequestTimeout = Duration(seconds: 20);

typedef _HermesLiveStopTarget = ({
  HermesConversationBinding binding,
  HermesConversationAddress? wireAddress,
});

extension _HermesRelaySessionInteractions on HermesRelaySession {
  Future<HermesConversationAddress?> _interactionConversationAddress(
    String gatewayId,
    String scopeId,
  ) async {
    if (_protocolDescriptor?.protocolVersion != 3) return null;
    final lookup = _repository;
    if (lookup is! HermesConversationBindingLookup ||
        lookup is! HermesConversationRepository) {
      return null;
    }
    final id = await (lookup as HermesConversationBindingLookup)
        .findConversationId(gatewayId: gatewayId, channelId: scopeId);
    _verifyIdentity();
    if (id == null) return null;
    final result = await (lookup as HermesConversationRepository)
        .loadConversationAddress(id);
    _verifyIdentity();
    return result.value;
  }

  HermesInteractiveMessengerRepository? get _interactiveRepository {
    final repository = _repository;
    return repository is HermesInteractiveMessengerRepository
        ? repository as HermesInteractiveMessengerRepository
        : null;
  }

  Future<HermesPromptAnswerActionResult> _answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) async {
    final repository = _interactiveRepository;
    if (repository == null) {
      return const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
      );
    }
    late final HermesPromptAnswerTarget target;
    try {
      _ensureActive();
      target = await repository.loadPromptAnswerTarget(promptLocalMessageId);
      _ensureActive();
      // log-hygiene: ignore unavailable is returned by answerPrompt
    } on Object {
      return const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
      );
    }
    final readiness = _captureInteractionAdmission(
      target.gatewayId,
      HermesRelayProtocolCapability.interactivePrompts,
    );
    final admission = readiness.admission;
    if (admission == null) {
      return HermesPromptAnswerActionResult(
        state:
            readiness.preparationNotStarted &&
                target.permitsAnswerPreparation(
                  optionId,
                  retry: hermesShownAnswerRetry,
                )
            ? HermesPromptAnswerActionState.preparationNotStarted
            : HermesPromptAnswerActionState.unavailable,
      );
    }

    late final HermesPromptAnswerAttempt attempt;
    try {
      attempt = await repository.preparePromptAnswer(
        target: target,
        optionId: optionId,
        deviceId: admission.deviceId,
        deviceGeneration: admission.deviceGeneration,
      );
      // log-hygiene: ignore unavailable is returned by answerPrompt
    } on Object {
      return const HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
      );
    }
    if (!attempt.claimed) {
      return HermesPromptAnswerActionResult(
        state: switch (target.prompt.pendingAnswer?.state) {
          HermesPromptPendingState.submitUnknown =>
            HermesPromptAnswerActionState.submitUnknown,
          HermesPromptPendingState.failed =>
            HermesPromptAnswerActionState.failed,
          _ => HermesPromptAnswerActionState.unavailable,
        },
        answerId: attempt.answerId,
      );
    }
    if (!_interactionAdmissionIsCurrent(admission)) {
      await _finishPromptNoSendIfOwned(repository, attempt);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
        answerId: attempt.answerId,
      );
    }
    return _trackGatewayInteraction(
      admission,
      _sendPromptAnswer(repository, attempt, admission),
    );
  }

  Future<HermesPromptAnswerActionResult> _sendPromptAnswer(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    _HermesInteractionAdmission admission,
  ) async {
    final transport = _relay;
    if (transport is! HermesRelayRichTransport) {
      await _finishPromptNoSendIfOwned(repository, attempt);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
        answerId: attempt.answerId,
      );
    }
    final wireAddress = await _interactionConversationAddress(
      admission.gatewayId,
      attempt.target.channelId,
    );
    if (admission.protocol.protocolVersion == 3 && wireAddress == null) {
      await _finishPromptNoSendIfOwned(repository, attempt);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
        answerId: attempt.answerId,
      );
    }
    final action = HermesRelayAnswerPromptAction(
      channelId: wireAddress?.rootChannelId ?? attempt.target.channelId,
      conversationId: wireAddress?.remoteConversationId,
      answerId: attempt.answerId,
      promptMessageId: attempt.target.promptMessageId,
      promptId: attempt.target.prompt.promptId,
      optionId: attempt.optionId,
    );
    late final HermesRelayPromptAnswerAccepted accepted;
    try {
      accepted = await _boundedRelayInteraction(
        _dispatchConversationPromptAnswer(
          repository,
          attempt,
          admission,
          wireAddress,
          () => (transport as HermesRelayRichTransport).answerPrompt(
            gatewayId: admission.gatewayId,
            deviceId: admission.deviceId,
            deviceGeneration: admission.deviceGeneration,
            capabilityRevision: admission.capabilityRevision,
            protocol: admission.protocol,
            action: action,
          ),
        ),
        phase: 'prompt_answer',
        admission: admission,
        onLateCompletion: (completion) =>
            _settleLatePromptAnswer(repository, attempt, admission, completion),
      );
    } on HermesRelayRichResponseWithoutIdentity<
      // log-hygiene: ignore submitted reports the validated remote acceptance
      HermesRelayPromptAnswerAccepted
    > catch (error) {
      accepted = error.result;
      // log-hygiene: ignore _finishPromptTransportFailure returns the mapped action result
    } on HermesRelayTransportException catch (error) {
      return _finishPromptTransportFailure(
        repository,
        attempt,
        admission,
        error,
      );
      // log-hygiene: ignore submitUnknown and the durable attempt report this failure
    } on HermesRelayWireException {
      await _finishPromptUnknownIfCurrent(repository, attempt, admission);
      _requestPromptRecoveryIfCurrent(admission);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitUnknown,
        answerId: attempt.answerId,
      );
      // log-hygiene: ignore bounded logs the deadline and submitUnknown reports it
    } on TimeoutException {
      await _finishPromptUnknownIfCurrent(repository, attempt, admission);
      _requestPromptRecoveryIfCurrent(admission);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitUnknown,
        answerId: attempt.answerId,
      );
      // log-hygiene: ignore unavailable reports the ownership fence to the caller
    } on SyncOwnershipException {
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.unavailable,
        answerId: attempt.answerId,
      );
      // log-hygiene: ignore submitUnknown and the durable attempt report this failure
    } on Object {
      await _finishPromptUnknownIfCurrent(repository, attempt, admission);
      _requestPromptRecoveryIfCurrent(admission);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitUnknown,
        answerId: attempt.answerId,
      );
    }
    await _publishKnownPromptAcceptance(
      repository,
      attempt,
      accepted,
      admission,
    );
    if (_interactionAdmissionIsCurrent(admission)) {
      admission.state.lastSignalWork = _nudge(admission.state);
    }
    return HermesPromptAnswerActionResult(
      state: HermesPromptAnswerActionState.submitted,
      answerId: attempt.answerId,
    );
  }

  Future<HermesRelayPromptAnswerAccepted> _dispatchConversationPromptAnswer(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    _HermesInteractionAdmission admission,
    HermesConversationAddress? expectedAddress,
    Future<HermesRelayPromptAnswerAccepted> Function() send,
  ) {
    if (admission.protocol.protocolVersion != 3) return send();
    void current() {
      if (!_interactionAdmissionIsCurrent(admission)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
    }

    // A saved answer is the original user intent; replay never mints a grant
    // for a different option, recipient, route, or restored prompt.
    return withHermesTransferAttempt(
      HermesTransferAttempt(
        gatewayId: admission.gatewayId,
        verify: () async {
          current();
          final target = await repository.loadPromptAnswerTarget(
            attempt.target.localMessageId,
          );
          current();
          final pending = target.prompt.pendingAnswer;
          final address = await _interactionConversationAddress(
            admission.gatewayId,
            target.channelId,
          );
          current();
          if (target.messageBindingId != attempt.target.messageBindingId ||
              target.gatewayId != attempt.target.gatewayId ||
              target.channelId != attempt.target.channelId ||
              target.promptMessageId != attempt.target.promptMessageId ||
              target.prompt.promptId != attempt.target.prompt.promptId ||
              pending == null ||
              pending.restoreQuarantined ||
              pending.answerId != attempt.answerId ||
              pending.optionId != attempt.optionId ||
              pending.deviceId != attempt.deviceId ||
              pending.deviceGeneration != attempt.deviceGeneration ||
              pending.attemptFence != attempt.attemptFence ||
              pending.state != HermesPromptPendingState.sending ||
              address == null ||
              address != expectedAddress) {
            throw const HermesMessengerException(
              HermesMessengerFailure.gatewayEpochMismatch,
            );
          }
        },
        verifyCurrent: current,
      ),
      send,
    );
  }

  Future<HermesPromptAnswerActionResult> _finishPromptTransportFailure(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    _HermesInteractionAdmission admission,
    HermesRelayTransportException error,
  ) async {
    if (error.failure == HermesRelayTransportFailure.timedOut ||
        error.failure == HermesRelayTransportFailure.networkUnavailable) {
      await _finishPromptUnknownIfCurrent(repository, attempt, admission);
      _requestPromptRecoveryIfCurrent(admission);
      return HermesPromptAnswerActionResult(
        state: HermesPromptAnswerActionState.submitUnknown,
        answerId: attempt.answerId,
      );
    }

    final admissionFailure = switch (error.code) {
      HermesRelayErrorCode.staleCapabilityProfile =>
        HermesPromptAnswerFailureReason.staleCapabilityProfile,
      HermesRelayErrorCode.deviceGenerationMismatch =>
        HermesPromptAnswerFailureReason.deviceGenerationMismatch,
      _ => HermesPromptAnswerFailureReason.knownRejection,
    };
    if (error.code == HermesRelayErrorCode.accountDeleting) {
      await _handleAccountDeleting(
        error,
        knownGatewayIds: [admission.gatewayId],
      );
    } else if (error.statusCode == 401 || error.statusCode == 403) {
      _handleAuthorizationRejection(error);
    }
    if (_interactionAdmissionIsCurrent(admission)) {
      await repository.finishPromptAnswerAttempt(
        attempt,
        HermesPromptAnswerOutcome.rejected(admissionFailure),
      );
    }
    if (admissionFailure != HermesPromptAnswerFailureReason.knownRejection) {
      _requestPromptTopologyRecoveryIfOwned(admission);
    } else if (attempt.hadAmbiguousAttempt) {
      _requestPromptRecoveryIfCurrent(admission);
    }
    return HermesPromptAnswerActionResult(
      state: attempt.hadAmbiguousAttempt
          ? HermesPromptAnswerActionState.submitUnknown
          : HermesPromptAnswerActionState.failed,
      answerId: attempt.answerId,
    );
  }

  Future<void> _recoverPromptAnswersAfterCatchUp(GatewaySession state) async {
    final repository = _interactiveRepository;
    if (repository == null) return;
    final admission = _captureInteractionAdmission(
      state.gatewayId,
      HermesRelayProtocolCapability.interactivePrompts,
    ).admission;
    if (admission == null || !identical(admission.state, state)) return;
    final attempts = await repository.claimResumablePromptAnswers(
      gatewayId: admission.gatewayId,
      deviceId: admission.deviceId,
      deviceGeneration: admission.deviceGeneration,
    );
    for (var index = 0; index < attempts.length; index++) {
      final attempt = attempts[index];
      if (!_interactionAdmissionIsCurrent(admission)) {
        for (final unsent in attempts.skip(index)) {
          await _finishPromptNoSendIfOwned(repository, unsent);
        }
        return;
      }
      await _sendPromptAnswer(repository, attempt, admission);
    }
  }

  Future<HermesLiveStopResult> _requestLiveStop({
    required int conversationId,
  }) async {
    final repository = _repository;
    if (repository is! HermesRichMessengerRepository) {
      return const HermesLiveStopResult(
        state: HermesLiveStopState.unavailable,
        clientActionId: null,
      );
    }
    // A stalled read settles unavailable before any action identity exists;
    // the deadline drops the abandoned preparation, so it never sends later.
    final target = await boundedOr(
      _prepareLiveStop(
        repository as HermesRichMessengerRepository,
        conversationId,
      ),
      fallback: null,
      within: _interactionRequestTimeout,
      onFailure: LogEvents.performanceBoundedOperationTimedOut,
      fields: {
        'operation': LogValue.token('hermes_stop_prepare'),
        'provider': LogValue.token('hermes'),
      },
    );
    if (target == null) {
      return const HermesLiveStopResult(
        state: HermesLiveStopState.unavailable,
        clientActionId: null,
      );
    }
    final (:binding, :wireAddress) = target;
    final admission = _captureInteractionAdmission(
      binding.gatewayId,
      HermesRelayProtocolCapability.liveStop,
    ).admission;
    final transport = _relay;
    if (admission == null || transport is! HermesRelayRichTransport) {
      return const HermesLiveStopResult(
        state: HermesLiveStopState.unavailable,
        clientActionId: null,
      );
    }
    final clientActionId = _interactionIdGenerator();
    if (!_isUuid(clientActionId)) {
      return const HermesLiveStopResult(
        state: HermesLiveStopState.unavailable,
        clientActionId: null,
      );
    }
    _AccountDeletingObservation? terminalObservation;
    final actual =
        _trackGatewayInteractionAction(admission, () {
          if (!_interactionAdmissionIsCurrent(admission)) {
            return Future.value(
              const HermesLiveStopResult(
                state: HermesLiveStopState.unavailable,
                clientActionId: null,
              ),
            );
          }
          return _sendLiveStop(
            () => (transport as HermesRelayRichTransport).requestLiveStop(
              gatewayId: admission.gatewayId,
              deviceId: admission.deviceId,
              deviceGeneration: admission.deviceGeneration,
              capabilityRevision: admission.capabilityRevision,
              protocol: admission.protocol,
              action: HermesRelayStopRunAction(
                channelId: wireAddress?.rootChannelId ?? binding.channelId,
                conversationId: wireAddress?.remoteConversationId,
                clientActionId: clientActionId,
              ),
            ),
            clientActionId: clientActionId,
            observeTerminal: () {
              terminalObservation ??= _observeAccountDeleting([
                admission.gatewayId,
              ]);
            },
          );
        }).whenComplete(() {
          final observation = terminalObservation;
          if (observation != null) {
            unawaited(_finishObservedStopTerminal(observation));
          }
        });
    try {
      return await bounded(
        actual,
        within: _interactionRequestTimeout,
        onTimeout: LogEvents.apiHttpRequestTimedOut,
        fields: {
          'provider': LogValue.token('hermes'),
          'phase': LogValue.token('stop_run'),
        },
      );
      // log-hygiene: ignore requested reports the validated remote stop fact
      // log-hygiene: ignore bounded logs the deadline and unknown reports it
    } on TimeoutException {
      return HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: clientActionId,
      );
    }
  }

  /// Null means unavailable: nothing was sent. Never throws, so the caller's
  /// bound logs only its deadline.
  Future<_HermesLiveStopTarget?> _prepareLiveStop(
    HermesRichMessengerRepository repository,
    int conversationId,
  ) async {
    try {
      _ensureActive();
      final binding = await repository.loadConversationBinding(conversationId);
      final wireAddress = await _interactionConversationAddress(
        binding.gatewayId,
        binding.channelId,
      );
      if (_protocolDescriptor?.protocolVersion == 3 && wireAddress == null) {
        return null;
      }
      _ensureActive();
      return (binding: binding, wireAddress: wireAddress);
      // log-hygiene: ignore unavailable is returned by requestLiveStop
    } on Object {
      return null;
    }
  }

  Future<HermesLiveStopResult> _sendLiveStop(
    Future<HermesRelayStopRequested> Function() operation, {
    required String clientActionId,
    required void Function() observeTerminal,
  }) async {
    try {
      await operation();
      return HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: clientActionId,
      );
      // log-hygiene: ignore requested reports the validated remote stop fact
    } on HermesRelayRichResponseWithoutIdentity<HermesRelayStopRequested> {
      return HermesLiveStopResult(
        state: HermesLiveStopState.requested,
        clientActionId: clientActionId,
      );
      // log-hygiene: ignore the mapped stop action state reports this failure
    } on HermesRelayTransportException catch (error) {
      if (error.code == HermesRelayErrorCode.accountDeleting) {
        observeTerminal();
      } else if (error.statusCode == 401 || error.statusCode == 403) {
        _handleAuthorizationRejection(error);
      }
      return HermesLiveStopResult(
        state: error.code == HermesRelayErrorCode.hermesNotConnected
            ? HermesLiveStopState.disconnected
            : error.failure == HermesRelayTransportFailure.timedOut ||
                  error.failure ==
                      HermesRelayTransportFailure.networkUnavailable ||
                  error.code == HermesRelayErrorCode.stopOutcomeUnknown
            ? HermesLiveStopState.unknown
            : HermesLiveStopState.unavailable,
        clientActionId: clientActionId,
      );
      // log-hygiene: ignore unknown reports the indeterminate stop outcome
    } on Object {
      return HermesLiveStopResult(
        state: HermesLiveStopState.unknown,
        clientActionId: clientActionId,
      );
    }
  }

  Future<void> _finishObservedStopTerminal(
    _AccountDeletingObservation observation,
  ) async {
    final work = _trackOwnedWork(
      _finishAccountDeletingObservation(observation),
    );
    try {
      await work;
    } on Object catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: {
          'operation': LogValue.token('hermes_stop_terminal_cleanup'),
          'provider': LogValue.token('hermes'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  ({_HermesInteractionAdmission? admission, bool preparationNotStarted})
  _captureInteractionAdmission(
    String gatewayId,
    HermesRelayProtocolCapability capability,
  ) {
    try {
      _ensureActive();
      if (_authorizationRejected ||
          _accountTerminalObserved ||
          _accountAuthority.authorizationRejected ||
          _accountAuthority.terminal) {
        return (admission: null, preparationNotStarted: false);
      }
      final state = _gateways[gatewayId];
      final protocol = _protocolDescriptor;
      final profile = state?.capabilityProfile;
      final generation = state?.deviceGeneration;
      if (state == null ||
          state.retired ||
          protocol == null ||
          !protocol.supports(capability) ||
          (profile != null &&
              !profile.effectiveCapabilities(protocol).contains(capability))) {
        return (admission: null, preparationNotStarted: false);
      }
      if (profile == null ||
          generation == null ||
          !state.recoveryReady ||
          !state.optionalEnrichmentReady) {
        return (admission: null, preparationNotStarted: true);
      }
      return (
        admission: _HermesInteractionAdmission(
          state: state,
          gatewayId: gatewayId,
          deviceId: state.deviceId,
          deviceGeneration: generation,
          deviceLifecycleGeneration: state.deviceLifecycleGeneration,
          topologyRevision: state.topologyRevision,
          sessionTopologyRevision: _topologyRevision,
          capabilityRevision: profile.capabilityRevision,
          protocol: protocol,
        ),
        preparationNotStarted: false,
      );
      // log-hygiene: ignore null maps to the caller's unavailable action result
    } on Object {
      return (admission: null, preparationNotStarted: false);
    }
  }

  bool _interactionAdmissionIsCurrent(_HermesInteractionAdmission admission) {
    if (_disposed ||
        _authorizationRejected ||
        _accountTerminalObserved ||
        _accountAuthority.authorizationRejected ||
        _accountAuthority.terminal ||
        admission.state.retired ||
        !identical(_gateways[admission.gatewayId], admission.state) ||
        admission.state.deviceId != admission.deviceId ||
        admission.state.deviceGeneration != admission.deviceGeneration ||
        admission.state.deviceLifecycleGeneration !=
            admission.deviceLifecycleGeneration ||
        admission.state.topologyRevision != admission.topologyRevision ||
        _topologyRevision != admission.sessionTopologyRevision ||
        admission.state.capabilityProfile?.capabilityRevision !=
            admission.capabilityRevision ||
        !identical(_protocolDescriptor, admission.protocol)) {
      return false;
    }
    try {
      _identityGuard.requireOwnedAuthenticatedPartition();
      return true;
      // log-hygiene: ignore false reports the invalid admission to the caller
    } on SyncOwnershipException {
      return false;
    }
  }

  Future<T> _trackGatewayInteraction<T>(
    _HermesInteractionAdmission admission,
    Future<T> work,
  ) => _trackGatewayInteractionAction(admission, () => work);

  Future<T> _trackGatewayInteractionAction<T>(
    _HermesInteractionAdmission admission,
    Future<T> Function() action,
  ) async {
    final lifetime = Completer<void>();
    final trackedLifetime = lifetime.future;
    admission.state.ownedWork.add(trackedLifetime);
    _ownedWork.add(trackedLifetime);
    try {
      return await action();
    } finally {
      lifetime.complete();
      admission.state.ownedWork.remove(trackedLifetime);
      _ownedWork.remove(trackedLifetime);
    }
  }

  bool _promptAcceptancePublicationIsAllowed(
    HermesPromptAnswerAttempt attempt,
    HermesRelayPromptAnswerAccepted accepted, {
    bool admittedContinuation = false,
  }) {
    if ((!admittedContinuation && _disposed) ||
        _authorizationRejected ||
        _accountTerminalObserved ||
        _accountAuthority.authorizationRejected ||
        _accountAuthority.terminal ||
        accepted.gatewayId != attempt.target.gatewayId ||
        (accepted.conversationId ?? accepted.channelId) !=
            attempt.target.channelId ||
        accepted.promptMessageId != attempt.target.promptMessageId ||
        accepted.promptId != attempt.target.prompt.promptId ||
        accepted.answerId != attempt.answerId ||
        accepted.optionId != attempt.optionId) {
      return false;
    }
    try {
      _identityGuard.requireOwnedAuthenticatedPartition();
      return true;
      // log-hygiene: ignore false preserves the remote fact without successor persistence
    } on SyncOwnershipException {
      return false;
    }
  }

  Future<void> _publishPromptAcceptanceIfOwned(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    HermesRelayPromptAnswerAccepted accepted, {
    bool admittedContinuation = false,
  }) async {
    if (!_promptAcceptancePublicationIsAllowed(
      attempt,
      accepted,
      admittedContinuation: admittedContinuation,
    )) {
      return;
    }
    await repository.finishPromptAnswerAttempt(
      attempt,
      HermesPromptAnswerOutcome.accepted(
        eventId: accepted.eventId,
        sequence: accepted.sequence,
      ),
    );
  }

  Future<void> _publishKnownPromptAcceptance(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    HermesRelayPromptAnswerAccepted accepted,
    _HermesInteractionAdmission admission,
  ) async {
    final actual = _trackGatewayInteractionAction(admission, () async {
      final published = await _tryPublishKnownPromptAcceptance(
        repository,
        attempt,
        accepted,
        operation: 'hermes_prompt_acceptance_publish',
      );
      if (published ||
          !_promptAcceptancePublicationIsAllowed(
            attempt,
            accepted,
            admittedContinuation: true,
          )) {
        return;
      }
      await _tryPublishKnownPromptAcceptance(
        repository,
        attempt,
        accepted,
        operation: 'hermes_prompt_acceptance_reconcile',
        admittedContinuation: true,
      );
    });
    await boundedOr<bool>(
      actual.then((_) => true),
      fallback: false,
      within: _interactionRequestTimeout,
      onFailure: LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('hermes_prompt_acceptance_wait'),
        'provider': LogValue.token('hermes'),
      },
    );
  }

  Future<bool> _tryPublishKnownPromptAcceptance(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    HermesRelayPromptAnswerAccepted accepted, {
    required String operation,
    bool admittedContinuation = false,
  }) async {
    if (!_promptAcceptancePublicationIsAllowed(
      attempt,
      accepted,
      admittedContinuation: admittedContinuation,
    )) {
      return true;
    }
    try {
      await _publishPromptAcceptanceIfOwned(
        repository,
        attempt,
        accepted,
        admittedContinuation: admittedContinuation,
      );
      return true;
    } on Object catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: {
          'operation': LogValue.token(operation),
          'provider': LogValue.token('hermes'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      return false;
    }
  }

  Future<void> _finishPromptUnknownIfCurrent(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    _HermesInteractionAdmission admission,
  ) async {
    if (!_interactionAdmissionIsCurrent(admission)) return;
    await repository.finishPromptAnswerAttempt(
      attempt,
      const HermesPromptAnswerOutcome.unknown(),
    );
  }

  Future<void> _finishPromptNoSendIfOwned(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
  ) async {
    try {
      _identityGuard.requireOwnedAuthenticatedPartition();
      // log-hygiene: ignore the caller returns unavailable and retains the durable attempt
    } on SyncOwnershipException {
      return;
    }
    try {
      await repository.finishPromptAnswerAttempt(
        attempt,
        const HermesPromptAnswerOutcome.notSent(),
      );
    } on Object catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: {
          'operation': LogValue.token('hermes_prompt_no_send_publish'),
          'provider': LogValue.token('hermes'),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  void _requestPromptRecoveryIfCurrent(_HermesInteractionAdmission admission) {
    if (!_interactionAdmissionIsCurrent(admission)) return;
    admission.state.lastSignalWork = _nudge(admission.state);
  }

  void _requestPromptTopologyRecoveryIfOwned(
    _HermesInteractionAdmission admission,
  ) {
    try {
      _identityGuard.requireOwnedAuthenticatedPartition();
      // log-hygiene: ignore the mapped action result reports stale topology
    } on SyncOwnershipException {
      return;
    }
    _topologyRerun = true;
    _requestFreshTopologyPass();
  }

  Future<T> _boundedRelayInteraction<T>(
    Future<T> operation, {
    required String phase,
    required _HermesInteractionAdmission admission,
    Future<void> Function(_HermesInteractionCompletion<T> completion)?
    onLateCompletion,
  }) async {
    final completion = operation.then<_HermesInteractionCompletion<T>>(
      _HermesInteractionValue<T>.new,
      onError: (Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          error is TimeoutException
              ? LogEvents.syncHermesSessionTimedOut
              : LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_relay_interactions',
            operation: 'bounded_relay_interaction',
            category: 'sync',
          ),
        );
        return _HermesInteractionError<T>(error, stackTrace);
      },
    );
    late final _HermesInteractionCompletion<T> result;
    try {
      result = await bounded(
        completion,
        within: _interactionRequestTimeout,
        onTimeout: LogEvents.apiHttpRequestTimedOut,
        fields: {
          'provider': LogValue.token('hermes'),
          'phase': LogValue.token(phase),
        },
      );
    } on TimeoutException {
      unawaited(
        _trackGatewayInteraction(
          admission,
          _bestEffort(() async {
            final late = await completion;
            if (onLateCompletion != null) await onLateCompletion(late);
          }),
        ),
      );
      rethrow;
    }
    return switch (result) {
      _HermesInteractionValue<T>(:final value) => value,
      _HermesInteractionError<T>(:final error, :final stackTrace) =>
        Error.throwWithStackTrace(error, stackTrace),
    };
  }

  Future<void> _settleLatePromptAnswer(
    HermesInteractiveMessengerRepository repository,
    HermesPromptAnswerAttempt attempt,
    _HermesInteractionAdmission admission,
    _HermesInteractionCompletion<HermesRelayPromptAnswerAccepted> completion,
  ) => switch (completion) {
    _HermesInteractionValue(:final value) => _publishKnownPromptAcceptance(
      repository,
      attempt,
      value,
      admission,
    ),
    _HermesInteractionError(:final error)
        when error
            is HermesRelayRichResponseWithoutIdentity<
              HermesRelayPromptAnswerAccepted
            > =>
      _publishKnownPromptAcceptance(
        repository,
        attempt,
        error.result,
        admission,
      ),
    _ => Future<void>.value(),
  };
}

final class _HermesInteractionAdmission {
  const _HermesInteractionAdmission({
    required this.state,
    required this.gatewayId,
    required this.deviceId,
    required this.deviceGeneration,
    required this.deviceLifecycleGeneration,
    required this.topologyRevision,
    required this.sessionTopologyRevision,
    required this.capabilityRevision,
    required this.protocol,
  });

  final GatewaySession state;
  final String gatewayId;
  final String deviceId;
  final String deviceGeneration;
  final int deviceLifecycleGeneration;
  final int topologyRevision;
  final int sessionTopologyRevision;
  final int capabilityRevision;
  final HermesRelayProtocolDescriptor protocol;
}

sealed class _HermesInteractionCompletion<T> {
  const _HermesInteractionCompletion();
}

final class _HermesInteractionValue<T> extends _HermesInteractionCompletion<T> {
  const _HermesInteractionValue(this.value);

  final T value;
}

final class _HermesInteractionError<T> extends _HermesInteractionCompletion<T> {
  const _HermesInteractionError(this.error, this.stackTrace);

  final Object error;
  final StackTrace stackTrace;
}
