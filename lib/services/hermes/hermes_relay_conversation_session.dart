// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

extension HermesRelayConversationSession on HermesRelaySession {
  HermesConversationRepository? get _conversations =>
      _repository is HermesConversationRepository
      ? _repository as HermesConversationRepository
      : null;

  HermesDeleteAdmissions? get _deleteAdmissions {
    final repository = _conversations;
    return repository is HermesGuardedConversationDelete
        ? (repository as HermesGuardedConversationDelete).deleteAdmissions
        : null;
  }

  void _watchCommittedDeletes() {
    _committedDeleteSubscription = _deleteAdmissions?.committedWrites.listen((
      gatewayId,
    ) {
      if (_disposed) return;
      _pendingDeleteWakes.add(gatewayId);
      final state = _gateways[gatewayId];
      if (state != null) _wakeCommittedDeletes(state);
    });
  }

  void _wakeCommittedDeletes(GatewaySession state) {
    if (!state.retired &&
        state.recoveryReady &&
        _pendingDeleteWakes.remove(state.gatewayId)) {
      unawaited(
        _outbox.wakeConnectedOutbox(
          state,
          scanConversationMutations: () =>
              _driveConversationMutations(state, guardedOnly: true),
        ),
      );
    }
  }

  /// Negotiated transport support, separate from current gateway readiness.
  bool get usesConversationThreads => _protocolDescriptor?.protocolVersion == 3;

  bool _supportsTopologyHints(
    HermesRelayProtocolDescriptor protocol,
    HermesRelayCapabilityProfile profile,
  ) => profile
      .effectiveCapabilities(protocol)
      .contains(
        protocol.protocolVersion == 3
            ? HermesRelayProtocolCapability.conversationThreads
            : HermesRelayProtocolCapability.linkedThreads,
      );

  void _clearConversationAdmission(String gatewayId) {
    final repository = _conversations;
    repository?.setConversationAdmission(gatewayId, null);
    if (repository is HermesGuardedConversationDelete) {
      (repository as HermesGuardedConversationDelete).deleteAdmissions.publish(
        gatewayId,
        null,
      );
    }
  }

  void _publishConversationReadiness(GatewaySession state) {
    _conversationReadiness.publish(
      state,
      _conversations,
      () => !_disposed && identical(_gateways[state.gatewayId], state),
    );
    if (!_disposed &&
        !state.retired &&
        state.recoveryReady &&
        !state.socketQuiescedForTopology &&
        _conversationReadiness.takeDeferredOrdinaryScan(state)) {
      unawaited(
        _outbox.wakeConnectedOutbox(
          state,
          scanConversationMutations: () => _driveConversationMutations(state),
        ),
      );
    }
    _wakeCommittedDeletes(state);
  }

  /// A UI wake uses this session's existing HTTP and recipient owner.
  Future<void> flushConversationMutations(String gatewayId) async {
    final state = _gateways[gatewayId];
    if (state == null || !state.recoveryReady || state.retired) return;
    await _trackGatewayWork(state, _driveConversationMutations(state));
    if (!_disposed) await _nudgeOutbox();
  }

  HermesRelayConversationScope? _conversationScope(GatewaySession state) {
    final protocol = _protocolDescriptor;
    final profile = state.capabilityProfile;
    final generation = state.deviceGeneration;
    if (protocol?.protocolVersion != 3 ||
        profile == null ||
        generation == null) {
      return null;
    }
    return HermesRelayConversationScope(
      gatewayId: state.gatewayId,
      deviceId: state.deviceId,
      deviceGeneration: generation,
      capabilityRevision: profile.capabilityRevision,
      protocol: protocol!,
    );
  }

  Future<void> _refreshConversations(
    GatewaySession state,
    List<HermesRelayChannel> channels,
  ) async {
    final repository = _conversations;
    final transport = _relay;
    final scope = _conversationScope(state);
    if (repository == null ||
        transport is! HermesRelayConversationTransport ||
        scope == null) {
      return;
    }
    _conversationReadiness.setSnapshot(state, null);
    final snapshot = await (transport as HermesRelayConversationTransport)
        .listConversations(scope);
    _verifyIdentity();
    if (state.retired ||
        state.deviceGeneration != scope.deviceGeneration ||
        state.capabilityProfile?.capabilityRevision !=
            scope.capabilityRevision) {
      return;
    }
    final liveChannels = channels
        .where((c) => !c.archived)
        .map((c) => c.channelId)
        .toSet();
    final roots =
        snapshot.conversations
            .map((c) => c.address.rootChannelId)
            .where(liveChannels.contains)
            .toSet()
            .toList()
          ..sort();
    repository.setConversationAdmission(
      state.gatewayId,
      HermesConversationGatewayAdmission(
        deviceGeneration: scope.deviceGeneration,
        capabilityRevision: scope.capabilityRevision,
        rootChannelIds: roots,
        archivedRootChannelIds: channels
            .where((c) => c.archived)
            .map((c) => c.channelId)
            .toList(growable: false),
      ),
    );
    final applied = await repository.applyConversationSnapshot(snapshot);
    if (applied.outcome != HermesConversationOutcome.accepted) {
      if (identical(_gateways[state.gatewayId], state)) {
        _clearConversationAdmission(state.gatewayId);
      }
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    _conversationReadiness.setSnapshot(state, scope);
  }

  Future<void> _driveConversationMutations(
    GatewaySession state, {
    bool guardedOnly = false,
  }) => _conversationReadiness.drain(
    state,
    (deletes) =>
        _scanConversationMutations(state, deletes, guardedOnly: guardedOnly),
  );

  Future<void> _scanConversationMutations(
    GatewaySession state,
    HermesDeleteAttempts deletes, {
    required bool guardedOnly,
  }) async {
    if (_disposed || state.retired) return;
    final repository = _conversations;
    final transport = _relay;
    final scope = _conversationScope(state);
    if (repository == null ||
        transport is! HermesRelayConversationTransport ||
        scope == null) {
      return;
    }
    bool stillCurrent() =>
        !_disposed &&
        !state.retired &&
        identical(_gateways[state.gatewayId], state) &&
        state.deviceGeneration == scope.deviceGeneration &&
        state.capabilityProfile?.capabilityRevision == scope.capabilityRevision;
    final socket = state.socket;
    final lifecycle = state.deviceLifecycleGeneration;
    bool ownsSocket() =>
        identical(state.socket, socket) &&
        state.socketEpoch == deletes.epoch &&
        state.deviceLifecycleGeneration == lifecycle;
    final work = await repository.pendingConversationMutations(state.gatewayId);
    for (final row in work) {
      if (!stillCurrent()) return;
      _verifyIdentity();
      final isDelete = row.kind == 'delete';
      final savedFence =
          isDelete &&
              (jsonDecode(row.payload) as Map)[hermesDeleteFenceRequired] ==
                  true
          ? row.attemptFence
          : null;
      if (guardedOnly && savedFence == null) continue;
      if (row.stage == 'commandPending') {
        await repository.resumeConversationTitle(row.clientActionId);
        continue;
      }
      if (isDelete && deletes.contains(row.clientActionId, savedFence)) {
        continue;
      }
      await _dispatchConversationMutation(
        repository,
        transport as HermesRelayConversationTransport,
        scope,
        state,
        row,
        deletes,
        savedFence: savedFence,
        stillCurrent: stillCurrent,
        ownsSocket: ownsSocket,
      );
    }
  }

  Future<void> _dispatchConversationMutation(
    HermesConversationRepository repository,
    HermesRelayConversationTransport transport,
    HermesRelayConversationScope scope,
    GatewaySession state,
    HermesConversationMutationData selected,
    HermesDeleteAttempts deletes, {
    required int? savedFence,
    required bool Function() stillCurrent,
    required bool Function() ownsSocket,
  }) async {
    final isDelete = selected.kind == 'delete';
    final actionId = selected.clientActionId;
    final admissions = _deleteAdmissions;
    final replay = isDelete && savedFence == null
        ? admissions?.beginReplay(actionId)
        : null;
    HermesGuardedDeleteWrite? write;
    final elapsed = Stopwatch()..start();
    try {
      final attempt = await repository.claimConversationMutation(
        actionId,
        dispatchesGuardedDelete: true,
        selectedFence: selected.attemptFence,
      );
      if (attempt == null) return;
      final address = await repository.conversationMutationAddress(
        attempt.conversationId,
      );
      if (!stillCurrent()) return;
      _verifyIdentity();

      var deferred = false;
      Future<bool> refuse([Object? error]) {
        AppLogger.instance.event(
          LogEvents.syncHermesSessionDegraded,
          fields: {
            if (error is LoggableError) ...error.fields,
            'operation': LogValue.token('conversation_delete_dispatch'),
            'reason': LogValue.token(
              error != null
                  ? 'before_handoff_transport_failure'
                  : deferred
                  ? 'recovery_paused'
                  : 'admission_revoked',
            ),
            'actionRef': LogValue.ref(LogRef.uuid(actionId)),
            'attemptCount': LogValue.count(attempt.attemptFence),
            'elapsedMs': LogValue.elapsed(elapsed.elapsed),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.hermesDeleteRemoteUnavailable,
            ),
          },
        );
        return repository.finishConversationMutation(
          attempt,
          outcome: savedFence == null
              ? HermesConversationOutcome.unknown
              : HermesConversationOutcome.rejected,
          deleteDispatchRefused: true,
        );
      }

      if (savedFence != null) {
        write = admissions?.writeFor(actionId, savedFence);
      }
      final authorization = write;
      bool allowed() {
        if (!stillCurrent() || !ownsSocket()) return false;
        final ready = state.recoveryReady && !state.socketQuiescedForTopology;
        if (savedFence == null) {
          if (admissions != null && !admissions.ownsReplay(actionId, replay)) {
            return false;
          }
          if (!ready && state.socket != null && address != null) {
            // Readiness publication queues a full scan behind this drain.
            // Only a known refusal on this socket can undo ordinary dedup.
            deletes.deferOrdinary(actionId);
            deferred = true;
          }
          return ready;
        }
        return ready &&
            authorization != null &&
            address != null &&
            admissions!.canDispatch(authorization, address);
      }

      if (isDelete && !allowed()) {
        await refuse();
        return;
      }
      if (address == null) return;
      final handoff = isDelete
          ? HermesDeleteHandoff(() {
              _verifyIdentity();
              return allowed();
            }, () => deletes.record(actionId, null))
          : null;
      if (isDelete) deletes.record(actionId, savedFence);
      await _sendConversationMutation(
        repository,
        transport,
        scope,
        attempt,
        address,
        handoff: handoff,
        stillCurrent: stillCurrent,
        refuse: refuse,
        guarded: savedFence != null,
      );
    } finally {
      if (write != null) admissions?.forgetWrite(write);
      admissions?.endReplay(actionId, replay);
    }
  }

  Future<void> _sendConversationMutation(
    HermesConversationRepository repository,
    HermesRelayConversationTransport transport,
    HermesRelayConversationScope scope,
    HermesConversationMutationData attempt,
    HermesConversationAddress address, {
    required HermesDeleteHandoff? handoff,
    required bool Function() stillCurrent,
    required Future<bool> Function([Object? error]) refuse,
    required bool guarded,
  }) async {
    Future<bool> fail(HermesConversationOutcome outcome, Object error) =>
        guarded && !handoff!.dispatched
        ? refuse(error)
        : repository.finishConversationMutation(attempt, outcome: outcome);
    try {
      final payload = jsonDecode(attempt.payload) as Map<String, dynamic>;
      final descriptor = await transport.mutateConversation(
        scope,
        address: address,
        clientActionId: attempt.clientActionId,
        expectedRevision: attempt.expectedRevision,
        delete: attempt.kind == 'delete',
        title: payload['title'] as String?,
        deleteGuard: handoff?.requireDispatch,
      );
      if (!stillCurrent()) return;
      _verifyIdentity();
      await repository.finishConversationMutation(
        attempt,
        outcome: HermesConversationOutcome.accepted,
        descriptor: descriptor,
      );
      if (attempt.kind == 'rename') {
        await repository.resumeConversationTitle(attempt.clientActionId);
      }
      // log-hygiene: ignore refuse reports the handoff outcome.
    } on HermesDeleteDispatchRefused {
      if (!stillCurrent()) return;
      _verifyIdentity();
      await refuse();
      // log-hygiene: ignore the durable mutation stream exposes the unconfirmed result.
    } on HermesRelayWireException catch (error) {
      if (!stillCurrent()) return;
      _verifyIdentity();
      await fail(HermesConversationOutcome.unknown, error);
      // log-hygiene: ignore rejected/unknown outcomes are persisted and published by the conversation mutation stream.
    } on HermesRelayTransportException catch (error) {
      if (!stillCurrent()) return;
      _verifyIdentity();
      if (_handleAuthorizationRejection(error)) return;
      if (_isAccountDeleting(error)) {
        await _retireAccountDeletingGateway(scope.gatewayId);
        return;
      }
      await fail(HermesRelayConversationReadiness.failureOutcome(error), error);
    }
  }
}
