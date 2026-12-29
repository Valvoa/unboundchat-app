// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

extension _HermesRelayRecovery on HermesRelaySession {
  void _scheduleRetry(GatewaySession state, {Object? failure}) {
    if (_disposed ||
        state.retired ||
        !state.recoveryReady ||
        state.retryTimer?.isActive == true) {
      return;
    }
    // An outage or throttling keeps lengthening the catch-up retry instead of
    // holding the schedule's tail forever; Retry-After is a floor.
    final delay = hermesRelayBackoffDelay(
      schedule: _reconnectDelays,
      attempt: state.retryAttempt++,
      extended:
          state.mediaDebtPending ||
          failure != null &&
              classifyHermesRelayFailure(failure) !=
                  HermesRelayFailureClass.other,
      cap: _unreachableReconnectCap,
      retryAfter: failure is HermesRelayTransportException
          ? failure.retryAfter
          : null,
    );
    if (state.mediaDebtPending) {
      AppLogger.instance.event(
        LogEvents.syncHermesSessionDegraded,
        fields: {
          'operation': LogValue.token('media_debt_retry'),
          'reason': LogValue.token('media_unsettled'),
          'delayMs': LogValue.elapsed(delay),
          'attempt': LogValue.count(state.retryAttempt),
        },
      );
    }
    state.retryTimer = Timer(delay, () {
      state.retryTimer = null;
      state.lastSignalWork = _nudge(state);
    });
  }

  bool get _usesProtocolV2 => (_protocolDescriptor?.protocolVersion ?? 0) >= 2;

  Future<bool> _negotiateRelayProtocol() async {
    _recoveryRepository = _repository is HermesRecoveryRepository
        ? _repository as HermesRecoveryRepository
        : null;
    if (_relay is! HermesRelayVersionedTransport) return true;
    final relay = _relay as HermesRelayVersionedTransport;
    try {
      final descriptor = await relay.discoverProtocol(
        maximumVersion: 3,
        acceptedCapabilities: _acceptedCapabilities,
      );
      if (_disposed) return false;
      _verifyIdentity();
      if (descriptor.protocolVersion >= 2 &&
          !descriptor.capabilities.containsAll(
            hermesRelayRequiredBaseCapabilities,
          )) {
        throw const HermesRelayWireException(
          HermesRelayWireFailure.invalidShape,
        );
      }
      if (descriptor.protocolVersion >= 2 &&
          _repository is! HermesRecoveryRepository) {
        throw StateError('Hermes v2 recovery repository is unavailable');
      }
      if (descriptor.protocolVersion == 3 &&
          (_repository is! HermesConversationRepository ||
              _relay is! HermesRelayConversationTransport)) {
        throw StateError('Hermes v3 conversation storage is unavailable');
      }
      _versionedRelay = relay;
      _protocolDescriptor = descriptor;
      AppLogger.instance.event(
        LogEvents.syncHermesMediaModeObserved,
        fields: {
          'phase': LogValue.token('negotiated'),
          'protocolVersion': LogValue.count(descriptor.protocolVersion),
          'vaultAvailable': LogValue.flag(_mediaVault != null),
          'enabled': LogValue.flag(
            _mediaVault != null &&
                descriptor.supports(HermesRelayProtocolCapability.privateMedia),
          ),
        },
      );
      return true;
    } on HermesRelayTransportException catch (error) {
      if (_isAccountDeleting(error)) {
        await _retireAccountDeletingGateways();
        return false;
      }
      if (_handleAuthorizationRejection(error)) return false;
      rethrow;
    }
  }

  Future<PreparedGateway?> _registerGatewayForTopology({
    required GatewaySession state,
    required HermesGatewayRecoverySnapshot? stored,
    required int topologyRevision,
  }) {
    return state.serial.run(() async {
      if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return null;
      final registration = await _registerRecipientLocked(
        state,
        stored: stored,
        topologyRevision: topologyRevision,
      );
      if (registration == null) return null;
      return PreparedGateway(
        state: state,
        recovery: registration.recovery,
        optionalFailure: registration.optionalFailure,
      );
    });
  }

  Future<_RecipientRegistration?> _registerRecipientLocked(
    GatewaySession state, {
    required HermesGatewayRecoverySnapshot? stored,
    required int topologyRevision,
  }) async {
    if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return null;
    if (_usesProtocolV2) {
      final relay = _versionedRelay!;
      final protocol = _protocolDescriptor!;
      final repository = _recoveryRepository!;
      _verifyIdentity();
      final device = await relay.registerDeviceV2(
        state.gatewayId,
        state.deviceId,
        protocol: protocol,
      );
      if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return null;
      _requireExactRegisteredRecipient(device.deviceId, state.deviceId);
      final adopted = await _adoptRecipientIfCurrent(
        state,
        topologyRevision: topologyRevision,
        repository: repository,
        adoption: HermesRecipientAdoption(
          gatewayId: state.gatewayId,
          registeredRecipientId: state.deviceId,
          registeredDeviceGeneration: device.deviceGeneration,
          protocol: HermesRecipientProtocol.version2,
          expectedStoredEpoch: _storedEpoch(stored),
        ),
      );
      if (adopted == null ||
          !_externalGatewayWorkIsCurrent(state, topologyRevision)) {
        return null;
      }
      _applyRegisteredLifecycle(
        state,
        createdAt: device.createdAt,
        deviceGeneration: device.deviceGeneration,
      );
      Object? optionalFailure;
      try {
        final profile = await _synchronizeCapabilityProfile(
          state,
          topologyRevision: topologyRevision,
          deviceGeneration: device.deviceGeneration,
          protocol: protocol,
        );
        if (profile == null &&
            protocol.capabilities.any(
              hermesRelayOptionalCapabilities.contains,
            )) {
          return null;
        }
        state.capabilityProfile = profile;
        state.optionalEnrichmentReady = true;
        AppLogger.instance.event(
          LogEvents.syncHermesMediaModeObserved,
          fields: {
            'phase': LogValue.token('profile'),
            'protocolVersion': LogValue.count(protocol.protocolVersion),
            'enabled': LogValue.flag(
              _mediaVault != null &&
                  profile
                          ?.effectiveCapabilities(protocol)
                          .contains(
                            HermesRelayProtocolCapability.privateMedia,
                          ) ==
                      true,
            ),
            'capabilityRevision': LogValue.count(
              profile?.capabilityRevision ?? 0,
            ),
          },
        );
        // log-hygiene: ignore ownership loss triggers session cleanup without publishing the rich profile
      } on HermesRelayRichResponseWithoutIdentity {
        unawaited(_requestCleanup());
        return null;
        // log-hygiene: ignore stale gateway work is discarded by the topology ownership fence
      } on _HermesCapabilitySynchronizationAbandoned {
        return null;
      } on Object catch (error) {
        if (!_isOptionalEnrichmentFailure(error)) rethrow;
        AppLogger.instance.event(
          LogEvents.syncHermesSessionDegraded,
          fields: asyncFailureFields(
            error,
            source: 'hermes_relay_recovery',
            operation: 'capability_profile',
            category: 'sync',
            lifecycleState: _lifecycleState,
          ),
        );
        state.capabilityProfile = null;
        state.optionalEnrichmentReady = false;
        optionalFailure = error;
      }
      return _RecipientRegistration(
        recovery: adopted,
        optionalFailure: optionalFailure,
      );
    }

    _verifyIdentity();
    final device = await _relay.registerDevice(state.gatewayId, state.deviceId);
    if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return null;
    _requireExactRegisteredRecipient(device.deviceId, state.deviceId);
    HermesGatewayRecoverySnapshot? adopted = stored;
    final repository = _recoveryRepository;
    if (repository != null) {
      adopted = await _adoptRecipientIfCurrent(
        state,
        topologyRevision: topologyRevision,
        repository: repository,
        adoption: HermesRecipientAdoption(
          gatewayId: state.gatewayId,
          registeredRecipientId: state.deviceId,
          registeredDeviceGeneration: null,
          protocol: HermesRecipientProtocol.legacyV1,
          expectedStoredEpoch: _storedEpoch(stored),
        ),
      );
      if (adopted == null ||
          !_externalGatewayWorkIsCurrent(state, topologyRevision)) {
        return null;
      }
    }
    _applyRegisteredLifecycle(
      state,
      createdAt: device.createdAt,
      deviceGeneration: null,
    );
    state.capabilityProfile = null;
    state.optionalEnrichmentReady = true;
    return _RecipientRegistration(recovery: adopted);
  }

  Future<HermesRelayCapabilityProfile?> _synchronizeCapabilityProfile(
    GatewaySession state, {
    required int topologyRevision,
    required String deviceGeneration,
    required HermesRelayProtocolDescriptor protocol,
  }) async {
    final requested = [
      ...hermesDesiredOptionalCapabilities(protocol),
      if (_mediaVault != null &&
          _acceptedCapabilities.contains(
            HermesRelayProtocolCapability.privateMedia,
          ) &&
          protocol.supports(HermesRelayProtocolCapability.privateMedia))
        HermesRelayProtocolCapability.privateMedia,
    ]..sort((a, b) => a.wireName.compareTo(b.wireName));
    if (requested.isEmpty &&
        !state.refreshCapabilityProfile &&
        protocol.protocolVersion != 3) {
      return null;
    }
    final transport = _relay;
    if (transport is! HermesRelayRichTransport) {
      throw StateError('Hermes rich relay transport is unavailable');
    }
    final richTransport = transport as HermesRelayRichTransport;

    Future<HermesRelayCapabilityProfile> read() async {
      final profile = await richTransport.getCapabilityProfile(
        gatewayId: state.gatewayId,
        deviceId: state.deviceId,
        deviceGeneration: deviceGeneration,
        protocol: protocol,
      );
      if (!_externalGatewayWorkIsCurrent(state, topologyRevision) ||
          state.deviceGeneration != deviceGeneration) {
        throw const _HermesCapabilitySynchronizationAbandoned();
      }
      return profile;
    }

    Future<HermesRelayCapabilityProfileUpdate> write(
      HermesRelayCapabilityProfile profile,
    ) async {
      final update = await richTransport.putCapabilityProfile(
        gatewayId: state.gatewayId,
        mutation: HermesRelayCapabilityProfileMutation(
          currentProfile: profile,
          capabilities: requested,
        ),
        protocol: protocol,
      );
      if (!_externalGatewayWorkIsCurrent(state, topologyRevision) ||
          state.deviceGeneration != deviceGeneration) {
        throw const _HermesCapabilitySynchronizationAbandoned();
      }
      return update;
    }

    final initial = await read();
    state.refreshCapabilityProfile = false;
    if (requested.isEmpty) return initial;
    try {
      return (await write(initial)).profile;
    } on HermesRelayTransportException catch (error) {
      if (error.code != HermesRelayErrorCode.staleCapabilityProfile) rethrow;
    }
    final refreshed = await read();
    return (await write(refreshed)).profile;
  }

  bool _isOptionalEnrichmentFailure(Object error) {
    if (error is SyncOwnershipException) return false;
    if (error is HermesRelayTransportException) {
      return !_isAccountDeleting(error) &&
          error.statusCode != 401 &&
          error.statusCode != 403;
    }
    return true;
  }

  Future<HermesGatewayRecoverySnapshot?> _adoptRecipientIfCurrent(
    GatewaySession state, {
    required int topologyRevision,
    required HermesRecoveryRepository repository,
    required HermesRecipientAdoption adoption,
  }) {
    return _queueTopologyMutation(() async {
      if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return null;
      _verifyIdentity();
      late final HermesGatewayRecoverySnapshot adopted;
      try {
        adopted = await repository.adoptRecipient(adoption);
      } on HermesMessengerException catch (error) {
        if (error.reason == HermesMessengerFailure.gatewayEpochMismatch) {
          return null;
        }
        rethrow;
      }
      if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return null;
      _verifyIdentity();
      return adopted;
    });
  }

  HermesStoredRecipientEpoch? _storedEpoch(
    HermesGatewayRecoverySnapshot? snapshot,
  ) => snapshot == null
      ? null
      : HermesStoredRecipientEpoch(
          recipientId: snapshot.recipientId,
          deviceGeneration: snapshot.deviceGeneration,
        );

  void _requireExactRegisteredRecipient(String actual, String expected) {
    if (actual != expected || !_isUuid(actual)) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
  }

  bool _externalGatewayWorkIsCurrent(
    GatewaySession state,
    int topologyRevision,
  ) {
    if (_disposed ||
        state.retired ||
        topologyRevision != _topologyRevision ||
        _unavailableGatewayIds.contains(state.gatewayId)) {
      return false;
    }
    _verifyIdentity();
    return true;
  }

  void _applyRegisteredLifecycle(
    GatewaySession state, {
    required int createdAt,
    required String? deviceGeneration,
  }) {
    final changed = _usesProtocolV2
        ? state.deviceGeneration != deviceGeneration
        : state.deviceCreatedAt != createdAt;
    state.deviceCreatedAt = createdAt;
    state.deviceGeneration = deviceGeneration;
    if (!changed) {
      _pushRegistrar.notifyRegistration(state);
      return;
    }
    state.capabilityProfile = null;
    state.optionalEnrichmentReady = !_usesProtocolV2;
    state.deviceLifecycleGeneration++;
    if (_pushRegistrar.revision > 0) {
      final unappliedRevision = _pushRegistrar.revision - 1;
      if (state.appliedPushRevision > unappliedRevision) {
        state.appliedPushRevision = unappliedRevision;
      }
    }
  }

  Future<void> _synchronizeGateway(GatewaySession state) async {
    final result = await state.serial.run(() async {
      if (_disposed || state.retired || !state.recoveryReady) {
        return GatewayRecoveryResult.blocked;
      }
      try {
        final recovered = await _recoverGatewayLocked(state);
        if (recovered == GatewayRecoveryResult.readyAndReopen) {
          return _openGatewayLocked(state, replaceCurrent: true);
        }
        if (recovered != GatewayRecoveryResult.ready) {
          await _pauseGatewayLocked(state, reason: 'catch_up_blocked');
        }
        return recovered;
      } on Object {
        await _pauseGatewayLocked(state, reason: 'catch_up_failed');
        rethrow;
      }
    });
    if (result == GatewayRecoveryResult.ready) {
      await _recoverPromptAnswersAfterCatchUp(state);
      state.lastPushWork = _pushRegistrar.nudge(state);
      unawaited(_nudgeOutbox());
    }
    await _finishGatewayRecoveryResult(state, result);
  }

  // The narrowest honest catch-up window: exactly the passes that request
  // event pages from the relay and persist them. Registration, capability
  // negotiation, push and outbox work are not backlog, and a routine nudge
  // that finds an empty page passes through in milliseconds — short enough
  // for the presentation debounce to swallow it.
  Future<GatewayRecoveryResult> _recoverGatewayLocked(
    GatewaySession state,
  ) async {
    final recoveryStartedAt = _now();
    _publishCatchingUp(state.gatewayId, catchingUp: true);
    try {
      var reopen = false;
      for (var restart = 0; restart < 3; restart++) {
        final result = _usesProtocolV2
            ? await _recoverV2PassLocked(state)
            : await _recoverLegacyPassLocked(state);
        if (result == GatewayRecoveryResult.restartAndReopen) {
          reopen = true;
          continue;
        }
        if (result == GatewayRecoveryResult.restart) continue;
        if (result == GatewayRecoveryResult.ready && reopen) {
          return GatewayRecoveryResult.readyAndReopen;
        }
        return result;
      }
      return GatewayRecoveryResult.blocked;
    } finally {
      state.mediaSendIsCurrent = null;
      state.catchUpDuration = _now().difference(recoveryStartedAt);
      _publishCatchingUp(state.gatewayId, catchingUp: false);
    }
  }

  Future<GatewayRecoveryResult> _recoverLegacyPassLocked(
    GatewaySession state,
  ) async {
    var snapshot = await _snapshot(state.gatewayId);
    if (!_gatewayPersistenceIsCurrent(state)) {
      return GatewayRecoveryResult.blocked;
    }
    if (snapshot.receiveCursor > snapshot.acknowledgedCursor) {
      await _relay.acknowledge(
        gatewayId: state.gatewayId,
        deviceId: state.deviceId,
        throughCursor: snapshot.receiveCursor,
      );
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      await _repository.advanceAcknowledgedCursor(
        gatewayId: state.gatewayId,
        cursor: snapshot.receiveCursor,
      );
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
    }
    while (_gatewayPersistenceIsCurrent(state)) {
      snapshot = await _snapshot(state.gatewayId);
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      final page = await _relay.pageEvents(
        gatewayId: state.gatewayId,
        deviceId: state.deviceId,
        afterCursor: snapshot.receiveCursor,
      );
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      if (page.events.isEmpty) return GatewayRecoveryResult.ready;
      try {
        await _repository.applyRemoteEventBatch(
          gatewayId: state.gatewayId,
          nextCursor: page.nextCursor,
          events: page.events.map((event) => event.toRemoteEvent()).toList(),
        );
      } on HermesMessengerException catch (error) {
        if (error.reason == HermesMessengerFailure.channelNotFound) {
          return _channelMismatchResult(state, snapshot.receiveCursor);
        }
        rethrow;
      }
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      await _relay.acknowledge(
        gatewayId: state.gatewayId,
        deviceId: state.deviceId,
        throughCursor: page.nextCursor,
      );
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      await _repository.advanceAcknowledgedCursor(
        gatewayId: state.gatewayId,
        cursor: page.nextCursor,
      );
    }
    return GatewayRecoveryResult.blocked;
  }

  Future<GatewayRecoveryResult> _recoverV2PassLocked(
    GatewaySession state,
  ) async {
    final repository = _recoveryRepository!;
    final loaded = await repository.loadGatewayRecovery(state.gatewayId);
    if (!_gatewayPersistenceIsCurrent(state) ||
        loaded == null ||
        loaded.recipientId != state.deviceId ||
        loaded.deviceGeneration != state.deviceGeneration ||
        !loaded.isReady) {
      return GatewayRecoveryResult.blocked;
    }
    var snapshot = loaded;
    state.mediaDebtPending = false;

    final pending = snapshot.pendingAckCursor;
    if (pending != null) {
      try {
        final acknowledged = await _acknowledgeV2Exact(
          state,
          snapshot,
          pending,
        );
        if (acknowledged == null) return _staleRecoveryResult(state);
        snapshot = acknowledged;
      } on HermesRelayTransportException catch (error) {
        if (_isAckProofRejection(error)) {
          return _continueRecoveryWithGatewayPausedLocked(
            state,
            () => _repairV2AcknowledgementLocked(state, snapshot),
          );
        }
        if (_isGenerationMismatch(error) || _isCursorAhead(error)) {
          return _continueRecoveryWithGatewayPausedLocked(
            state,
            () => _renewAfterV2CursorFailureLocked(
              state,
              snapshot,
              cursorAhead: _isCursorAhead(error),
            ),
          );
        }
        rethrow;
      }
    }

    while (_gatewayPersistenceIsCurrent(state)) {
      late final HermesRelayEventPageV2 page;
      final requestedAt = _now();
      try {
        page = await _pageEventsV2(
          state,
          deviceGeneration: snapshot.deviceGeneration!,
          afterCursor: snapshot.receiveCursor,
        );
      } on HermesRelayTransportException catch (error) {
        if (_isGenerationMismatch(error) || _isCursorAhead(error)) {
          return _continueRecoveryWithGatewayPausedLocked(
            state,
            () => _renewAfterV2CursorFailureLocked(
              state,
              snapshot,
              cursorAhead: _isCursorAhead(error),
            ),
          );
        }
        rethrow;
      }
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      _requireExactV2PageGeneration(page, snapshot.deviceGeneration!);
      if (page is HermesRelayEmptyPageV2) {
        state.mediaDebtEpoch = null;
        state.mediaDebtProjectionCursor = null;
        state.retryTimer?.cancel();
        state.retryTimer = null;
        return snapshot.pendingAckCursor == null
            ? GatewayRecoveryResult.ready
            : _blockMissingAckProof(state, snapshot);
      }
      try {
        if (page is HermesRelayEventsPageV2) {
          final blockedChannels = <String>{};
          final safe = await _prepareMediaEventPrefix(
            state,
            snapshot,
            page,
            blockedChannels: blockedChannels,
            requestedAt: requestedAt,
          );
          if (!_gatewayPersistenceIsCurrent(state)) {
            return GatewayRecoveryResult.blocked;
          }
          if (safe.isEmpty) {
            // Media debt retains the exact global cursor. Independent channel
            // projections and sends remain available while that debt retries.
            await _projectPastMediaDebt(
              state,
              snapshot,
              page.events.last.sequence,
              blockedChannels,
            );
            _scheduleRetry(state);
            return GatewayRecoveryResult.ready;
          }
          final safeCursor = safe.last.sequence;
          final partial = safe.length != page.events.length;
          snapshot = await repository.persistNormalRealPage(
            HermesRecoveryRealPage(
              fence: snapshot.fence,
              requestedAfterCursor: snapshot.receiveCursor,
              nextCursor: safeCursor,
              events: safe,
            ),
          );
          if (!_gatewayPersistenceIsCurrent(state)) {
            return GatewayRecoveryResult.blocked;
          }
          _endTypingForAnswers(state, safe, requestedAt: requestedAt);
          try {
            final acknowledged = await _acknowledgeV2Exact(
              state,
              snapshot,
              safeCursor,
            );
            if (acknowledged == null) return _staleRecoveryResult(state);
            snapshot = acknowledged;
          } on HermesRelayTransportException catch (error) {
            if (_isAckProofRejection(error)) {
              return _continueRecoveryWithGatewayPausedLocked(
                state,
                () => _repairV2AcknowledgementLocked(state, snapshot),
              );
            }
            if (_isGenerationMismatch(error)) {
              return _continueRecoveryWithGatewayPausedLocked(
                state,
                () => _renewAfterV2CursorFailureLocked(
                  state,
                  snapshot,
                  cursorAhead: false,
                ),
              );
            }
            rethrow;
          }
          if (partial) {
            await _projectPastMediaDebt(
              state,
              snapshot,
              page.events.last.sequence,
              blockedChannels,
            );
            _scheduleRetry(state);
            return GatewayRecoveryResult.ready;
          }
        } else {
          final gap = (page as HermesRelayGapPageV2).gap;
          snapshot = await repository.persistNormalGap(
            HermesRecoveryGapPage(
              fence: snapshot.fence,
              fromExclusive: gap.fromExclusive,
              throughCursor: gap.throughCursor,
              missed: gap.missed,
            ),
          );
        }
      } on HermesMessengerException catch (error) {
        if (error.reason == HermesMessengerFailure.channelNotFound) {
          return _channelMismatchResult(state, snapshot.receiveCursor);
        }
        if (error.reason == HermesMessengerFailure.gatewayEpochMismatch) {
          return _staleRecoveryResult(state);
        }
        rethrow;
      }
    }
    return GatewayRecoveryResult.blocked;
  }

  /// Ends the typing row of each chat that an agent message or edit in
  /// [events] answered, once those events are saved and shown.
  ///
  /// The person's own messages never end it. A later keep-alive shows the
  /// row again. The scheduler skips answers that already ended a row and
  /// statuses that arrived after [requestedAt], the page request. Only normal
  /// pages call this: a repair page replays answers already shown.
  void _endTypingForAnswers(
    GatewaySession state,
    Iterable<HermesRemoteEvent> events, {
    required DateTime requestedAt,
  }) {
    final answered = <String, int>{};
    for (final event in events) {
      if (event.direction != HermesMessageDirection.inbound) continue;
      // The key the chat's status lease watches.
      final channelId =
          event.conversation?.address.remoteConversationId ?? event.channelId;
      final newest = answered[channelId];
      if (newest == null || event.sequence > newest) {
        answered[channelId] = event.sequence;
      }
    }
    for (final MapEntry(key: channelId, value: sequence) in answered.entries) {
      if (!_topology.claimAnswerClear(
        state,
        channelId,
        sequence,
        requestedAt,
      )) {
        continue;
      }
      final clear = HermesTransientStatusClear(
        gatewayId: state.gatewayId,
        channelId: channelId,
      );
      _transientStatusSink?.accept(clear);
      _recordTransientAccepted(state, clear, answer: true);
    }
  }

  /// Ends typing for the agent text that a projection showed in other chats
  /// while a file is held. Mirrors that projection: a chat stays held from its
  /// first unsaved file on.
  void _endTypingForShown(
    GatewaySession state,
    List<HermesRemoteEvent> ready,
    Set<String> blocked,
    DateTime? requestedAt,
  ) {
    if (requestedAt == null || !_gatewayPersistenceIsCurrent(state)) return;
    final held = {...blocked};
    final shown = <HermesRemoteEvent>[];
    for (final event in ready) {
      if (held.contains(event.channelId)) continue;
      if (event.media != null && event.mediaReceipt == null) {
        held.add(event.channelId);
        continue;
      }
      shown.add(event);
    }
    _endTypingForAnswers(state, shown, requestedAt: requestedAt);
  }

  Future<void> _projectPastMediaDebt(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
    int afterCursor,
    Set<String> blockedChannels,
  ) async {
    state.mediaDebtPending = true;
    final fence = snapshot.fence;
    final epoch = (
      state.topologyRevision,
      state.deviceLifecycleGeneration,
      state.capabilityProfile?.capabilityRevision,
      fence.gatewayId,
      fence.recipientId,
      fence.deviceGeneration,
      fence.receiveCursor,
      fence.acknowledgedCursor,
      fence.pendingAckCursor,
      fence.recoveryState,
      fence.restoredAwaitingRecipient,
    );
    if (state.mediaDebtEpoch != epoch ||
        state.mediaDebtBlockedChannels.length != blockedChannels.length ||
        !state.mediaDebtBlockedChannels.containsAll(blockedChannels)) {
      state.mediaDebtEpoch = epoch;
      state.mediaDebtProjectionCursor = null;
      state.mediaDebtBlockedChannels = Set.of(blockedChannels);
    }
    final projected = state.mediaDebtProjectionCursor;
    if (projected != null && projected > afterCursor) afterCursor = projected;
    // Cache only text-only projection progress in this exact recovery epoch.
    // A later media page must be retried even while earlier debt stays blocked.
    // Neither this frontier nor gap traversal supplies receive or ACK proof.
    var canCache = true;
    for (
      var pages = 0;
      pages < 40 && _gatewayPersistenceIsCurrent(state);
      pages++
    ) {
      final requestedAt = _now();
      final page = await _pageEventsV2(
        state,
        deviceGeneration: snapshot.deviceGeneration!,
        afterCursor: afterCursor,
      );
      if (!_gatewayPersistenceIsCurrent(state)) return;
      _requireExactV2PageGeneration(page, snapshot.deviceGeneration!);
      if (page is HermesRelayEmptyPageV2) return;
      if (page is HermesRelayGapPageV2) {
        afterCursor = page.gap.throughCursor;
        if (canCache) state.mediaDebtProjectionCursor = afterCursor;
        continue;
      }
      final events = page as HermesRelayEventsPageV2;
      if (events.events.any((event) => event.toRemoteEvent().media != null)) {
        canCache = false;
      }
      await _prepareMediaEventPrefix(
        state,
        snapshot,
        events,
        blockedChannels: blockedChannels,
        requestedAt: requestedAt,
      );
      afterCursor = events.events.last.sequence;
      if (canCache && _gatewayPersistenceIsCurrent(state)) {
        state.mediaDebtProjectionCursor = afterCursor;
      }
    }
  }

  Future<GatewayRecoveryResult> _repairV2AcknowledgementLocked(
    GatewaySession state,
    HermesGatewayRecoverySnapshot initial,
  ) async {
    final repository = _recoveryRepository!;
    var snapshot = initial;
    var queryCursor = snapshot.acknowledgedCursor;
    int? lastRealCursor = snapshot.acknowledgedCursor;
    while (_gatewayPersistenceIsCurrent(state) &&
        snapshot.pendingAckCursor != null) {
      late final HermesRelayEventPageV2 page;
      try {
        page = await _pageEventsV2(
          state,
          deviceGeneration: snapshot.deviceGeneration!,
          afterCursor: queryCursor,
        );
      } on HermesRelayTransportException catch (error) {
        if (_isGenerationMismatch(error) || _isCursorAhead(error)) {
          return _continueRecoveryWithGatewayPausedLocked(
            state,
            () => _renewAfterV2CursorFailureLocked(
              state,
              snapshot,
              cursorAhead: _isCursorAhead(error),
            ),
          );
        }
        rethrow;
      }
      if (!_gatewayPersistenceIsCurrent(state)) {
        return GatewayRecoveryResult.blocked;
      }
      _requireExactV2PageGeneration(page, snapshot.deviceGeneration!);
      if (page is HermesRelayEmptyPageV2) {
        return _blockMissingAckProof(state, snapshot);
      }
      try {
        if (page is HermesRelayEventsPageV2) {
          final safe = await _prepareMediaEventPrefix(state, snapshot, page);
          if (safe.isEmpty || !_gatewayPersistenceIsCurrent(state)) {
            return GatewayRecoveryResult.blocked;
          }
          final safeCursor = safe.last.sequence;
          final partial = safe.length != page.events.length;
          final oldPending = snapshot.pendingAckCursor!;
          snapshot = await repository.persistRepairRealPage(
            HermesRecoveryRealPage(
              fence: snapshot.fence,
              requestedAfterCursor: queryCursor,
              nextCursor: safeCursor,
              events: safe,
            ),
          );
          queryCursor = safeCursor;
          lastRealCursor = safeCursor;
          if (safeCursor >= oldPending) {
            try {
              final acknowledged = await _acknowledgeV2Exact(
                state,
                snapshot,
                safeCursor,
              );
              if (acknowledged == null) return _staleRecoveryResult(state);
              snapshot = acknowledged;
            } on HermesRelayTransportException catch (error) {
              if (_isAckProofRejection(error)) {
                return _blockMissingAckProof(state, snapshot);
              }
              if (_isGenerationMismatch(error)) {
                return _continueRecoveryWithGatewayPausedLocked(
                  state,
                  () => _renewAfterV2CursorFailureLocked(
                    state,
                    snapshot,
                    cursorAhead: false,
                  ),
                );
              }
              rethrow;
            }
          }
          if (partial) return GatewayRecoveryResult.blocked;
        } else {
          final gap = (page as HermesRelayGapPageV2).gap;
          final oldPending = snapshot.pendingAckCursor!;
          snapshot = await repository.persistRepairGap(
            HermesRecoveryGapPage(
              fence: snapshot.fence,
              fromExclusive: gap.fromExclusive,
              throughCursor: gap.throughCursor,
              missed: gap.missed,
            ),
            lastRealCursor: lastRealCursor,
          );
          queryCursor = gap.throughCursor;
          final replacement = snapshot.pendingAckCursor;
          if (gap.fromExclusive < oldPending &&
              gap.throughCursor >= oldPending &&
              replacement != null &&
              replacement == lastRealCursor &&
              replacement > snapshot.acknowledgedCursor) {
            try {
              final acknowledged = await _acknowledgeV2Exact(
                state,
                snapshot,
                replacement,
              );
              if (acknowledged == null) return _staleRecoveryResult(state);
              snapshot = acknowledged;
            } on HermesRelayTransportException catch (error) {
              if (_isAckProofRejection(error)) {
                return _blockMissingAckProof(state, snapshot);
              }
              if (_isGenerationMismatch(error)) {
                return _continueRecoveryWithGatewayPausedLocked(
                  state,
                  () => _renewAfterV2CursorFailureLocked(
                    state,
                    snapshot,
                    cursorAhead: false,
                  ),
                );
              }
              rethrow;
            }
          }
        }
      } on HermesMessengerException catch (error) {
        if (error.reason == HermesMessengerFailure.channelNotFound) {
          return _channelMismatchResult(state, queryCursor);
        }
        if (error.reason == HermesMessengerFailure.gatewayEpochMismatch) {
          return _staleRecoveryResult(state);
        }
        rethrow;
      }
    }
    return snapshot.pendingAckCursor == null
        ? GatewayRecoveryResult.restart
        : GatewayRecoveryResult.blocked;
  }

  Future<HermesGatewayRecoverySnapshot?> _acknowledgeV2Exact(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
    int target,
  ) async {
    if (!_recoverySnapshotIsCurrent(state, snapshot)) return null;
    final mediaRepository = _repository;
    if (mediaRepository is HermesMediaTransferRepository) {
      final dispositions =
          await (mediaRepository as HermesMediaTransferRepository)
              .loadMediaAcknowledgements(snapshot.fence, target);
      if (dispositions.isNotEmpty) {
        return _acknowledgeMediaExact(state, snapshot, target, dispositions);
      }
    }
    final scope = _conversationScope(state);
    final transport = _relay;
    final response =
        scope != null && transport is HermesRelayConversationTransport
        ? await (transport as HermesRelayConversationTransport)
              .acknowledgeConversations(scope, target)
        : await _versionedRelay!.acknowledgeV2(
            gatewayId: state.gatewayId,
            deviceId: state.deviceId,
            deviceGeneration: snapshot.deviceGeneration!,
            throughCursor: target,
            protocol: _protocolDescriptor!,
          );
    if (!_gatewayPersistenceIsCurrent(state)) return null;
    if (response.deviceGeneration != snapshot.deviceGeneration ||
        response.throughCursor != target) {
      throw const HermesRelayWireException(
        HermesRelayWireFailure.invalidSequence,
      );
    }
    try {
      final confirmed = await _recoveryRepository!.confirmExactAcknowledgement(
        snapshot.fence,
        acknowledgedCursor: target,
      );
      if (!_gatewayPersistenceIsCurrent(state)) return null;
      return confirmed;
    } on HermesMessengerException catch (error) {
      if (error.reason == HermesMessengerFailure.gatewayEpochMismatch) {
        return null;
      }
      rethrow;
    }
  }

  Future<GatewayRecoveryResult> _renewAfterV2CursorFailureLocked(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot, {
    required bool cursorAhead,
  }) async {
    if (!_recoverySnapshotIsCurrent(state, snapshot)) {
      return GatewayRecoveryResult.blocked;
    }
    final registration = await _registerRecipientLocked(
      state,
      stored: snapshot,
      topologyRevision: state.topologyRevision,
    );
    if (registration == null) return GatewayRecoveryResult.blocked;
    final adopted = registration.recovery!;
    if (adopted.deviceGeneration != snapshot.deviceGeneration) {
      return GatewayRecoveryResult.restart;
    }
    if (!cursorAhead) return GatewayRecoveryResult.blocked;
    if (!adopted.isReady) return GatewayRecoveryResult.blocked;
    try {
      await _recoveryRepository!.blockRecovery(
        adopted.fence,
        state: HermesRecoveryState.cursorAhead,
      );
      return GatewayRecoveryResult.blocked;
    } on HermesMessengerException catch (error) {
      if (error.reason == HermesMessengerFailure.gatewayEpochMismatch) {
        return _staleRecoveryResult(state);
      }
      rethrow;
    }
  }

  Future<GatewayRecoveryResult> _blockMissingAckProof(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
  ) async {
    try {
      await _recoveryRepository!.blockRecovery(
        snapshot.fence,
        state: HermesRecoveryState.missingAckProof,
      );
      return GatewayRecoveryResult.blocked;
    } on HermesMessengerException catch (error) {
      if (error.reason == HermesMessengerFailure.gatewayEpochMismatch) {
        return _staleRecoveryResult(state);
      }
      rethrow;
    }
  }

  Future<GatewayRecoveryResult> _staleRecoveryResult(
    GatewaySession state,
  ) async {
    if (!_gatewayPersistenceIsCurrent(state)) {
      return GatewayRecoveryResult.blocked;
    }
    final current = await _recoveryRepository!.loadGatewayRecovery(
      state.gatewayId,
    );
    if (!_gatewayPersistenceIsCurrent(state) ||
        current == null ||
        current.recipientId != state.deviceId ||
        current.deviceGeneration != state.deviceGeneration ||
        !current.isReady) {
      return GatewayRecoveryResult.blocked;
    }
    return GatewayRecoveryResult.restart;
  }

  bool _gatewayPersistenceIsCurrent(GatewaySession state) {
    if (_disposed ||
        state.retired ||
        state.topologyRevision != _topologyRevision ||
        _unavailableGatewayIds.contains(state.gatewayId)) {
      return false;
    }
    _verifyIdentity();
    return true;
  }

  bool _recoverySnapshotIsCurrent(
    GatewaySession state,
    HermesGatewayRecoverySnapshot snapshot,
  ) =>
      _gatewayPersistenceIsCurrent(state) &&
      snapshot.gatewayId == state.gatewayId &&
      snapshot.recipientId == state.deviceId &&
      snapshot.deviceGeneration == state.deviceGeneration;

  Future<GatewayRecoveryResult> _continueRecoveryWithGatewayPausedLocked(
    GatewaySession state,
    Future<GatewayRecoveryResult> Function() continuation,
  ) async {
    await _pauseGatewayLocked(state, reason: 'recovery_continuation');
    if (!_gatewayPersistenceIsCurrent(state)) {
      return GatewayRecoveryResult.blocked;
    }
    final result = await continuation();
    return switch (result) {
      GatewayRecoveryResult.ready => GatewayRecoveryResult.readyAndReopen,
      GatewayRecoveryResult.restart => GatewayRecoveryResult.restartAndReopen,
      _ => result,
    };
  }

  void _requireExactV2PageGeneration(
    HermesRelayEventPageV2 page,
    String generation,
  ) {
    if (page.deviceGeneration != generation) {
      throw const HermesRelayWireException(HermesRelayWireFailure.invalidId);
    }
  }

  bool _isAckProofRejection(HermesRelayTransportException error) =>
      error.code == HermesRelayErrorCode.invalidAckCursor ||
      error.code == HermesRelayErrorCode.ackEventNotOwned;

  bool _isGenerationMismatch(HermesRelayTransportException error) =>
      error.code == HermesRelayErrorCode.deviceGenerationMismatch;

  bool _isCursorAhead(HermesRelayTransportException error) =>
      error.code == HermesRelayErrorCode.cursorAhead;

  GatewayRecoveryResult _channelMismatchResult(
    GatewaySession state,
    int cursor,
  ) {
    if (state.unresolvedTopologyCursor == cursor) {
      return GatewayRecoveryResult.blocked;
    }
    state.unresolvedTopologyCursor = cursor;
    return GatewayRecoveryResult.needsTopology;
  }

  Future<void> _finishGatewayRecoveryResult(
    GatewaySession state,
    GatewayRecoveryResult result,
  ) async {
    if (result == GatewayRecoveryResult.ready ||
        result == GatewayRecoveryResult.readyAndReopen ||
        _disposed ||
        state.retired) {
      return;
    }
    await state.serial.run(
      () => _pauseGatewayLocked(state, reason: 'recovery_unresolved'),
    );
    if (result == GatewayRecoveryResult.needsTopology) {
      _topologyRerun = true;
      _requestFreshTopologyPass();
    }
  }

  Future<void> _reconnect(GatewaySession state) async {
    final result = await state.serial.run(() async {
      var earlyAttachAttempted = false;
      try {
        if (_disposed || state.retired) return GatewayRecoveryResult.blocked;
        await _pauseGatewayLocked(state, reason: 'reconnect');
        if (_disposed || state.retired) return GatewayRecoveryResult.blocked;
        final stored = _recoveryRepository == null
            ? null
            : await _recoveryRepository!.loadGatewayRecovery(state.gatewayId);
        if (!_externalGatewayWorkIsCurrent(state, state.topologyRevision)) {
          return GatewayRecoveryResult.blocked;
        }
        final registration = await _registerRecipientLocked(
          state,
          stored: stored,
          topologyRevision: state.topologyRevision,
        );
        if (registration == null) return GatewayRecoveryResult.blocked;
        if (registration.optionalFailure != null) {
          state.recoveryReady = true;
          Error.throwWithStackTrace(
            registration.optionalFailure!,
            StackTrace.current,
          );
        }
        if (_usesProtocolV2 && state.capabilityProfile != null) {
          earlyAttachAttempted = true;
          await _openGatewayLocked(state, activateRecovery: false);
        }
        final recovered = await _recoverGatewayLocked(state);
        if (recovered != GatewayRecoveryResult.ready &&
            recovered != GatewayRecoveryResult.readyAndReopen) {
          return recovered;
        }
        return await _openGatewayLocked(state);
      } on Object {
        if (earlyAttachAttempted) {
          await _pauseGatewayLocked(state, reason: 'reconnect_failed');
        }
        rethrow;
      }
    });
    if (result == GatewayRecoveryResult.ready) {
      if (state.socket != null) state.reconnectAttempt = 0;
      // Catch-up ran while paused, when its retry could not be admitted.
      if (state.mediaDebtPending) _scheduleRetry(state);
      if (state.pendingDurableWake) {
        state.pendingDurableWake = false;
        state.lastSignalWork = _nudge(state);
      }
      state.lastPushWork = _pushRegistrar.nudge(state);
      unawaited(_nudgeOutbox());
      return;
    }
    await _finishGatewayRecoveryResult(state, result);
  }

  Future<HermesRelayEventPageV2> _pageEventsV2(
    GatewaySession state, {
    required String deviceGeneration,
    required int afterCursor,
  }) {
    final profile = state.capabilityProfile;
    final protocol = _protocolDescriptor!;
    final relay = _relay;
    if (profile != null && relay is HermesRelayRichTransport) {
      return (relay as HermesRelayRichTransport).pageRichEventsV2(
        gatewayId: state.gatewayId,
        deviceId: state.deviceId,
        deviceGeneration: deviceGeneration,
        capabilityRevision: profile.capabilityRevision,
        effectiveCapabilities: profile.effectiveCapabilities(protocol),
        afterCursor: afterCursor,
        protocol: protocol,
      );
    }
    return _versionedRelay!.pageEventsV2(
      gatewayId: state.gatewayId,
      deviceId: state.deviceId,
      deviceGeneration: deviceGeneration,
      afterCursor: afterCursor,
      protocol: protocol,
    );
  }
}

final class _RecipientRegistration {
  const _RecipientRegistration({required this.recovery, this.optionalFailure});

  final HermesGatewayRecoverySnapshot? recovery;
  final Object? optionalFailure;
}

final class _HermesCapabilitySynchronizationAbandoned implements Exception {
  const _HermesCapabilitySynchronizationAbandoned();
}
