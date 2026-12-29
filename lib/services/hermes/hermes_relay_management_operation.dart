part of 'hermes_relay_providers.dart';

/// Readable gateways, and the ids a full list named; [named] is null when
/// an entry of the relay list could not be parsed.
typedef _HermesDiscoverySink =
    void Function(
      List<HermesRelayManagementGateway> discovered,
      Set<String>? named,
    );

final class _HermesRelayManagementRepository
    implements HermesManagementRemoteRepository {
  const _HermesRelayManagementRepository({
    required this.transport,
    required this.isCurrentForDataWrites,
    required this.isCurrentForAuthorityFacts,
    required this.recoveryRepository,
    required this.identityGuard,
    required this.binding,
    required this.accountState,
    required this.currentSession,
    required this.onDiscovery,
    required this.onGatewayAbsent,
    required this.onRuntimeSync,
    required this.reobserveAuthority,
  });

  final HermesRelayManagementTransport transport;
  final bool Function() isCurrentForDataWrites;
  final bool Function() isCurrentForAuthorityFacts;
  final HermesRecoveryRepository recoveryRepository;
  final SyncIdentityGuard identityGuard;
  final Future<_HermesRelayDepartureBinding?> binding;
  final _HermesRelayAccountState accountState;
  final HermesRelaySession? Function() currentSession;
  final _HermesDiscoverySink onDiscovery;
  final void Function(String gatewayId) onGatewayAbsent;
  final void Function(HermesRuntimeSyncStatus) onRuntimeSync;
  final void Function(HermesRelayTransportException dropped) reobserveAuthority;

  @override
  HermesManagementRemoteOperation beginOperation() => _begin();

  _HermesRelayManagementOperation _begin() {
    try {
      identityGuard.requireOwnedAuthenticatedPartition();
    } on SyncOwnershipException {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.ownershipBlocked,
      );
    }
    final registration = accountState.management.begin();
    return _HermesRelayManagementOperation(
      transport: transport,
      isCurrentForDataWrites: isCurrentForDataWrites,
      isCurrentForAuthorityFacts: isCurrentForAuthorityFacts,
      recoveryRepository: recoveryRepository,
      identityGuard: identityGuard,
      bindingFuture: binding,
      accountState: accountState,
      registration: registration,
      currentSession: currentSession,
      onDiscovery: onDiscovery,
      onGatewayAbsent: onGatewayAbsent,
      onRuntimeSync: onRuntimeSync,
      reobserveAuthority: reobserveAuthority,
    );
  }
}

final class _HermesRelayManagementOperation
    implements HermesManagementRemoteOperation {
  _HermesRelayManagementOperation({
    required this.transport,
    required this.isCurrentForDataWrites,
    required this.isCurrentForAuthorityFacts,
    required this.recoveryRepository,
    required this.identityGuard,
    required this.bindingFuture,
    required this.accountState,
    required this.registration,
    required this.currentSession,
    required this.onDiscovery,
    required this.onGatewayAbsent,
    required this.onRuntimeSync,
    required this.reobserveAuthority,
  });

  final HermesRelayManagementTransport transport;
  final bool Function() isCurrentForDataWrites;
  final bool Function() isCurrentForAuthorityFacts;
  final HermesRecoveryRepository recoveryRepository;
  final SyncIdentityGuard identityGuard;
  final Future<_HermesRelayDepartureBinding?> bindingFuture;
  final _HermesRelayAccountState accountState;
  final _HermesManagementOperationRegistration registration;
  final HermesRelaySession? Function() currentSession;
  final _HermesDiscoverySink onDiscovery;
  final void Function(String gatewayId) onGatewayAbsent;
  final void Function(HermesRuntimeSyncStatus) onRuntimeSync;
  final void Function(HermesRelayTransportException dropped) reobserveAuthority;
  _HermesRelayDepartureBinding? _binding;
  HermesRelayTransportException? _droppedAuthority;
  bool _closed = false;

  @override
  Future<HermesRemoteManagementTopology> refresh() async {
    final gateways = await _remote((relay) => relay.listManagementGateways());
    final gatewayListIsComplete = hermesRelayListIsComplete(gateways);
    final remoteGateways = <HermesRemoteManagementGateway>[];
    final discoveredGateways = <HermesRelayManagementGateway>[];
    final unreadableGatewayIds = <String>{};
    for (final gateway in gateways) {
      final List<HermesRelayManagementChannel> channels;
      try {
        channels = await _remote(
          (relay) => relay.listManagementChannels(gateway.gatewayId),
        );
      } on HermesManagementRepositoryException {
        rethrow;
      } on HermesManagementResponseWithoutAuthority {
        rethrow;
      } on HermesRuntimeNotReadyException {
        rethrow;
      } on Object catch (error) {
        if (error is HermesRelayTransportException &&
            (error.statusCode == 401 ||
                error.statusCode == 403 ||
                error.failure == HermesRelayTransportFailure.unauthenticated ||
                error.code == HermesRelayErrorCode.accountDeleting)) {
          rethrow;
        }
        // Account/partition fences still abort the operation. Only the
        // gateway-scoped failure is isolated, never a loss of authority.
        _verifyOwnership();
        unreadableGatewayIds.add(gateway.gatewayId);
        final notFound =
            error is HermesRelayTransportException && error.statusCode == 404;
        if (!notFound) {
          final timedOut =
              error is TimeoutException ||
              error is HermesRelayTransportException &&
                  error.failure == HermesRelayTransportFailure.timedOut;
          AppLogger.instance.event(
            timedOut
                ? LogEvents.apiHermesManagementTimedOut
                : LogEvents.apiHermesManagementDegraded,
            fields: {
              if (error is LoggableError) ...error.fields,
              'operation': LogValue.token('refresh'),
              'reason': LogValue.token(
                timedOut ? 'gateway_read_unknown' : 'gateway_unreadable',
              ),
              'requestStage': LogValue.token('channels'),
              'gatewayRef': LogValue.ref(LogRef.gateway(gateway.gatewayId)),
              'errorCode': LogValue.errorCode(
                timedOut
                    ? AppErrorCode.providerTimeout
                    : error is HermesLegacyRouteBlocked
                    ? error.errorCode
                    : AppErrorCode.hermesManagementGatewayUnreadable,
              ),
              'errorRuntimeType': LogValue.errorType(error),
            },
          );
          continue;
        }
        // A channel status of 404 leaves the gateway's removal unconfirmed.
        AppLogger.instance.event(
          LogEvents.apiHermesManagementObserved,
          fields: {
            'operation': LogValue.token('refresh'),
            'reason': LogValue.token('gateway_channels_not_found'),
            'requestStage': LogValue.token('channels'),
            'gatewayRef': LogValue.ref(LogRef.gateway(gateway.gatewayId)),
            'statusCode': LogValue.number(404),
            'errorCode': LogValue.errorCode(error.errorCode),
            'errorRuntimeType': LogValue.errorType(error),
          },
        );
        continue;
      }
      discoveredGateways.add(gateway);
      remoteGateways.add(
        HermesRemoteManagementGateway(
          gatewayId: gateway.gatewayId,
          connected: gateway.connected,
          createdAt: gateway.createdAt,
          channels: channels.map(_remoteChannel).toList(growable: false),
        ),
      );
    }
    _verifyOwnership();
    onDiscovery(
      List.unmodifiable(discoveredGateways),
      gatewayListIsComplete
          ? {for (final gateway in gateways) gateway.gatewayId}
          : null,
    );
    return HermesRemoteManagementTopology(
      remoteGateways,
      unreadableGatewayIds: unreadableGatewayIds,
      gatewayListIsComplete: gatewayListIsComplete,
    );
  }

  @override
  Future<HermesRemoteEnrollmentCode> issueEnrollmentCode() async {
    final code = await _remote((relay) => relay.issueEnrollmentCode());
    return HermesRemoteEnrollmentCode(
      code: code.code,
      expiresAt: code.expiresAt,
    );
  }

  @override
  Future<HermesRemoteManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) async {
    await _requireRecoveryReady(gatewayId);
    return _remote(
      (relay) => relay
          .createChannel(gatewayId: gatewayId, displayName: displayName)
          .then(_remoteChannel),
    );
  }

  @override
  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    await _requireRecoveryReady(gatewayId);
    return _remote(
      (relay) => relay
          .renameChannel(
            gatewayId: gatewayId,
            channelId: channelId,
            displayName: displayName,
          )
          .then(_remoteChannel),
    );
  }

  @override
  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    if (!archived) await _requireRecoveryReady(gatewayId);
    return _remote(
      (relay) => relay
          .setArchived(
            gatewayId: gatewayId,
            channelId: channelId,
            archived: archived,
          )
          .then(_remoteChannel),
    );
  }

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) => _remote(
    (relay) => relay.deleteChannel(gatewayId: gatewayId, channelId: channelId),
  );

  @override
  Future<void> revokeGateway(String gatewayId) async {
    await _remote((relay) => relay.revokeGateway(gatewayId));
    onGatewayAbsent(gatewayId);
    _binding?.previews?.removeGateway(gatewayId);
  }

  Future<void> _requireRecoveryReady(String gatewayId) async {
    await _readyBinding();
    final recovery = await recoveryRepository.loadGatewayRecovery(gatewayId);
    _verifyOwnership();
    if (recovery != null && !recovery.isReady) {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.recoveryBlocked,
      );
    }
  }

  Future<T> _remote<T>(
    Future<T> Function(HermesRelayManagementTransport relay) action,
  ) async {
    final activeBinding = await _readyBinding();
    try {
      final result = await action(transport);
      try {
        _verifyOwnership(allowDrainingDeparture: true);
      } on HermesManagementRepositoryException catch (error) {
        throw HermesManagementResponseWithoutAuthority(
          failure: error.failure,
          response: result,
        );
      }
      return result;
    } on HermesRelayManagementResponseWithoutIdentity catch (error) {
      throw HermesManagementResponseWithoutAuthority(
        failure: HermesManagementRepositoryFailure.ownershipBlocked,
        response: _remoteManagementResponse(error.response),
      );
    } on HermesRelayTransportException catch (error) {
      if (!_isAuthorityAnswer(error)) rethrow;
      // A retired client never records; its answer only asks the current
      // client to look again (B″).
      final record = isCurrentForAuthorityFacts();
      if (record && error.code == HermesRelayErrorCode.accountDeleting) {
        activeBinding.observeAccountDeleting();
      } else if (record) {
        activeBinding.fenceAuthorizationFailure();
      } else if (_closed) {
        reobserveAuthority(error);
      } else {
        _droppedAuthority ??= error;
      }
      AppLogger.instance.event(
        LogEvents.apiHermesManagementObserved,
        fields: {
          ...error.fields,
          'operation': LogValue.token('authority'),
          'reason': LogValue.token(
            record ? 'account_authority_recorded' : 'authority_answer_dropped',
          ),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      rethrow;
    }
  }

  Future<_HermesRelayDepartureBinding> _readyBinding() async {
    if (_closed) {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.ownershipBlocked,
      );
    }
    _verifyOwnership();
    final activeBinding = _binding ??= await bindingFuture;
    _verifyOwnership();
    if (activeBinding == null) {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.runtimeUnavailable,
      );
    }
    return activeBinding;
  }

  void _verifyOwnership({bool allowDrainingDeparture = false}) {
    if (_closed || !isCurrentForDataWrites()) {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.ownershipBlocked,
      );
    }
    try {
      identityGuard.requireOwnedAuthenticatedPartition();
    } on SyncOwnershipException {
      throw const HermesManagementRepositoryException(
        HermesManagementRepositoryFailure.ownershipBlocked,
      );
    }
    if (allowDrainingDeparture) {
      accountState.management.verifyNotTerminal();
    } else {
      accountState.management.verifyAdmission();
    }
  }

  @override
  Future<bool> synchronizeRuntime() async {
    final status = await _synchronizeRuntime();
    onRuntimeSync(status);
    return status == HermesRuntimeSyncStatus.synchronized;
  }

  /// One bounded reason per path that leaves chats unsynced.
  Future<HermesRuntimeSyncStatus> _synchronizeRuntime() async {
    if (_closed || accountState.management.isFenced) {
      return HermesRuntimeSyncStatus.signingOut;
    }
    try {
      _verifyOwnership();
      final session = currentSession();
      if (session == null) return HermesRuntimeSyncStatus.noSession;
      try {
        await session.synchronizeNow();
        // log-hygiene: ignore an ownership loss during sync is reported as ownerChanged
      } on SyncOwnershipException {
        return HermesRuntimeSyncStatus.ownerChanged;
        // log-hygiene: ignore the setup UI reports this as a failed sync; the session logs its own failure
      } on Object {
        return HermesRuntimeSyncStatus.failed;
      }
      _verifyOwnership();
      return accountState.management.isFenced
          ? HermesRuntimeSyncStatus.signingOut
          : HermesRuntimeSyncStatus.synchronized;
      // log-hygiene: ignore a fenced or replaced owner is reported as a bounded reason
    } on HermesManagementRepositoryException {
      return accountState.management.isFenced
          ? HermesRuntimeSyncStatus.signingOut
          : HermesRuntimeSyncStatus.ownerChanged;
      // log-hygiene: ignore the setup UI reports any other failure as a failed sync
    } on Object {
      return HermesRuntimeSyncStatus.failed;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    registration.release();
    final dropped = _droppedAuthority;
    if (dropped != null) reobserveAuthority(dropped);
  }
}

/// The answers that B″ records about the account: 401, 403 and deletion.
bool _isAuthorityAnswer(HermesRelayTransportException error) =>
    error.code == HermesRelayErrorCode.accountDeleting ||
    const {401, 403}.contains(error.statusCode);
