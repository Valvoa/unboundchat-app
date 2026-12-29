// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/database_provider.dart';
import '../../core/database/tables.dart' show HermesGatewayAvailability;
import '../../core/local_data/local_data_identity.dart';
import '../../services/hermes/hermes_relay_client.dart';
import 'hermes_device_agents.dart';
import 'hermes_removed_agents.dart';
import '../../services/analytics/hermes_pairing_analytics.dart';
import '../../services/hermes/hermes_relay_providers.dart';
import '../../services/hermes/hermes_relay_wire.dart';
import 'hermes_channel_rename.dart';
import 'hermes_management_models.dart';
import 'hermes_management_repository.dart';
import 'hermes_management_visibility.dart';
import '../e2e/data/e2e_gateway_providers.dart';
import 'hermes_messenger_provider.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_events_hermes_management.dart';
import '../../services/logging/log_fields.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../../shared/utils/guarded_action.dart';

final hermesManagementNowProvider = Provider<DateTime Function()>(
  (ref) => DateTime.now,
);

/// Non-secret relay endpoint exposed without widening presentation imports.
final hermesManagementRelayBaseUriProvider = Provider<Uri?>((ref) {
  return ref.watch(hermesRelayBaseUriProvider);
});

final hermesManagementTimerFactoryProvider =
    Provider<Timer Function(Duration, void Function())>((ref) => Timer.new);

final hermesManagementControllerProvider =
    NotifierProvider.autoDispose<
      HermesManagementController,
      HermesManagementState
    >(HermesManagementController.new);

/// Coordinates one visible setup operation and its bounded reconciliation.
final class HermesManagementController extends Notifier<HermesManagementState> {
  HermesManagementAccess _access = HermesManagementAccess.unconfigured;
  HermesCachedManagementTopology _cached = HermesCachedManagementTopology(
    const [],
  );
  HermesRemoteManagementTopology? _lastRemote;
  bool _remoteIsFresh = false;
  int _namedSessionTopologyRevision = 0;
  int _sessionTopologyRevisionAtRemoteRead = 0;
  // Remote refresh validates its own authority before the first SQL read ends.
  bool _cacheReady = true;
  final Set<String> _revokedGateways = {};
  Set<String> _absentGateways = const {};
  late HermesDeviceAgents _agents;
  bool get _marksReady => _agents.marksReady;
  HermesManagementOperation? _activeOperation;
  HermesManagementTarget? _activeTarget;
  HermesEnrollmentState _enrollment = const HermesEnrollmentState.none();

  /// Gateway ids that existed when the current code was issued. Null until a
  /// fresh, complete read proves them; only later reads can show a new agent.
  Set<String>? _enrollmentBaseline;
  HermesManagementResult? _lastResult;
  DateTime? _lastRemoteObservation;
  Timer? _expiryTimer;
  HermesManagementRemoteRepository? _ownedRepository;
  HermesManagementRemoteRepository? _operationRepository;
  Object? _confirmationScope;
  int _setupGeneration = 0;
  int _listenerGeneration = 0;

  @override
  HermesManagementState build() {
    _access = ref.read(hermesManagementAccessProvider);
    _ownedRepository = ref.read(hermesManagementRemoteRepositoryProvider);
    _absentGateways = ref.read(hermesManagementAbsentGatewayIdsProvider);
    ref.listen(hermesManagementAbsentGatewayIdsProvider, (previous, next) {
      _absentGateways = next;
      _publish();
    });
    _agents = ref.read(hermesSettingsDeviceAgentsProvider);
    ref.listen(hermesSettingsDeviceAgentsProvider, (_, next) {
      _agents = next;
      _publish();
    });
    ref.listen(
      hermesRelayObservationProvider.select(
        (observation) => observation.topology,
      ),
      (_, named) {
        if (named == null || named.isEmpty) return;
        _namedSessionTopologyRevision++;
        _publish();
      },
    );
    final cached = ref.read(hermesCachedManagementTopologyProvider);
    if (cached case AsyncData(:final value) when !cached.isLoading) {
      _cached = value;
      _cacheReady = true;
    }
    ref.listen(hermesManagementAccessProvider, (previous, next) {
      _access = next;
      if (next != HermesManagementAccess.ready) {
        _remoteIsFresh = false;
        _invalidateConfirmationScope();
      }
      if (next == HermesManagementAccess.accountDeleting) {
        _invalidateSetup();
        return;
      }
      _publish();
    });
    ref.listen(hermesCachedManagementTopologyProvider, (previous, next) {
      if (next case AsyncData(:final value) when !next.isLoading) {
        _cached = value;
        _cacheReady = true;
      } else {
        // A route retirement must not briefly expose the previous encrypted
        // row as Simple while its protected eligibility is being rechecked.
        _cacheReady = false;
        if (next case AsyncError(:final error)) {
          _logManagementError(
            HermesManagementOperation.refresh,
            error,
            'cache_load',
          );
        }
      }
      _publish();
    });
    ref.listen(hermesManagementRemoteRepositoryProvider, (previous, next) {
      if (identical(_ownedRepository, next)) return;
      _ownedRepository = next;
      _clearAccountScopedState();
    });
    ref.onCancel(() {
      final generation = ++_listenerGeneration;
      scheduleMicrotask(() {
        if (generation != _listenerGeneration || !ref.mounted) return;
        _invalidateSetup();
      });
    });
    ref.onResume(() => _listenerGeneration++);
    ref.onDispose(() {
      _expiryTimer?.cancel();
      _setupGeneration++;
      _invalidateConfirmationScope();
    });
    return _composeState();
  }

  /// Captures the current ready account authority without exposing identity.
  Object? captureConfirmationScope() {
    if (!ref.mounted ||
        _access != HermesManagementAccess.ready ||
        _ownedRepository == null) {
      return null;
    }
    return _confirmationScope ??= Object();
  }

  /// Whether a pending confirmation still belongs to this ready authority.
  bool isConfirmationScopeCurrent(Object scope) {
    return ref.mounted &&
        _access == HermesManagementAccess.ready &&
        _ownedRepository != null &&
        identical(_confirmationScope, scope);
  }

  /// Checks retained topology, independent of transient cache-loading UI rows.
  /// Local dialogs must survive refreshes but cannot save for a removed agent.
  bool containsGateway(String gatewayId) {
    if (_retired(gatewayId) || _agents.removed(gatewayId)) return false;
    final remote = _lastRemote;
    if (remote != null && _findGateway(remote, gatewayId) != null) return true;
    return _cached.gateways.any(
      (gateway) =>
          gateway.gatewayId == gatewayId &&
          (remote == null || _coldState(_agents, gateway, remote) != null),
    );
  }

  bool _retired(String gatewayId) =>
      _revokedGateways.contains(gatewayId) ||
      _absentGateways.contains(gatewayId) ||
      _cached.excludedGatewayIds.contains(gatewayId);

  /// Whether this gateway has a fresh, readable disconnected status.
  bool isFreshlyDisconnected(String gatewayId) =>
      _activeOperation != HermesManagementOperation.refresh &&
      _remoteIsFresh &&
      !_retired(gatewayId) &&
      _lastRemote?.gateways.any(
            (gateway) => gateway.gatewayId == gatewayId && !gateway.connected,
          ) ==
          true;

  /// Keeps an unreadable saved agent visible without offering server removal.
  bool hasUnreadableStatus(String gatewayId) =>
      _lastRemote?.unreadableGatewayIds.contains(gatewayId) ?? false;

  /// Saved Simple agents an applied relay list no longer names: Settings'
  /// "Not on the server" section. Revoked, retired and removed ones are not.
  List<String> get notOnServerGatewayIds {
    if (!_cacheReady) return const [];
    final remote = _lastRemote;
    final listed = {
      ...?remote?.unreadableGatewayIds,
      for (final gateway in remote?.gateways ?? const []) gateway.gatewayId,
    };
    return [
      for (final gateway in _cached.gateways)
        if (!listed.contains(gateway.gatewayId) &&
            !_retired(gateway.gatewayId) &&
            _agents.notOnServer(gateway.gatewayId))
          gateway.gatewayId,
    ];
  }

  /// Whether "Remove from this device" may be offered for [gatewayId]: a
  /// Simple agent that is not connected, once the E2E state is known, outside
  /// Guest. An encrypted or replaced agent never is.
  bool canRemoveFromDevice(String gatewayId) {
    if (!ref.mounted || ref.read(localDataIdentityProvider).isGuest) {
      return false;
    }
    final agents = ref.read(hermesSettingsDeviceAgentsProvider);
    if (!agents.marksReady ||
        !agents.governanceKnown ||
        !agents.rules(gatewayId) ||
        agents.connected(gatewayId) == true ||
        _retired(gatewayId)) {
      return false;
    }
    return notOnServerGatewayIds.contains(gatewayId) ||
        _composeState().gateways.any(
          (gateway) =>
              gateway.gatewayId == gatewayId && gateway.connected != true,
        );
  }

  /// Captures the local partition a removal decision belongs to, before the
  /// confirmation opens. Null when Remove is not offered.
  HermesDeviceRemovalScope? captureDeviceRemovalScope(
    String gatewayId, {
    required String entry,
  }) {
    if (!canRemoveFromDevice(gatewayId)) return null;
    final store = ref.read(hermesRemovedAgentsStoreProvider);
    if (!store.isCurrent) return null;
    return HermesDeviceRemovalScope(
      gatewayId: gatewayId,
      entry: entry,
      store: store,
      database: ref.read(databaseProvider),
    );
  }

  /// Writes the "removed from this device" mark after the person confirmed.
  /// Deletes nothing and makes no relay call, so it also works offline.
  Future<HermesDeviceRemovalOutcome> removeFromDevice(
    HermesDeviceRemovalScope scope, {
    required bool confirmed,
  }) {
    final keepAlive = ref.mounted ? ref.keepAlive() : null;
    return runHermesDeviceRemoval(
      scope,
      confirmed: confirmed,
      scopeIsCurrent: () =>
          ref.mounted &&
          scope.store.isCurrent &&
          identical(ref.read(hermesRemovedAgentsStoreProvider), scope.store) &&
          identical(ref.read(databaseProvider), scope.database),
      // At confirm and again in the write queue: a connect that lands first,
      // or an id the E2E store now governs, keeps the agent.
      stillRemovable: () => ref.mounted && canRemoveFromDevice(scope.gatewayId),
    ).whenComplete(() => keepAlive?.close());
  }

  Future<HermesManagementResult> refresh() => _startOperation(
    HermesManagementOperation.refresh,
    null,
    (lease, remote) async {
      final refresh = await _refreshOnce(lease, remote);
      if (refresh.error != null) {
        return _resultForError(
          operation: HermesManagementOperation.refresh,
          error: refresh.error!,
          mutation: false,
        );
      }
      final synchronized = await _synchronizeOnce(lease, remote);
      return HermesManagementResult(
        outcome: synchronized
            ? HermesManagementOutcome.applied
            : HermesManagementOutcome.appliedRefreshPending,
        operation: HermesManagementOperation.refresh,
        problem: synchronized
            ? null
            : HermesManagementProblem.temporarilyUnavailable,
      );
    },
  );

  /// Refresh started by the screen itself (open, app resume). A skipped
  /// attempt stays silent: the user did not ask for it, so it must not record
  /// a busy or blocked result that the screen would render as a callout.
  Future<void> refreshIfIdle() async {
    if (!ref.mounted ||
        _activeOperation != null ||
        _access != HermesManagementAccess.ready ||
        ref.read(hermesManagementRemoteRepositoryProvider) == null) {
      return;
    }
    await refresh();
  }

  /// Presentation calls only from the original explicit enrollment action.
  /// The OS decision itself never grants repository or account authority.
  Future<bool> requestPushAuthorization({
    required Object scope,
    required bool Function() isCurrent,
  }) async {
    if (!isConfirmationScopeCurrent(scope) || !isCurrent()) return false;
    final bridge = ref.read(hermesIosApnsBridgeProvider);
    if (bridge == null) return true;
    await bridge.requestAuthorization();
    // Denial leaves enrollment usable. Stale completion cannot enter setup.
    return isConfirmationScopeCurrent(scope) && isCurrent();
  }

  Future<HermesManagementResult> issueEnrollmentCode() {
    final setupGeneration = _setupGeneration;
    return _runMutation(
      operation: HermesManagementOperation.issueEnrollmentCode,
      target: null,
      kind: _MutationKind.enrollment,
      setupGeneration: setupGeneration,
      invoke: (lease) => lease.issueEnrollmentCode(),
    );
  }

  void closeSetup() => _invalidateSetup();

  Future<HermesManagementResult> createChannel(
    String gatewayId,
    String displayName,
  ) {
    final normalizedName = displayName.trim();
    final target = HermesManagementTarget(
      gatewayId: gatewayId,
      requestedDisplayName: normalizedName,
    );
    if (!_validId(gatewayId) || !_validDisplayName(normalizedName)) {
      return _invalidInput(HermesManagementOperation.createChannel, target);
    }
    return _runMutation(
      operation: HermesManagementOperation.createChannel,
      target: target,
      kind: _MutationKind.create,
      requestedName: normalizedName,
      invoke: (lease) => lease.createChannel(
        gatewayId: gatewayId,
        displayName: normalizedName,
      ),
    );
  }

  Future<HermesManagementResult> renameChannel(
    String gatewayId,
    String channelId,
    String displayName,
  ) {
    final normalizedName = displayName.trim();
    final target = HermesManagementTarget(
      gatewayId: gatewayId,
      channelId: channelId,
      requestedDisplayName: normalizedName,
    );
    if (!_validId(gatewayId) ||
        !_validId(channelId) ||
        !_validDisplayName(normalizedName)) {
      return _invalidInput(HermesManagementOperation.renameChannel, target);
    }
    return _runMutation(
      operation: HermesManagementOperation.renameChannel,
      target: target,
      kind: _MutationKind.rename,
      requestedName: normalizedName,
      invoke: (lease) => lease.renameChannel(
        gatewayId: gatewayId,
        channelId: channelId,
        displayName: normalizedName,
      ),
    );
  }

  Future<HermesManagementResult> setArchived(
    String gatewayId,
    String channelId,
    bool archived,
  ) {
    final target = HermesManagementTarget(
      gatewayId: gatewayId,
      channelId: channelId,
      requestedArchived: archived,
    );
    final operation = archived
        ? HermesManagementOperation.archiveChannel
        : HermesManagementOperation.restoreChannel;
    if (!_validId(gatewayId) || !_validId(channelId)) {
      return _invalidInput(operation, target);
    }
    return _runMutation(
      operation: operation,
      target: target,
      kind: _MutationKind.archive,
      requestedArchived: archived,
      invoke: (lease) => lease.setArchived(
        gatewayId: gatewayId,
        channelId: channelId,
        archived: archived,
      ),
    );
  }

  Future<HermesManagementResult> deleteChannel(
    String gatewayId,
    String channelId,
  ) {
    final target = HermesManagementTarget(
      gatewayId: gatewayId,
      channelId: channelId,
    );
    if (!_validId(gatewayId) || !_validId(channelId)) {
      return _invalidInput(HermesManagementOperation.deleteChannel, target);
    }
    return _runMutation(
      operation: HermesManagementOperation.deleteChannel,
      target: target,
      kind: _MutationKind.deleteChannel,
      invoke: (lease) =>
          lease.deleteChannel(gatewayId: gatewayId, channelId: channelId),
    );
  }

  Future<HermesManagementResult> revokeGateway(String gatewayId) {
    final target = HermesManagementTarget(gatewayId: gatewayId);
    if (!_validId(gatewayId)) {
      return _invalidInput(HermesManagementOperation.revokeGateway, target);
    }
    return _runMutation(
      operation: HermesManagementOperation.revokeGateway,
      target: target,
      kind: _MutationKind.revokeGateway,
      invoke: (lease) => lease.revokeGateway(gatewayId),
    );
  }

  Future<HermesManagementResult> _runMutation({
    required HermesManagementOperation operation,
    required HermesManagementTarget? target,
    required _MutationKind kind,
    required Future<Object?> Function(HermesManagementRemoteOperation lease)
    invoke,
    String? requestedName,
    bool? requestedArchived,
    int? setupGeneration,
  }) => _startOperation(operation, target, (lease, remote) async {
    Object? response;
    Object? mutationError;
    HermesManagementResponseWithoutAuthority? responseAuthorityLoss;
    var responseReceived = false;
    try {
      response = await invoke(lease);
      responseReceived = true;
      // log-hygiene: ignore response authority loss becomes a bounded setup result below
    } on HermesManagementResponseWithoutAuthority catch (error) {
      response = error.response;
      responseReceived = true;
      responseAuthorityLoss = error;
    } on Object catch (error) {
      _logManagementError(operation, error, 'mutation');
      mutationError = error;
    }

    final repositoryIsCurrent = _isCurrentRepository(remote);
    final setupIsCurrent =
        kind != _MutationKind.enrollment || setupGeneration == _setupGeneration;
    final responseCanBePublished =
        responseAuthorityLoss == null && repositoryIsCurrent && setupIsCurrent;
    final knownApplied =
        responseReceived &&
        _responseConfirms(
          kind: kind,
          response: response,
          target: target,
          requestedName: requestedName,
          requestedArchived: requestedArchived,
        );
    if (responseReceived && !responseCanBePublished) {
      if (knownApplied) {
        return HermesManagementResult(
          outcome: HermesManagementOutcome.appliedRefreshPending,
          operation: operation,
          target: target,
          problem: responseAuthorityLoss == null
              ? HermesManagementProblem.temporarilyUnavailable
              : _problemFor(responseAuthorityLoss),
        );
      }
      return HermesManagementResult(
        outcome: HermesManagementOutcome.unknown,
        operation: operation,
        target: target,
        problem: HermesManagementProblem.invalidResponse,
      );
    }
    if (mutationError != null && !repositoryIsCurrent) {
      return _resultForError(
        operation: operation,
        target: target,
        error: mutationError,
        mutation: true,
      );
    }

    if (kind == _MutationKind.enrollment && knownApplied) {
      ref
          .read(hermesPairingAnalyticsProvider)
          .issued(_composeState().gateways.map((gateway) => gateway.gatewayId));
    }
    if (kind == _MutationKind.revokeGateway &&
        target != null &&
        (knownApplied ||
            (mutationError is HermesRelayTransportException &&
                mutationError.statusCode == 404))) {
      // A confirmed deletion is stronger evidence than an older snapshot,
      // including a later refresh racing a stale gateway-list response.
      _revokedGateways.add(target.gatewayId);
      _publish();
      recordHermesManagementEvent(
        LogEvents.apiHermesManagementObserved,
        fields: {
          'operation': LogValue.name(operation),
          'gatewayRef': LogValue.ref(LogRef.gateway(target.gatewayId)),
          'reason': LogValue.token(
            knownApplied ? 'revoke_confirmed' : 'revoke_already_absent',
          ),
          'gatewayCount': LogValue.count(_composeState().gateways.length),
        },
      );
    }
    final localBlock = mutationError is HermesManagementRepositoryException;
    _installEnrollmentResult(
      kind: kind,
      response: response,
      error: mutationError,
      setupGeneration: setupGeneration,
    );
    if (mutationError is HermesRelayTransportException &&
        (mutationError.code == HermesRelayErrorCode.parentArchived ||
            mutationError.code == HermesRelayErrorCode.channelHasChildren)) {
      return _resultForError(
        operation: operation,
        target: target,
        error: mutationError,
        mutation: true,
      );
    }
    final refresh = localBlock
        ? const _RefreshAttempt()
        : await _refreshOnce(lease, remote);
    final synchronized = localBlock
        ? false
        : await _synchronizeOnce(lease, remote);

    if (knownApplied) {
      final refreshPending = refresh.error != null || !synchronized;
      return HermesManagementResult(
        outcome: refreshPending
            ? HermesManagementOutcome.appliedRefreshPending
            : HermesManagementOutcome.applied,
        operation: operation,
        target: target,
        problem: refresh.error == null
            ? (synchronized
                  ? null
                  : HermesManagementProblem.temporarilyUnavailable)
            : _refreshProblemFor(refresh.error!),
        retryAfter: _retryAfter(refresh.error),
      );
    }

    if (_deleteWasAlreadyAbsent(
      kind,
      mutationError,
      refresh.observedTopology,
      target,
    )) {
      return HermesManagementResult(
        outcome: HermesManagementOutcome.alreadyAbsent,
        operation: operation,
        target: target,
      );
    }
    if (_patchWasObserved(
      kind: kind,
      topology: refresh.topology,
      target: target,
      requestedName: requestedName,
      requestedArchived: requestedArchived,
    )) {
      return HermesManagementResult(
        outcome: synchronized
            ? HermesManagementOutcome.applied
            : HermesManagementOutcome.appliedRefreshPending,
        operation: operation,
        target: target,
        problem: synchronized
            ? null
            : HermesManagementProblem.temporarilyUnavailable,
      );
    }

    final error =
        mutationError ??
        const HermesRelayWireException(HermesRelayWireFailure.invalidShape);
    return _resultForError(
      operation: operation,
      target: target,
      error: error,
      mutation: true,
    );
  });

  Future<HermesManagementResult> _startOperation(
    HermesManagementOperation operation,
    HermesManagementTarget? target,
    Future<HermesManagementResult> Function(
      HermesManagementRemoteOperation lease,
      HermesManagementRemoteRepository remote,
    )
    body,
  ) {
    if (_activeOperation != null) {
      return Future.value(_recordResult(_busy(operation, target)));
    }
    final remote = ref.read(hermesManagementRemoteRepositoryProvider);
    if (_access != HermesManagementAccess.ready || remote == null) {
      return Future.value(_recordResult(_blocked(operation, target)));
    }
    HermesManagementRemoteOperation lease;
    try {
      lease = remote.beginOperation();
      // log-hygiene: ignore the bounded result is returned directly to the setup UI
    } on Object catch (error) {
      if (operation == HermesManagementOperation.refresh) {
        _remoteIsFresh = false;
      }
      return Future.value(
        _recordResult(
          _resultForError(
            operation: operation,
            target: target,
            error: error,
            mutation: false,
          ),
        ),
      );
    }
    final keepAlive = ref.keepAlive();
    _activeOperation = operation;
    _activeTarget = target;
    _operationRepository = remote;
    _publish();
    recordHermesManagementEvent(
      LogEvents.apiHermesManagementStarted,
      fields: {
        'operation': LogValue.name(operation),
        if (target != null)
          'gatewayRef': LogValue.ref(LogRef.gateway(target.gatewayId)),
      },
    );
    return _completeOperation(
      lease: lease,
      remote: remote,
      releaseKeepAlive: keepAlive.close,
      operation: operation,
      target: target,
      body: body,
    );
  }

  Future<HermesManagementResult> _completeOperation({
    required HermesManagementRemoteOperation lease,
    required HermesManagementRemoteRepository remote,
    required void Function() releaseKeepAlive,
    required HermesManagementOperation operation,
    required HermesManagementTarget? target,
    required Future<HermesManagementResult> Function(
      HermesManagementRemoteOperation lease,
      HermesManagementRemoteRepository remote,
    )
    body,
  }) async {
    final elapsed = Stopwatch()..start();
    HermesManagementResult result;
    try {
      result = await body(lease, remote);
      // log-hygiene: ignore the bounded result is returned directly to the setup UI
    } on Object catch (error) {
      _logManagementError(operation, error, 'operation');
      result = _resultForError(
        operation: operation,
        target: target,
        error: error,
        mutation: false,
      );
    } finally {
      lease.close();
      _activeOperation = null;
      _activeTarget = null;
      _operationRepository = null;
    }
    recordHermesManagementEvent(
      switch (result.outcome) {
        HermesManagementOutcome.applied ||
        HermesManagementOutcome.appliedRefreshPending ||
        HermesManagementOutcome.alreadyAbsent =>
          LogEvents.apiHermesManagementOk,
        _ => LogEvents.apiHermesManagementDegraded,
      },
      fields: {
        'operation': LogValue.name(operation),
        'outcome': LogValue.name(result.outcome),
        if (target != null)
          'gatewayRef': LogValue.ref(LogRef.gateway(target.gatewayId)),
        if (result.problem != null) 'problem': LogValue.name(result.problem!),
        'elapsedMs': LogValue.elapsed(elapsed.elapsed),
        'gatewayCount': LogValue.count(_composeState().gateways.length),
      },
    );
    if (_isCurrentRepository(remote)) _lastResult = result;
    _publish();
    releaseKeepAlive();
    return result;
  }

  Future<_RefreshAttempt> _refreshOnce(
    HermesManagementRemoteOperation lease,
    HermesManagementRemoteRepository remote,
  ) async {
    try {
      final observed = await lease.refresh();
      // A session observation during local projection is newer than this read.
      final sessionTopologyRevision = _namedSessionTopologyRevision;
      if (!_isCurrentRepository(remote)) {
        return const _RefreshAttempt(
          error: HermesManagementRepositoryException(
            HermesManagementRepositoryFailure.ownershipBlocked,
          ),
        );
      }
      final visible = await hermesManagementVisibleGatewayIds(
        ref.read(hermesE2eGatewayStoreProvider),
        observed.gateways.map((gateway) => gateway.gatewayId),
      );
      final visibleGateways = observed.gateways
          .where((gateway) => visible.contains(gateway.gatewayId))
          .toList(growable: false);
      final topology = HermesRemoteManagementTopology(
        visibleGateways,
        unreadableGatewayIds: observed.unreadableGatewayIds,
        gatewayListIsComplete: observed.gatewayListIsComplete,
        allReadableGatewaysVisible:
            observed.isComplete &&
            visibleGateways.length == observed.gateways.length,
      );
      if (!_isCurrentRepository(remote)) {
        return const _RefreshAttempt(
          error: HermesManagementRepositoryException(
            HermesManagementRepositoryFailure.ownershipBlocked,
          ),
        );
      }
      ref
          .read(hermesPairingAnalyticsProvider)
          .observed(topology.gateways.map((gateway) => gateway.gatewayId));
      _lastRemote = topology;
      _remoteIsFresh = true;
      _sessionTopologyRevisionAtRemoteRead = sessionTopologyRevision;
      _lastRemoteObservation = ref.read(hermesManagementNowProvider)().toUtc();
      _observeEnrollment(topology);
      _publish();
      return _RefreshAttempt(topology: topology, observedTopology: observed);
      // log-hygiene: ignore the failed refresh becomes visible freshness and a bounded UI result
    } on Object catch (error) {
      _logManagementError(
        _activeOperation ?? HermesManagementOperation.refresh,
        error,
        'retained_after_refresh_error',
      );
      if (_isCurrentRepository(remote)) {
        _remoteIsFresh = false;
        _publish();
      }
      return _RefreshAttempt(error: error);
    }
  }

  void _logManagementError(
    HermesManagementOperation operation,
    Object error,
    String reason,
  ) {
    recordHermesManagementEvent(
      _problemFor(error) == HermesManagementProblem.timedOut
          ? LogEvents.apiHermesManagementTimedOut
          : LogEvents.apiHermesManagementDegraded,
      fields: {
        'operation': LogValue.name(operation),
        'reason': LogValue.token(reason),
        if (_activeTarget != null)
          'gatewayRef': LogValue.ref(LogRef.gateway(_activeTarget!.gatewayId)),
        'problem': LogValue.name(_problemFor(error)),
        'errorCode': LogValue.errorCode(
          error is LoggableError
              ? error.errorCode
              : AppErrorCode.apiUnclassified,
        ),
        'errorRuntimeType': LogValue.errorType(error),
        'gatewayCount': LogValue.count(_composeState().gateways.length),
        if (error is HermesRelayTransportException)
          'requestStage': LogValue.name(error.requestStage),
        if (error is HermesRelayTransportException && error.statusCode != null)
          'statusCode': LogValue.number(error.statusCode!),
      },
    );
  }

  Future<bool> _synchronizeOnce(
    HermesManagementRemoteOperation lease,
    HermesManagementRemoteRepository remote,
  ) async {
    if (!_isCurrentRepository(remote)) return false;
    final synchronized = await lease.synchronizeRuntime();
    return synchronized && _isCurrentRepository(remote);
  }

  void _installEnrollmentResult({
    required _MutationKind kind,
    required Object? response,
    required Object? error,
    required int? setupGeneration,
  }) {
    if (kind != _MutationKind.enrollment ||
        setupGeneration != _setupGeneration) {
      return;
    }
    if (response is HermesRemoteEnrollmentCode && error == null) {
      _expiryTimer?.cancel();
      _expiryTimer = null;
      _enrollmentBaseline = _freshCompleteGatewayIds();
      final now = ref.read(hermesManagementNowProvider)().toUtc();
      final expiresAt = response.expiresAt.toUtc();
      if (!expiresAt.isAfter(now)) {
        _enrollment = HermesEnrollmentState.expired(expiresAt: expiresAt);
        _publish();
        return;
      }
      _enrollment = HermesEnrollmentState.active(
        code: response.code,
        expiresAt: expiresAt,
      );
      final generation = _setupGeneration;
      _expiryTimer = ref.read(hermesManagementTimerFactoryProvider)(
        expiresAt.difference(now),
        () {
          if (generation != _setupGeneration) return;
          _expiryTimer = null;
          _enrollment = HermesEnrollmentState.expired(expiresAt: expiresAt);
          _publish();
        },
      );
    } else if (_isDefiniteLocalAdmissionBlock(error)) {
      return;
    } else if (error == null || _isUncertainMutationError(error)) {
      _expiryTimer?.cancel();
      _expiryTimer = null;
      _enrollmentBaseline = null;
      _enrollment = const HermesEnrollmentState.issuanceUnknown();
    } else {
      return;
    }
    _publish();
  }

  /// Ids of the last read, only when it is fresh and lists every gateway; a
  /// cold cache could miss an existing agent and later report it as new.
  Set<String>? _freshCompleteGatewayIds() {
    final remote = _lastRemote;
    if (remote == null || !_remoteIsFresh || !remote.gatewayListIsComplete) {
      return null;
    }
    return {
      ...remote.unreadableGatewayIds,
      for (final gateway in remote.gateways) gateway.gatewayId,
    };
  }

  /// Moves a waiting or expired code forward once a fresh, complete read
  /// shows an agent that was not listed at issuance.
  void _observeEnrollment(HermesRemoteManagementTopology topology) {
    final status = _enrollment.status;
    if (status != HermesEnrollmentStatus.active &&
        status != HermesEnrollmentStatus.expired &&
        status != HermesEnrollmentStatus.enrolled) {
      return;
    }
    if (!topology.gatewayListIsComplete) return;
    final baseline = _enrollmentBaseline;
    if (baseline == null) {
      // The first complete read after a cold-cache issuance is the baseline.
      _enrollmentBaseline = _freshCompleteGatewayIds();
      return;
    }
    var enrolled = false;
    for (final gateway in topology.gateways) {
      if (baseline.contains(gateway.gatewayId) || _retired(gateway.gatewayId)) {
        continue;
      }
      if (gateway.connected) {
        _expiryTimer?.cancel();
        _expiryTimer = null;
        _enrollment = const HermesEnrollmentState.connected();
        return;
      }
      enrolled = true;
    }
    if (enrolled) {
      // The code is used, so "expired" would no longer be true.
      _expiryTimer?.cancel();
      _expiryTimer = null;
      _enrollment = const HermesEnrollmentState.enrolled();
    }
  }

  bool _isCurrentRepository(HermesManagementRemoteRepository remote) =>
      ref.mounted &&
      identical(ref.read(hermesManagementRemoteRepositoryProvider), remote);

  Future<HermesManagementResult> _invalidInput(
    HermesManagementOperation operation,
    HermesManagementTarget? target,
  ) => Future.value(
    _recordResult(
      HermesManagementResult(
        outcome: HermesManagementOutcome.rejected,
        operation: operation,
        target: target,
        problem: HermesManagementProblem.invalidInput,
      ),
    ),
  );

  HermesManagementResult _busy(
    HermesManagementOperation operation,
    HermesManagementTarget? target,
  ) => HermesManagementResult(
    outcome: HermesManagementOutcome.busy,
    operation: operation,
    target: target,
  );

  HermesManagementResult _blocked(
    HermesManagementOperation operation,
    HermesManagementTarget? target,
  ) => HermesManagementResult(
    outcome: HermesManagementOutcome.blocked,
    operation: operation,
    target: target,
    problem: switch (_access) {
      HermesManagementAccess.signedOut =>
        HermesManagementProblem.unauthenticated,
      HermesManagementAccess.accountDeleting =>
        HermesManagementProblem.accountDeleting,
      HermesManagementAccess.offline =>
        HermesManagementProblem.networkUnavailable,
      _ => HermesManagementProblem.temporarilyUnavailable,
    },
  );

  HermesManagementResult _resultForError({
    required HermesManagementOperation operation,
    required Object error,
    required bool mutation,
    HermesManagementTarget? target,
  }) {
    final repositoryFailure = error is HermesManagementRepositoryException
        ? error.failure
        : null;
    final blocked = repositoryFailure != null;
    final uncertain = mutation && _isUncertainMutationError(error);
    return HermesManagementResult(
      outcome: blocked
          ? HermesManagementOutcome.blocked
          : uncertain
          ? HermesManagementOutcome.unknown
          : HermesManagementOutcome.rejected,
      operation: operation,
      target: target,
      problem: mutation ? _problemFor(error) : _refreshProblemFor(error),
      retryAfter: _retryAfter(error),
    );
  }

  HermesManagementProblem _refreshProblemFor(Object error) {
    final problem = _problemFor(error);
    // Item-level 404s are reconciled by the repository. A remaining 404 is a
    // failed collection observation, with no selected item to report missing.
    return problem == HermesManagementProblem.notFound
        ? HermesManagementProblem.temporarilyUnavailable
        : problem;
  }

  HermesManagementProblem _problemFor(Object error) {
    if (error is HermesManagementResponseWithoutAuthority) {
      return _problemFor(HermesManagementRepositoryException(error.failure));
    }
    if (error is HermesManagementRepositoryException) {
      return switch (error.failure) {
        HermesManagementRepositoryFailure.accountDeleting =>
          HermesManagementProblem.accountDeleting,
        HermesManagementRepositoryFailure.recoveryBlocked =>
          HermesManagementProblem.recoveryBlocked,
        HermesManagementRepositoryFailure.ownershipBlocked =>
          HermesManagementProblem.unauthenticated,
        HermesManagementRepositoryFailure.departureFenced ||
        HermesManagementRepositoryFailure.runtimeUnavailable =>
          HermesManagementProblem.temporarilyUnavailable,
      };
    }
    if (error is HermesRelayWireException) {
      return HermesManagementProblem.invalidResponse;
    }
    if (error is HermesRelayTransportException) {
      final codeProblem = switch (error.code) {
        HermesRelayErrorCode.accountDeleting =>
          HermesManagementProblem.accountDeleting,
        HermesRelayErrorCode.gatewayQuotaExceeded =>
          HermesManagementProblem.gatewayQuota,
        HermesRelayErrorCode.pendingEnrollmentQuotaExceeded =>
          HermesManagementProblem.pendingCodeQuota,
        HermesRelayErrorCode.channelQuotaExceeded =>
          HermesManagementProblem.channelQuota,
        HermesRelayErrorCode.rateLimited => HermesManagementProblem.rateLimited,
        HermesRelayErrorCode.parentArchived =>
          HermesManagementProblem.parentArchived,
        HermesRelayErrorCode.channelHasChildren =>
          HermesManagementProblem.channelHasChildren,
        HermesRelayErrorCode.temporarilyUnavailable =>
          HermesManagementProblem.temporarilyUnavailable,
        _ => null,
      };
      if (codeProblem != null) return codeProblem;
      if (error.statusCode == 404) return HermesManagementProblem.notFound;
      if (error.statusCode == 401 || error.statusCode == 403) {
        return HermesManagementProblem.unauthenticated;
      }
      if (error.statusCode == 429) {
        return HermesManagementProblem.rateLimited;
      }
      if (error.statusCode case final status?
          when status >= 500 && status <= 599) {
        return HermesManagementProblem.temporarilyUnavailable;
      }
      return switch (error.failure) {
        HermesRelayTransportFailure.unauthenticated =>
          HermesManagementProblem.unauthenticated,
        HermesRelayTransportFailure.timedOut =>
          HermesManagementProblem.timedOut,
        HermesRelayTransportFailure.networkUnavailable =>
          HermesManagementProblem.networkUnavailable,
        HermesRelayTransportFailure.remoteRejected =>
          HermesManagementProblem.remoteRejected,
      };
    }
    return HermesManagementProblem.remoteRejected;
  }

  Duration? _retryAfter(Object? error) =>
      error is HermesRelayTransportException ? error.retryAfter : null;

  bool _isUncertainMutationError(Object error) {
    if (error is HermesRelayWireException) return true;
    if (error is! HermesRelayTransportException) return true;
    return switch (error.failure) {
      HermesRelayTransportFailure.timedOut ||
      HermesRelayTransportFailure.networkUnavailable => true,
      HermesRelayTransportFailure.unauthenticated => error.statusCode != null,
      HermesRelayTransportFailure.remoteRejected =>
        error.statusCode == null ||
            error.statusCode == 408 ||
            (error.statusCode != null && error.statusCode! >= 500),
    };
  }

  bool _isDefiniteLocalAdmissionBlock(Object? error) {
    if (error is HermesRelayTransportException) {
      return error.failure == HermesRelayTransportFailure.unauthenticated &&
          error.statusCode == null;
    }
    if (error is! HermesManagementRepositoryException) return false;
    return switch (error.failure) {
      HermesManagementRepositoryFailure.departureFenced ||
      HermesManagementRepositoryFailure.runtimeUnavailable ||
      HermesManagementRepositoryFailure.recoveryBlocked => true,
      HermesManagementRepositoryFailure.ownershipBlocked ||
      HermesManagementRepositoryFailure.accountDeleting => false,
    };
  }

  HermesManagementResult _recordResult(HermesManagementResult result) {
    _lastResult = result;
    _publish();
    return result;
  }

  void _invalidateSetup() {
    _setupGeneration++;
    _expiryTimer?.cancel();
    _expiryTimer = null;
    _enrollment = const HermesEnrollmentState.none();
    _enrollmentBaseline = null;
    _publish();
  }

  void _clearAccountScopedState() {
    _invalidateConfirmationScope();
    _lastRemote = null;
    _revokedGateways.clear();
    _remoteIsFresh = false;
    _cached = HermesCachedManagementTopology(const []);
    _lastResult = null;
    _lastRemoteObservation = null;
    _invalidateSetup();
  }

  void _invalidateConfirmationScope() {
    _confirmationScope = null;
  }

  void _publish() {
    if (!ref.mounted) return;
    state = _composeState();
  }

  HermesManagementState _composeState() {
    final remote = _lastRemote;
    final agents = _agents;
    // Separate from the cache flag, which its own listener sets back to true.
    final gateways = !_cacheReady || !_marksReady
        ? <HermesManagementGatewayRow>[]
        : remote == null
        ? _coldGateways(_cached, agents)
        : [
            ..._mergeRemote(remote, _cached),
            ..._coldGateways(
              _cached,
              agents,
              listed: {for (final g in remote.gateways) g.gatewayId},
              remote: remote,
            ),
          ];
    final freshness = remote != null
        ? (_remoteIsFresh
              ? HermesTopologyFreshness.freshRemote
              : HermesTopologyFreshness.lastKnownRemote)
        : gateways.isEmpty
        ? HermesTopologyFreshness.none
        : HermesTopologyFreshness.coldLocal;
    final operationIsCurrent = identical(
      _operationRepository,
      _ownedRepository,
    );
    return HermesManagementState(
      access: _access,
      freshness: freshness,
      gateways: gateways
          .where(
            (gateway) =>
                !_retired(gateway.gatewayId) &&
                // A connected agent shows, even with a stale mark.
                (gateway.connected == true ||
                    !agents.removed(gateway.gatewayId)),
          )
          .toList(growable: false),
      activeOperation: operationIsCurrent ? _activeOperation : null,
      activeTarget: operationIsCurrent ? _activeTarget : null,
      enrollment: _enrollment,
      lastResult: _lastResult,
      lastSuccessfulRemoteObservationTime: _lastRemoteObservation,
      hasConfirmedEmptyGatewayList:
          _activeOperation != HermesManagementOperation.refresh &&
          _remoteIsFresh &&
          _sessionTopologyRevisionAtRemoteRead ==
              _namedSessionTopologyRevision &&
          remote != null &&
          remote.isComplete &&
          remote.gateways.isEmpty,
      // Every operation refreshes the topology, so a running one without a
      // remote snapshot yet means the cold rows are about to be replaced.
      checkingRemoteStatus:
          operationIsCurrent && _activeOperation != null && remote == null,
    );
  }
}

enum _MutationKind {
  enrollment,
  create,
  rename,
  archive,
  deleteChannel,
  revokeGateway,
}

final class _RefreshAttempt {
  const _RefreshAttempt({this.topology, this.observedTopology, this.error});

  final HermesRemoteManagementTopology? topology;

  // Deletion reconciliation uses relay evidence before local visibility filters.
  final HermesRemoteManagementTopology? observedTopology;
  final Object? error;
}

bool _validId(String value) => value.isNotEmpty && value.runes.length <= 200;

bool _validDisplayName(String value) => isValidHermesChannelDisplayName(value);

bool _responseConfirms({
  required _MutationKind kind,
  required Object? response,
  required HermesManagementTarget? target,
  required String? requestedName,
  required bool? requestedArchived,
}) => switch (kind) {
  _MutationKind.enrollment =>
    response is HermesRemoteEnrollmentCode && response.code.isNotEmpty,
  _MutationKind.create =>
    response is HermesRemoteManagementChannel &&
        response.gatewayId == target?.gatewayId &&
        response.channelId.isNotEmpty &&
        response.displayName == requestedName,
  _MutationKind.rename =>
    response is HermesRemoteManagementChannel &&
        response.gatewayId == target?.gatewayId &&
        response.channelId == target?.channelId &&
        response.displayName == requestedName,
  _MutationKind.archive =>
    response is HermesRemoteManagementChannel &&
        response.gatewayId == target?.gatewayId &&
        response.channelId == target?.channelId &&
        response.archived == requestedArchived,
  _MutationKind.deleteChannel ||
  _MutationKind.revokeGateway => response == null,
};

bool _deleteWasAlreadyAbsent(
  _MutationKind kind,
  Object? error,
  HermesRemoteManagementTopology? topology,
  HermesManagementTarget? target,
) {
  if (kind != _MutationKind.deleteChannel &&
      kind != _MutationKind.revokeGateway) {
    return false;
  }
  if (error is HermesRelayTransportException && error.statusCode == 404) {
    return true;
  }
  if (error == null || topology == null || target == null) return false;
  final gateway = _findGateway(topology, target.gatewayId);
  if (gateway == null) {
    return topology.gatewayListIsComplete &&
        !topology.unreadableGatewayIds.contains(target.gatewayId);
  }
  if (kind == _MutationKind.revokeGateway) return false;
  return gateway.channels.every(
    (channel) => channel.channelId != target.channelId,
  );
}

bool _patchWasObserved({
  required _MutationKind kind,
  required HermesRemoteManagementTopology? topology,
  required HermesManagementTarget? target,
  required String? requestedName,
  required bool? requestedArchived,
}) {
  if (topology == null || target?.channelId == null) return false;
  if (kind != _MutationKind.rename && kind != _MutationKind.archive) {
    return false;
  }
  final gateway = _findGateway(topology, target!.gatewayId);
  if (gateway == null) return false;
  HermesRemoteManagementChannel? match;
  for (final channel in gateway.channels) {
    if (channel.channelId == target.channelId) {
      match = channel;
      break;
    }
  }
  if (match == null) return false;
  return switch (kind) {
    _MutationKind.rename => match.displayName == requestedName,
    _MutationKind.archive => match.archived == requestedArchived,
    _ => false,
  };
}

HermesRemoteManagementGateway? _findGateway(
  HermesRemoteManagementTopology topology,
  String gatewayId,
) {
  for (final gateway in topology.gateways) {
    if (gateway.gatewayId == gatewayId) return gateway;
  }
  return null;
}

/// Saved agents without readable remote rows, using their cached channels.
List<HermesManagementGatewayRow> _coldGateways(
  HermesCachedManagementTopology cached,
  HermesDeviceAgents agents, {
  Set<String> listed = const {},
  HermesRemoteManagementTopology? remote,
}) => [
  for (final gateway in cached.gateways)
    if (!listed.contains(gateway.gatewayId))
      if (_coldState(agents, gateway, remote) case final state?)
        _coldGateway(gateway, switch (state) {
          HermesDeviceAgentState.online => true,
          HermesDeviceAgentState.offline => false,
          _ => null,
        }),
];

/// The card state of one saved agent, or null when it has no cold card.
HermesDeviceAgentState? _coldState(
  HermesDeviceAgents agents,
  HermesCachedManagementGateway gateway,
  HermesRemoteManagementTopology? remote,
) {
  final unreadable =
      remote?.unreadableGatewayIds.contains(gateway.gatewayId) ?? false;
  if (!agents.rules(gateway.gatewayId)) {
    return remote == null || unreadable || !remote.gatewayListIsComplete
        ? HermesDeviceAgentState.unknown
        : null;
  }
  final state = agents.legacyState(
    gateway.gatewayId,
    switch (gateway.availability) {
      HermesManagementGatewayAvailability.available =>
        HermesGatewayAvailability.available,
      HermesManagementGatewayAvailability.unavailable =>
        HermesGatewayAvailability.unavailable,
      HermesManagementGatewayAvailability.unknown =>
        HermesGatewayAvailability.unknown,
    },
  );
  if (state != HermesDeviceAgentState.hidden) return state;
  return unreadable ? HermesDeviceAgentState.offline : null;
}

HermesManagementGatewayRow _coldGateway(
  HermesCachedManagementGateway gateway,
  bool? connected,
) => HermesManagementGatewayRow(
  gatewayId: gateway.gatewayId,
  availability: gateway.availability,
  connected: connected,
  serverCreatedAt: null,
  recoveryBlocked: gateway.recoveryBlocked,
  channels: gateway.channels
      .map(
        (channel) => HermesManagementChannelRow(
          gatewayId: channel.gatewayId,
          channelId: channel.channelId,
          displayName: channel.displayName,
          availability: channel.availability,
          archived: switch (channel.availability) {
            HermesManagementChannelAvailability.available => false,
            HermesManagementChannelAvailability.archived => true,
            _ => null,
          },
          home: null,
          serverCreatedAt: null,
          localConversationId: channel.localConversationId,
        ),
      )
      .toList(growable: false),
);

List<HermesManagementGatewayRow> _mergeRemote(
  HermesRemoteManagementTopology remote,
  HermesCachedManagementTopology cached,
) {
  final cachedGateways = {
    for (final gateway in cached.gateways) gateway.gatewayId: gateway,
  };
  return remote.gateways
      .map((gateway) {
        final cachedGateway = cachedGateways[gateway.gatewayId];
        final cachedChannels = {
          for (final channel in cachedGateway?.channels ?? const [])
            channel.channelId: channel,
        };
        return HermesManagementGatewayRow(
          gatewayId: gateway.gatewayId,
          availability: HermesManagementGatewayAvailability.available,
          connected: gateway.connected,
          serverCreatedAt: gateway.createdAt,
          recoveryBlocked: cachedGateway?.recoveryBlocked ?? false,
          channels: gateway.channels
              .map(
                (channel) => HermesManagementChannelRow(
                  gatewayId: channel.gatewayId,
                  channelId: channel.channelId,
                  displayName: channel.displayName,
                  availability: channel.archived
                      ? HermesManagementChannelAvailability.archived
                      : HermesManagementChannelAvailability.available,
                  archived: channel.archived,
                  home: channel.home,
                  serverCreatedAt: channel.createdAt,
                  localConversationId:
                      cachedChannels[channel.channelId]?.localConversationId,
                ),
              )
              .toList(growable: false),
        );
      })
      .toList(growable: false);
}

/// Reports a failed copy of a Hermes setup command. Presentation may not import
/// the logging services, so the event lives here with the rest of the setup flow.
void reportHermesSetupCopyFailure(Object error, StackTrace stackTrace) =>
    reportActionFailure(
      event: LogEvents.uiHermesSetupCopyFailed,
      errorCode: AppErrorCode.clipboardWriteFailed,
      error: error,
      stackTrace: stackTrace,
    );
