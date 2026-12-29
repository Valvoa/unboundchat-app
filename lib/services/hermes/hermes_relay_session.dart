// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' show DioException;
import 'package:uuid/uuid.dart';
import 'package:crypto/crypto.dart' as crypto;

import '../../core/async/bounded.dart';
import '../../shared/providers/connectivity_monitor.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/database/database.dart' show HermesConversationMutationData;
import '../../core/database/tables.dart'
    show
        HermesOutboxReasonCode,
        HermesRecoveryState,
        HermesMediaCancelState,
        HermesMediaTransferState;
import '../../features/hermes/hermes_messenger.dart';
import '../../features/hermes/hermes_conversation_repository.dart';
import '../../features/hermes/hermes_conversation_address.dart';
import 'dart:convert';
import '../../features/hermes/hermes_media.dart';
import '../../features/hermes/hermes_interactive_messenger.dart';
import '../../features/hermes/hermes_prompt.dart' show hermesShownAnswerRetry;
import '../../features/hermes/hermes_recovery.dart';
import '../../features/hermes/hermes_rich_message.dart';
import '../../features/hermes/hermes_transient_status.dart';
import '../sync/sync_identity_guard.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_event.dart';
import '../logging/log_events/api_events.dart' show HermesSocketRetireCause;
import '../logging/log_fields.dart';
import 'hermes_relay_capabilities.dart';
import 'hermes_relay_client.dart';
import 'hermes_relay_session_diagnostics.dart';
import 'hermes_relay_conversation_readiness.dart';
import 'relay_session/src/hermes_push_registrar.dart';
import 'relay_session/src/hermes_media_transfer_coordinator.dart';

import 'hermes_relay_media.dart';
import 'hermes_relay_live.dart';
import 'hermes_relay_protocol.dart';
import 'hermes_relay_reachability.dart';
import 'hermes_relay_wire.dart';
import 'hermes_transfer_admission.dart';

import 'relay_session/src/gateway_session.dart';
import 'relay_session/src/hermes_outbox_trace.dart';
import 'relay_session/src/relay_session_context.dart';
import 'relay_session/src/hermes_topology_scheduler.dart';

export '../logging/log_events/api_events.dart' show HermesSocketRetireCause;
export 'relay_session/hermes_relay_interactions.dart';
export 'relay_session/src/hermes_push_registrar.dart'
    show HermesPushTokenSource, HermesRegistrationCallback;

import 'relay_session/src/hermes_outbox_pump.dart';
part 'hermes_relay_outbox_trace.dart';
part 'hermes_relay_conversation_session.dart';
part 'hermes_relay_root_bootstrap.dart';
part 'hermes_relay_transfer_session.dart';
part 'hermes_relay_session_state.dart';
part 'hermes_relay_media_session.dart';
part 'hermes_relay_recovery.dart';
part 'hermes_relay_interactions.dart';
part 'hermes_relay_reconnect.dart';

enum HermesRelaySessionFailure { remoteWork, identityChanged, malformedState }

/// What a session tells its owner outside any pass: the gateway ids each
/// applied topology snapshot's relay list named, with those of them the list
/// reported connected, and each start or [HermesRelaySession.synchronizeNow]
/// that finished on a usable account.
typedef HermesRelaySessionSignals = ({
  void Function(Set<String> namedGatewayIds, Set<String> connectedGatewayIds)
  topologyApplied,
  void Function() synchronized,
});

/// Owns live relay topology, catch-up, outbox, reconnect, and push-token work.
final class HermesRelaySession implements HermesInteractiveMessenger {
  HermesRelaySession({
    required HermesMessengerRepository repository,
    required HermesRelayTransport relay,
    required SyncIdentityGuard identityGuard,
    List<Duration> reconnectDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
    ],
    List<Duration> pushRetryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 16),
      Duration(seconds: 30),
    ],
    Duration pushSourceReadTimeout = const Duration(seconds: 15),
    Duration interactionRequestTimeout = _hermesInteractionRequestTimeout,
    Duration topologyRefreshInterval = const Duration(minutes: 5),
    List<Duration> outboxRetryDelays = const [
      Duration(seconds: 1),
      Duration(seconds: 2),
      Duration(seconds: 4),
      Duration(seconds: 8),
      Duration(seconds: 16),
      Duration(seconds: 30),
      Duration(minutes: 1),
      Duration(minutes: 2),
      Duration(minutes: 5),
    ],
    int maxConcurrentOutboxCalls = 4,
    DateTime Function()? now,
    HermesAccountAuthority? accountAuthority,
    HermesMediaVaultPort? mediaVault,
    Set<HermesRelayProtocolCapability> acceptedCapabilities =
        hermesRelaySupportedCapabilities,
    FutureOr<void> Function()? onAuthorizationRejected,
    void Function()? onAccountDeleting,
    HermesRegistrationCallback? onRegistrationChanged,
    HermesTransientStatusSink? transientStatusSink,
    String Function()? interactionIdGenerator,
    Duration unreachableReconnectCap = const Duration(seconds: 4),
    Duration failureSummaryInterval = const Duration(minutes: 5),
    HermesRelayTimerFactory? timerFactory,
    HermesRelaySessionSignals? signals,
  }) : _signals = signals,
       _mediaVault = mediaVault,
       _acceptedCapabilities = Set.unmodifiable(acceptedCapabilities),
       _repository = repository,
       _relay = relay,
       _identityGuard = identityGuard,
       _reconnectDelays = List.unmodifiable(reconnectDelays),
       _interactionRequestTimeout = interactionRequestTimeout,
       _now = now ?? DateTime.now,
       _accountAuthority = accountAuthority ?? HermesAccountAuthority(),
       _onAuthorizationRejected = onAuthorizationRejected,
       _onAccountDeleting = onAccountDeleting,
       _transientStatusSink = transientStatusSink,
       _interactionIdGenerator = interactionIdGenerator ?? const Uuid().v4,
       _unreachableReconnectCap = unreachableReconnectCap,
       _timer = timerFactory ?? hermesRelayRealTimer,
       _mediaSummaryInterval = failureSummaryInterval {
    _outbox = HermesOutboxPump(
      context: _context,
      retryDelays: outboxRetryDelays,
      maxConcurrentCalls: maxConcurrentOutboxCalls,
      accountAuthority: _accountAuthority,
      timerFactory: _timer,
      verifyFailureOwnership: _verifyFailureOwnership,
      driveConversationMutations: _driveConversationMutations,
      handleWorkFailure: _handleWorkFailure,
      noteGatewayTransportFailure: _noteGatewayTransportFailure,
      scheduleReconnect: (state) =>
          _scheduleReconnect(state, afterFailure: true),
      beginTransferAttempt: _beginTransferAttempt,
      sendMediaOutbox: _sendMediaOutbox,
      finishLoggedOutboxAttempt: _finishLoggedOutboxAttempt,
      isAccountDeleting: _isAccountDeleting,
      handleAuthorizationRejection: _handleAuthorizationRejection,
      handleAccountDeleting: _handleAccountDeleting,
      recordChannelLoss: _recordChannelLoss,
      nudgeTopology: _nudgeTopology,
      handlePeriodicTopologyFailure: _handlePeriodicTopologyFailure,
    );
    _pushRegistrar = HermesPushRegistrar(
      context: _context,
      retryDelays: pushRetryDelays,
      sourceReadTimeout: pushSourceReadTimeout,
      onRegistrationChanged: onRegistrationChanged,
    );
    if (reconnectDelays.isEmpty ||
        reconnectDelays.any((delay) => delay.isNegative)) {
      throw ArgumentError.value(reconnectDelays, 'reconnectDelays');
    }
    if (pushRetryDelays.isEmpty ||
        pushRetryDelays.any((delay) => delay.isNegative)) {
      throw ArgumentError.value(pushRetryDelays, 'pushRetryDelays');
    }
    if (pushSourceReadTimeout <= Duration.zero ||
        pushSourceReadTimeout > const Duration(minutes: 1)) {
      throw ArgumentError.value(pushSourceReadTimeout, 'pushSourceReadTimeout');
    }
    if (interactionRequestTimeout <= Duration.zero ||
        interactionRequestTimeout > const Duration(minutes: 1)) {
      throw ArgumentError.value(
        interactionRequestTimeout,
        'interactionRequestTimeout',
      );
    }
    _topology = HermesTopologyScheduler(
      context: _context,
      topologyRefreshInterval: topologyRefreshInterval,
      isAccountDeleting: _isAccountDeleting,
      retireAccountDeletingGateways: _retireAccountDeletingGateways,
      handleAuthorizationRejection: _handleAuthorizationRejection,
      registerGatewayForTopology: _registerGatewayForTopology,
      retireAccountDeletingGateway: _retireAccountDeletingGateway,
      externalGatewayWorkIsCurrent: _externalGatewayWorkIsCurrent,
      isOptionalEnrichmentFailure: _isOptionalEnrichmentFailure,
      retireGateway: _retireGateway,
      refreshConversations: _refreshConversations,
      failureFor: _failureFor,
      noteGatewayTransportFailure: _noteGatewayTransportFailure,
      scheduleReconnect: _scheduleReconnect,
      recoverGatewayLocked: _recoverGatewayLocked,
      nudge: _nudge,
      // Sending a text must not start the pending conversation changes.
      releaseParked: (state) => _outbox.wakeConnectedOutbox(
        state,
        scanConversationMutations: () => _resumeConnectedOutbox(state),
      ),
      nudgePush: (state) => _pushRegistrar.nudge(state),
      finishGatewayRecoveryResult: _finishGatewayRecoveryResult,
      clearTransientGateway: _clearTransientGateway,
      handleSocketFailure: _handleSocketFailure,
      gatewayPersistenceIsCurrent: _gatewayPersistenceIsCurrent,
      attachSocket: _attachSocket,
      publishConversationReadiness: _publishConversationReadiness,
      handlePeriodicTopologyFailure: _handlePeriodicTopologyFailure,
      bestEffort: _bestEffort,
      onTopologyApplied: signals?.topologyApplied,
    );
    if (topologyRefreshInterval <= Duration.zero ||
        topologyRefreshInterval > const Duration(days: 1)) {
      throw ArgumentError.value(
        topologyRefreshInterval,
        'topologyRefreshInterval',
      );
    }
    if (outboxRetryDelays.isEmpty ||
        outboxRetryDelays.any((delay) => delay.isNegative)) {
      throw ArgumentError.value(outboxRetryDelays, 'outboxRetryDelays');
    }
    if (maxConcurrentOutboxCalls < 1 || maxConcurrentOutboxCalls > 4) {
      throw ArgumentError.value(
        maxConcurrentOutboxCalls,
        'maxConcurrentOutboxCalls',
      );
    }
    if (unreachableReconnectCap <= Duration.zero) {
      throw ArgumentError.value(
        unreachableReconnectCap,
        'unreachableReconnectCap',
      );
    }
  }

  /// `synchronized` is never called after a failure; `topologyApplied` goes
  /// to the scheduler, which applies the snapshots.
  final HermesRelaySessionSignals? _signals;
  final HermesMediaVaultPort? _mediaVault;
  final Set<HermesRelayProtocolCapability> _acceptedCapabilities;
  final Duration _unreachableReconnectCap;
  final HermesRelayTimerFactory _timer;

  /// The OS cuts background network access. Live reconnects and optional loops
  /// wait for the foreground instead of spinning on failed requests.
  bool _liveSuspended = false;
  final _conversationReadiness = HermesRelayConversationReadiness();
  StreamSubscription<String>? _committedDeleteSubscription;
  final _pendingDeleteWakes = <String>{};
  String _lifecycleState = 'unknown';
  final HermesMessengerRepository _repository;
  final HermesRelayTransport _relay;
  final SyncIdentityGuard _identityGuard;
  final List<Duration> _reconnectDelays;
  final Duration _interactionRequestTimeout;
  final DateTime Function() _now;
  final HermesAccountAuthority _accountAuthority;
  final FutureOr<void> Function()? _onAuthorizationRejected;
  final void Function()? _onAccountDeleting;
  final HermesTransientStatusSink? _transientStatusSink;
  final String Function() _interactionIdGenerator;
  final Map<String, GatewaySession> _gateways = {};
  final Map<String, Future<void>> _retiringGateways = {};
  final Set<Future<void>> _ownedWork = {};
  final Set<String> _unavailableGatewayIds = {};
  HermesRelayVersionedTransport? _versionedRelay;
  HermesRelayProtocolDescriptor? _protocolDescriptor;
  HermesRecoveryRepository? _recoveryRepository;
  bool _accountUnavailable = false;
  bool _accountTerminalObserved = false;
  bool _authorizationRejected = false;

  Future<void>? _cleanupWork;
  final _rootBootstrapWork = <String, Future<void>>{};
  Future<void>? _disposeWork;
  String? _localDeviceId;
  bool _disposed = false;
  bool _started = false;

  final Duration _mediaSummaryInterval;
  late final _media = HermesMediaTransferCoordinator(
    context: _context,
    runCancellations: _runMediaCancellations,
    timerFactory: _timer,
    failureSummaryInterval: _mediaSummaryInterval,
  );
  late final HermesOutboxPump _outbox;
  late final HermesPushRegistrar _pushRegistrar;
  late final HermesTopologyScheduler _topology;
  int get _topologyRevision => _topology.revision;
  bool get _topologyRerun => _topology.rerun;
  set _topologyRerun(bool value) => _topology.rerun = value;

  late final _context = RelaySessionContext(
    disposed: () => _disposed,
    accountTerminalObserved: () => _accountTerminalObserved,
    authorityTerminal: () => _accountAuthority.terminal,
    authorizationRejected: () => _authorizationRejected,
    authorityAuthorizationRejected: () =>
        _accountAuthority.authorizationRejected,
    versionedRelay: () => _versionedRelay,
    requireOwnedAuthenticatedPartition:
        _identityGuard.requireOwnedAuthenticatedPartition,
    mediaAccountUnavailable: () => _accountUnavailable,
    liveSuspended: () => _liveSuspended,
    accountUsable: () =>
        !_accountUnavailable &&
        !_accountTerminalObserved &&
        !_accountAuthority.terminal &&
        !_authorizationRejected &&
        !_accountAuthority.authorizationRejected,
    protocol: () => _protocolDescriptor,
    relay: _relay,
    repository: _repository,
    now: _now,
    track: _trackOwnedWork,
    reportError: _reportSessionError,
    liveGatewayIds: () => _gateways.keys,
    requestOutboxPass: _nudgeOutbox,
    requestTopologyPass: _requestFreshTopologyPass,
    verifyIdentity: _verifyIdentity,
    requestCleanup: _requestCleanup,
    gateways: () => _gateways.values,
    localDeviceId: () => _localDeviceId,
    recoveryRepository: () => _recoveryRepository,
    lifecycleState: () => _lifecycleState,
    gateway: (id) => _gateways[id],
    gatewayRetiring: _retiringGateways.containsKey,
    gatewayUnavailable: _unavailableGatewayIds.contains,
    publishGateway: (state) => _gateways[state.gatewayId] = state,
    trackGatewayWork: _trackGatewayWork,
    registrationIsCurrent: (state) =>
        !_accountUnavailable &&
        !_authorizationRejected &&
        _gatewayPersistenceIsCurrent(state),
    handlePushFailure: _handlePushFailure,
  );

  /// False once disposed or shut down (identity, authorization, deletion).
  bool get isActive => _started && !_context.disposed;

  HermesRelaySessionFailure? get lastFailure {
    for (final state in _gateways.values) {
      if (state.lastFailure != null) return state.lastFailure;
    }
    return null;
  }

  Future<void> start({
    required String localDeviceId,
    HermesPushTokenSource? pushTokenSource,
  }) async {
    if (_disposed || _started) {
      throw StateError('relay session is not startable');
    }
    _recordLiveSuspension(_liveSuspended);
    if (!_isUuid(localDeviceId)) {
      throw ArgumentError.value(localDeviceId, 'localDeviceId');
    }
    _started = true;
    _localDeviceId = localDeviceId;
    try {
      _verifyIdentity();
      if (pushTokenSource != null) _pushRegistrar.start(pushTokenSource);
      await _repository.recoverInterruptedOutbox();
      final interactiveRepository = _repository;
      if (interactiveRepository is HermesInteractiveMessengerRepository) {
        await (interactiveRepository as HermesInteractiveMessengerRepository)
            .recoverInterruptedPromptAnswers();
      }
      _verifyIdentity();
      if (!await _negotiateRelayProtocol()) return;
      _verifyIdentity();
      _watchCommittedDeletes();
      await _trackOwnedWork(_topology.reconcileTopology(initial: true));
      if (_topologyRerun && !_disposed) await _nudgeTopology();
      _media.startMediaCancellationWatch();
      if (_disposed) return;
      await _outbox.startWatch();
      if (_disposed) return;
      await _nudgeOutbox();
      _topology.startPeriodic();
      for (final state in _gateways.values) {
        if (state.deferredStartupMedia) {
          state.deferredStartupMedia = false;
          unawaited(_nudge(state));
        }
      }
    } on Object {
      await dispose(cause: HermesSocketRetireCause.error);
      rethrow;
    }
    _notifySynchronized();
  }

  Future<bool> declineMediaReceipt({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
  }) => _declineMediaReceipt(
    gatewayId: gatewayId,
    receiptId: receiptId,
    transferFence: transferFence,
  );

  /// Explicit recipient retrieval conserves the receipt's saved authority.
  /// It never reviews or mints onward AI permission. The old physical read,
  /// writer and raw response must settle before the exact debt epoch advances.
  Future<bool> requestRecipientHistory({
    required String gatewayId,
    required int receiptId,
    required int transferFence,
    required HermesMediaAssetVersion assetVersion,
    bool Function()? callerIsCurrent,
  }) async {
    _verifyIdentity();
    _ensureActive();
    assetVersion.validate();
    final state = _gateways[gatewayId];
    final repository = _repository;
    if (state == null || repository is! HermesMediaReceiptHistoryRepository) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    final relay = _relay;
    final request = _mediaRequest(state);
    if (relay is! HermesRelayMediaTransportOwner || request == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayEpochMismatch,
      );
    }
    final transport = (relay as HermesRelayMediaTransportOwner).media;
    final topologyRevision = state.topologyRevision;
    // A blocked receipt may request recovery; ordinary send/recovery admission
    // remains unchanged. Never replace this captured tuple after an await.
    void requireRecipientTuple({bool checkCaller = true}) {
      _verifyIdentity();
      _ensureActive();
      if (checkCaller && callerIsCurrent?.call() == false) {
        throw StateError('Original media recipient request retired');
      }
      if (_accountUnavailable ||
          !identical(_gateways[gatewayId], state) ||
          state.retired ||
          state.topologyRevision != topologyRevision ||
          !_gatewayPersistenceIsCurrent(state) ||
          state.deviceId != request.deviceId ||
          state.deviceGeneration != request.deviceGeneration ||
          state.capabilityProfile?.capabilityRevision !=
              request.capabilityRevision ||
          !identical(_protocolDescriptor, request.protocol)) {
        throw const HermesMessengerException(
          HermesMessengerFailure.gatewayEpochMismatch,
        );
      }
    }

    requireRecipientTuple();
    _media.mediaReadLeases[receiptId]?.requestCancel();
    _media.mediaWriteOperations[receiptId]?.requestCancel();
    var renewed = false;
    await _trackGatewayWork(
      state,
      state.serial
          .run(() async {
            requireRecipientTuple();
            if (_media.mediaReadLeases.containsKey(receiptId) ||
                _media.mediaWriteOperations.containsKey(receiptId)) {
              return false;
            }
            void requireSettledTuple({bool checkCaller = true}) {
              requireRecipientTuple(checkCaller: checkCaller);
              if (_media.mediaReadLeases.containsKey(receiptId) ||
                  _media.mediaWriteOperations.containsKey(receiptId)) {
                throw const HermesMessengerException(
                  HermesMessengerFailure.gatewayEpochMismatch,
                );
              }
            }

            requireSettledTuple();
            if (transport is HermesRelayMediaResponseSettlement) {
              await (transport as HermesRelayMediaResponseSettlement)
                  .joinIncomingResponses(gatewayId: gatewayId);
              requireSettledTuple();
            }
            final context = await transport.context(request);
            requireSettledTuple();
            final identity = HermesMediaRemoteIdentity(
              accountGeneration: context.accountGeneration,
              gatewayGeneration: context.gatewayGeneration,
              deviceId: context.deviceId,
              deviceGeneration: context.deviceGeneration,
            );
            final changed =
                await (repository as HermesMediaReceiptHistoryRepository)
                    .requestRecipientMediaHistory(
                      gatewayId: gatewayId,
                      receiptId: receiptId,
                      transferFence: transferFence,
                      assetVersion: assetVersion,
                      identity: identity,
                      requireCurrent: requireSettledTuple,
                    );
            // After commit the session owns recovery for this exact receipt.
            requireSettledTuple(checkCaller: !changed);
            return changed;
          })
          .then<void>((changed) {
            renewed = changed;
          }),
    );
    if (renewed) await _nudge(state);
    return renewed;
  }

  /// Rotate push authority through the existing serialized registration lane.
  void refreshPushRegistration() => _pushRegistrar.refresh();

  /// Parks live reconnects and media cancellations in background; push wakes
  /// and [synchronizeNow] continue. Resuming probes parked reconnects.
  void setLiveSuspended(bool suspended, {String? lifecycleState}) =>
      _setLiveSuspended(suspended, lifecycleState: lifecycleState);

  /// Refreshes every gateway, then sends what is queued.
  ///
  /// A [backgroundDrain] only has to send, so it leaves the gateways of
  /// [_keptByBackgroundDrain] alone and refreshes the others.
  Future<void> synchronizeNow({bool backgroundDrain = false}) async {
    _ensureActive();
    final keeps = backgroundDrain && _usesProtocolV2;
    var kept = keeps ? _backgroundDrainKept() : const <String>{};
    await _topology.nudgeTopology(
      kept: keeps ? () => kept = _backgroundDrainKept() : null,
    );
    if (keeps) await _settleKeptReconnects(kept);
    if (backgroundDrain && _disposed && _context.accountUsable) {
      throw const AsyncOperationCancelledException('owner_closed');
    }
    _ensureActive();
    // A kept gateway whose reconnect could not release its sends is nudged too,
    // but a drain asks nothing of a gateway that was told to wait meanwhile.
    final refreshed = [
      for (final state in _gateways.values)
        if ((!kept.contains(state.gatewayId) ||
                !_keptByBackgroundDrain(state)) &&
            !(keeps && state.mustWait(_now())))
          state,
    ];
    if (keeps) {
      for (final state in _gateways.values) {
        _cancelDrainFollowUp(state);
        // A healthy gateway may still lose a send after this pass.
        state.drainFollowUp = _keptByBackgroundDrain(state);
        _armDrainFollowUp(state);
      }
    }
    await Future.wait([
      ...refreshed.map(_nudge),
      ...refreshed.map(_pushRegistrar.nudge),
    ]);
    await _nudgeOutbox();
    _notifySynchronized();
  }

  /// Waits for the running reconnects of [kept] gateways.
  ///
  /// [kept] was read when the pass started. A reconnect that began since may
  /// have failed, and suspension leaves the gateway without the socket, or the
  /// retry, that would release its sends. A text queued meanwhile was never
  /// attempted, so no parked send marks the gateway: only its readiness now
  /// tells that it needs another pass.
  Future<void> _settleKeptReconnects(Set<String> kept) async {
    await Future.wait([
      for (final state in _gateways.values)
        if (state.reconnectWork case final work?
            when kept.contains(state.gatewayId))
          _bestEffortFuture(work),
    ]);
    final unready = _gateways.values.any(
      (state) =>
          kept.contains(state.gatewayId) &&
          !(state.recoveryReady && state.optionalEnrichmentReady) &&
          !_keptByBackgroundDrain(state),
    );
    if (_disposed || !unready) return;
    await _topology.nudgeTopology(kept: _backgroundDrainKept);
  }

  Set<String> _backgroundDrainKept() => {
    for (final state in _gateways.values)
      if (_keptByBackgroundDrain(state)) state.gatewayId,
  };

  /// Whether registering [state] again could only interrupt its sends or skip
  /// its reconnect backoff.
  ///
  /// Any gateway is kept until a wait the relay asked for is over. One parked
  /// for lost reachability is also kept while its reconnect is armed or running.
  /// While live sockets are suspended no reconnect attaches one, which is what
  /// releases the parked sends, so the drain has to refresh the gateway or they
  /// wait for foreground.
  bool _keptByBackgroundDrain(GatewaySession state) {
    if (state.retired || _unavailableGatewayIds.contains(state.gatewayId)) {
      return false;
    }
    if (state.mustWait(_now())) return true;
    if (_outbox.waitingForGateway(state.gatewayId)) {
      return state.reconnectWork != null ||
          state.reconnectTimer?.isActive == true;
    }
    return state.recoveryReady && state.optionalEnrichmentReady;
  }

  bool _awaitsRecovery(GatewaySession state) =>
      !state.recoveryReady ||
      !state.optionalEnrichmentReady ||
      _outbox.waitingForGateway(state.gatewayId);

  /// Schedules the one pass a background drain still owes [state] once it can no
  /// longer send, for when any wait the relay asked for ends.
  ///
  /// Needed only while suspended: otherwise the reconnect timer does this.
  void _armDrainFollowUp(GatewaySession state) {
    if (!state.drainFollowUp ||
        !_liveSuspended ||
        _disposed ||
        state.retired ||
        state.drainFollowUpTimer != null ||
        !_awaitsRecovery(state)) {
      return;
    }
    final wait = state.reconnectNotBefore?.difference(_now());
    state.drainFollowUpTimer = _timer(
      wait == null || wait.isNegative ? Duration.zero : wait,
      () {
        state.drainFollowUpTimer = null;
        unawaited(
          _trackOwnedWork(
            _runDrainFollowUp(state).then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) {
                _reportSessionError(error, 'drain_follow_up');
                return _handlePeriodicTopologyFailure(error);
              },
            ),
          ),
        );
      },
    );
  }

  Future<void> _runDrainFollowUp(GatewaySession state) async {
    // A running reconnect may recover the gateway, or be refused and arm again.
    if (state.reconnectWork case final work?) await _bestEffortFuture(work);
    if (state.drainFollowUpTimer != null) return;
    if (state.mustWait(_now())) {
      _armDrainFollowUp(state);
      return;
    }
    if (_disposed || !_liveSuspended || !state.drainFollowUp) return;
    // Cleared first, so another refusal waits for the next wake or foreground.
    state.drainFollowUp = false;
    if (!_awaitsRecovery(state)) return;
    await _topology.nudgeTopology(kept: _backgroundDrainKept);
    // The pass may have replaced the session of this gateway.
    final current = _gateways[state.gatewayId];
    if (current != null && !current.mustWait(_now())) await _nudge(current);
    await _nudgeOutbox();
  }

  void _notifySynchronized() =>
      _topology.notifyObserver('synchronized', () => _signals?.synchronized());

  @override
  Future<HermesPromptAnswerActionResult> answerPrompt({
    required int promptLocalMessageId,
    required String optionId,
  }) => _answerPrompt(
    promptLocalMessageId: promptLocalMessageId,
    optionId: optionId,
  );

  @override
  Future<HermesLiveStopResult> requestLiveStop({required int conversationId}) =>
      _requestLiveStop(conversationId: conversationId);

  /// Catches up one signaled gateway and proves the hinted event is committed.
  Future<bool> synchronizeGatewayThrough({
    required String gatewayId,
    required int cursor,
  }) async {
    if (gatewayId.isEmpty ||
        gatewayId.runes.length > hermesMaximumIdCharacters) {
      throw ArgumentError.value(gatewayId, 'gatewayId');
    }
    if (cursor < 0 || cursor > 9007199254740991) {
      throw ArgumentError.value(cursor, 'cursor');
    }
    _ensureActive();
    // A burst of push wakes (e.g. every message that arrived while the app
    // was closed) used to run one full topology pass per wake. A known, ready
    // gateway only needs its event page, and a wake whose cursor is already
    // committed needs nothing at all.
    final known = _gateways[gatewayId];
    if (known != null &&
        !known.retired &&
        known.recoveryReady &&
        known.optionalEnrichmentReady) {
      if ((await _snapshot(gatewayId)).receiveCursor >= cursor) return true;
      _ensureActive();
      await _nudge(known);
      _ensureActive();
      if (!known.retired &&
          identical(_gateways[gatewayId], known) &&
          (await _snapshot(gatewayId)).receiveCursor >= cursor) {
        return true;
      }
      _ensureActive();
    }
    await _nudgeTopology();
    _ensureActive();
    final state = _gateways[gatewayId];
    if (state == null || state.retired) return false;
    await _nudge(state);
    _ensureActive();
    if (state.retired || !identical(_gateways[gatewayId], state)) return false;
    final snapshot = await _snapshot(gatewayId);
    return snapshot.receiveCursor >= cursor;
  }

  Future<void> waitForIdle() async {
    await Future<void>.delayed(Duration.zero);
    while (true) {
      final work = _ownedWork.toList(growable: false);
      if (work.isEmpty) return;
      await Future.wait(work.map(_bestEffortFuture));
      await Future<void>.delayed(Duration.zero);
    }
  }

  /// Stops the session and records [cause] for each attached socket it retires.
  Future<void> dispose({required HermesSocketRetireCause cause}) {
    final active = _disposeWork;
    if (active != null) return active;
    final work = _disposeAndDrain(cause);
    _disposeWork = work;
    return work;
  }

  Future<void> _disposeAndDrain(HermesSocketRetireCause cause) async {
    await _startCleanup(cause);
    await _drainOwnedWork();
    await _media.joinIncomingMediaResponses();
    _localDeviceId = null;
  }

  // The session parts and context use this callback only to report failures.
  Future<void> _requestCleanup() =>
      _startCleanup(HermesSocketRetireCause.error);

  Future<void> _startCleanup(HermesSocketRetireCause cause) {
    final active = _cleanupWork;
    if (active != null) return active;
    final work = _cleanup(cause);
    _cleanupWork = work;
    return work;
  }

  Future<void> _cleanup(HermesSocketRetireCause cause) async {
    _disposed = true;
    _media.stopMedia();
    _transientStatusSink?.clearAll();
    _pushRegistrar.stop();
    _topology.stop();
    _outbox.stop();
    await Future.wait([
      _bestEffort(_outbox.cancelSubscription),
      _bestEffort(() => _committedDeleteSubscription?.cancel()),
      _bestEffort(() => _media.mediaCancelSubscription?.cancel()),
      _bestEffort(_pushRegistrar.cancelSubscription),
    ]);
    await Future.wait(
      _gateways.values.toList().map((state) => _retireGateway(state, cause)),
    );
    _gateways.clear();
  }

  Future<void> _drainOwnedWork() async {
    while (_ownedWork.isNotEmpty) {
      final work = _ownedWork.toList(growable: false);
      await Future.wait(work.map(_bestEffortFuture));
    }
  }

  Future<void> _trackOwnedWork(Future<void> work) {
    late final Future<void> tracked;
    tracked = work.whenComplete(() {
      _ownedWork.remove(tracked);
    });
    _ownedWork.add(tracked);
    return tracked;
  }

  Future<void> _trackGatewayWork(GatewaySession state, Future<void> work) {
    late final Future<void> tracked;
    tracked = work.whenComplete(() {
      state.ownedWork.remove(tracked);
      _ownedWork.remove(tracked);
    });
    state.ownedWork.add(tracked);
    _ownedWork.add(tracked);
    return tracked;
  }

  Future<void> _applyRelayAvailabilityLoss(
    HermesRelayAvailabilityLoss loss, {
    bool allowAfterDispose = false,
  }) {
    _topology.invalidate();
    return _topology.queueMutation(() async {
      if (_disposed && !allowAfterDispose) return;
      if (allowAfterDispose) {
        _identityGuard.requireOwnedAuthenticatedPartition();
      } else {
        _verifyIdentity();
      }
      final repository = _repository;
      if (repository is! HermesRelayLifecycleRepository) {
        throw StateError('Hermes lifecycle repository is unavailable');
      }
      await (repository as HermesRelayLifecycleRepository)
          .applyRelayAvailabilityLoss(loss);
      if (_disposed && !allowAfterDispose) return;
      if (allowAfterDispose) {
        _identityGuard.requireOwnedAuthenticatedPartition();
      } else {
        _verifyIdentity();
      }
    });
  }

  Future<void> _recordChannelLoss({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    if (!_verifyFailureOwnership()) return;
    await _applyRelayAvailabilityLoss(
      archived
          ? HermesRelayAvailabilityLoss.channelArchived(
              gatewayId: gatewayId,
              channelId: channelId,
            )
          : HermesRelayAvailabilityLoss.channelMissing(
              gatewayId: gatewayId,
              channelId: channelId,
            ),
    );
  }

  _AccountDeletingObservation _observeAccountDeleting(
    Iterable<String> knownGatewayIds,
  ) {
    final localDeviceId = _localDeviceId;
    final states = _gateways.values.toList(growable: false);
    final gatewayIds = {
      ...knownGatewayIds,
      ...states.map((state) => state.gatewayId),
    };
    _accountUnavailable = true;
    _accountTerminalObserved = true;
    _accountAuthority.observeTerminalAccount();
    _unavailableGatewayIds.addAll(gatewayIds);
    final observation = _AccountDeletingObservation(
      localDeviceId: localDeviceId,
      gatewayIds: List.unmodifiable(gatewayIds),
      states: states,
    );
    _onAccountDeleting?.call();
    return observation;
  }

  Future<bool> _handleAccountDeleting(
    Object error, {
    Iterable<String> knownGatewayIds = const [],
  }) async {
    if (!_isAccountDeleting(error)) return false;
    final observation = _observeAccountDeleting(knownGatewayIds);
    await _finishAccountDeletingObservation(observation);
    return true;
  }

  Future<void> _retireAccountDeletingGateway(String gatewayId) async {
    final observation = _observeAccountDeleting([gatewayId]);
    await _finishAccountDeletingObservation(observation);
  }

  Future<void> _retireAccountDeletingGateways({
    Iterable<String> knownGatewayIds = const [],
  }) async {
    final observation = _observeAccountDeleting(knownGatewayIds);
    await _finishAccountDeletingObservation(observation);
  }

  Future<void> _finishAccountDeletingObservation(
    _AccountDeletingObservation observation,
  ) async {
    final localDeviceId = observation.localDeviceId;
    final persistence = localDeviceId == null
        ? Future<void>.value()
        : _ignoreLostPersistenceOwnership(
            _applyRelayAvailabilityLoss(
              HermesRelayAvailabilityLoss.allGatewaysAccountDeleting(
                localDeviceId: localDeviceId,
                knownGatewayIds: observation.gatewayIds,
              ),
              allowAfterDispose: true,
            ),
          );
    await Future.wait([
      persistence,
      for (final state in observation.states)
        _retireGateway(state, HermesSocketRetireCause.other),
    ]);
  }

  Future<void> _ignoreLostPersistenceOwnership(Future<void> persistence) =>
      persistence.then<void>(
        (_) {},
        onError: (Object error, StackTrace stackTrace) {
          _reportSessionError(error, 'ignore_lost_persistence_ownership');
          if (error is SyncOwnershipException) return;
          Error.throwWithStackTrace(error, stackTrace);
        },
      );

  bool _isAccountDeleting(Object error) =>
      error is HermesRelayTransportException &&
      error.code == HermesRelayErrorCode.accountDeleting;

  Future<void> _nudge(GatewaySession state) {
    if (_disposed ||
        state.retired ||
        !state.recoveryReady ||
        !state.optionalEnrichmentReady) {
      return Future.value();
    }
    state.rerun = true;
    final active = state.activeWork;
    if (active != null) return active;
    late final Future<void> handled;
    handled = _trackGatewayWork(
      state,
      _drive(state)
          .then<void>(
            (_) {},
            onError: (Object error, StackTrace stackTrace) {
              _reportSessionError(error, 'nudge');
              return _handleWorkFailure(state, error);
            },
          )
          .whenComplete(() {
            if (state.activeWork == handled) state.activeWork = null;
          }),
    );
    state.activeWork = handled;
    return handled;
  }

  Future<void> _drive(GatewaySession state) async {
    while (!_disposed && state.recoveryReady && !state.retired && state.rerun) {
      state.rerun = false;
      await _synchronizeGateway(state);
      await _resumeConnectedOutbox(state);
      if (!state.recoveryReady) return;
      state.lastFailure = null;
      if (!state.mediaDebtPending) state.retryAttempt = 0;
    }
  }

  Future<HermesGatewayDeliverySnapshot> _snapshot(String gatewayId) async {
    _verifyIdentity();
    final snapshot = await _repository.loadGatewayDeliverySnapshot(gatewayId);
    if (snapshot == null) {
      throw const HermesMessengerException(
        HermesMessengerFailure.gatewayNotFound,
      );
    }
    return snapshot;
  }

  void _attachSocket(GatewaySession state, HermesRelayLiveSocket socket) {
    if (_disposed || state.retired) {
      state.lastSignalWork = _trackGatewayWork(
        state,
        _bestEffort(socket.close),
      );
      return;
    }
    ConnectivityMonitor.reportTrafficSuccess();
    state.socketAttachedAt = _now();
    state.socketStatusCount = 0;
    state.socket = socket;
    state.socketEpoch++;
    _noteGatewayReachable(state);
    unawaited(_wakeConnectedOutbox(state));
    final deviceLifecycleGeneration = state.deviceLifecycleGeneration;
    final capabilityRevision = state.capabilityProfile?.capabilityRevision;
    state.socketDeviceLifecycleGeneration = deviceLifecycleGeneration;
    state.socketCapabilityRevision = capabilityRevision;
    state.socketQuiescedForTopology = false;

    bool isCurrent() =>
        !_disposed &&
        !state.retired &&
        identical(_gateways[state.gatewayId], state) &&
        identical(state.socket, socket) &&
        state.deviceLifecycleGeneration == deviceLifecycleGeneration &&
        state.capabilityProfile?.capabilityRevision == capabilityRevision;

    // A legacy socket carries bare wake hints only, so the blocked-frame
    // report describes the socket once instead of once per wake.
    var reportedMissingCapabilityRevision = false;

    state.socketSubscription = stampLiveArrivals(socket.frames, _now).listen(
      (arrival) {
        if (!isCurrent()) return;
        ConnectivityMonitor.reportTrafficSuccess();
        if (capabilityRevision == null) {
          if (!reportedMissingCapabilityRevision) {
            reportedMissingCapabilityRevision = true;
            AppLogger.instance.event(
              LogEvents.apiHermesLiveFrameBlocked,
              fields: {
                'operation': LogValue.token('hermes_live_frame_unparsed'),
                'provider': LogValue.token('hermes'),
              },
            );
          }
          _handleDurableWake(state);
          return;
        }
        try {
          final frame = HermesRelayLiveFrame.parse(
            arrival.frame,
            gatewayId: state.gatewayId,
            now: arrival.receivedAt,
            protocolVersion: _protocolDescriptor?.protocolVersion ?? 1,
          );
          if (!isCurrent()) return;
          _verifyIdentity();
          switch (frame) {
            case HermesRelayDurableSignalFrame():
              _handleDurableWake(state);
              break;
            case HermesRelayTransientStatusFrame():
              _transientStatusSink?.accept(frame.event);
              _recordTransientAccepted(state, frame.event);
              break;
            case HermesRelayDroppedTransientFrame():
              // Advisory decoration only: keep the socket, keep any status
              // already showing, and report the sanitized wire reason.
              AppLogger.instance.event(
                LogEvents.apiHermesLiveTransientDegraded,
                fields: {
                  'operation': LogValue.token('hermes_live_transient_drop'),
                  'provider': LogValue.token('hermes'),
                  'reason': LogValue.name(frame.failure),
                },
              );
              break;
            case HermesRelayTopologyChangedFrame():
              final protocol = _protocolDescriptor;
              final profile = state.capabilityProfile;
              if (protocol == null ||
                  profile == null ||
                  !_supportsTopologyHints(protocol, profile)) {
                throw const HermesRelayWireException(
                  HermesRelayWireFailure.invalidShape,
                );
              }
              _requestFreshTopologyFromLiveHint();
              break;
          }
          // log-hygiene: ignore live-frame failures are classified by _handleSocketFailure
        } on Object catch (error) {
          if (!isCurrent()) return;
          state.lastSignalWork = _trackGatewayWork(
            state,
            _handleLiveSocketFailure(state, error),
          );
        }
      },
      onError: (Object error, StackTrace stackTrace) {
        _reportSessionError(error, 'attach_socket');
        if (!isCurrent()) return;
        state.lastSignalWork = _trackGatewayWork(
          state,
          _handleLiveSocketFailure(state, error),
        );
      },
      onDone: () {
        if (!isCurrent()) return;
        _handleLiveSocketDone(state);
      },
      cancelOnError: true,
    );
  }

  void _clearTransientGateway(String gatewayId) {
    _gateways[gatewayId]?.transientDiagnostics.clear();
    _gateways[gatewayId]?.transientResetReported = false;
    _transientStatusSink?.accept(
      HermesTransientStatusReset(gatewayId: gatewayId),
    );
  }

  /// Publishes whether [gatewayId] is fetching and applying relay backlog.
  ///
  /// The only writer is [_recoverGatewayLocked]'s `finally`, plus gateway
  /// retirement, so every exit — success, failure, dispose, account change,
  /// gateway removal — clears the signal. There is deliberately no timer:
  /// a stuck `true` would be a stuck spinner.
  void _publishCatchingUp(String gatewayId, {required bool catchingUp}) {
    final sink = _repository;
    if (sink is HermesCatchUpSink) {
      (sink as HermesCatchUpSink).setGatewayCatchingUp(
        gatewayId,
        catchingUp: catchingUp,
      );
    }
  }

  Future<void> _handleWorkFailure(GatewaySession state, Object error) async {
    if (_classifyAuthorizationFailureBeforeAwait(error)) return;
    if (await _handleAccountDeleting(
      error,
      knownGatewayIds: [state.gatewayId],
    )) {
      return;
    }
    if (_disposed || state.retired) return;
    state.lastFailure = _failureFor(error);
    if (_handleAuthorizationRejection(error)) return;
    if (error is SyncOwnershipException) {
      unawaited(_startCleanup(HermesSocketRetireCause.error));
      return;
    }
    if (error is HermesMessengerException &&
        error.reason == HermesMessengerFailure.channelNotFound) {
      _topologyRerun = true;
      _requestFreshTopologyPass();
      return;
    }
    if (_noteGatewayTransportFailure(state, error)) {
      _scheduleReconnect(state, afterFailure: true);
      return;
    }
    _scheduleRetry(state, failure: error);
  }

  Future<void> _handlePushFailure(GatewaySession state, Object error) async {
    if (_classifyAuthorizationFailureBeforeAwait(error)) return;
    if (await _handleAccountDeleting(
      error,
      knownGatewayIds: [state.gatewayId],
    )) {
      return;
    }
    if (_disposed || state.retired) return;
    if (_handleAuthorizationRejection(error)) return;
    if (error is SyncOwnershipException) {
      state.lastFailure = HermesRelaySessionFailure.identityChanged;
      unawaited(_startCleanup(HermesSocketRetireCause.error));
      return;
    }
    _pushRegistrar.scheduleRetry(state);
  }

  Future<void> _handleSocketFailure(GatewaySession state, Object error) async {
    final failedSocket = state.socket;
    final early = !state.recoveryReady;
    _conversationReadiness.invalidateSocket(state);
    _topology.recordSocketFailure(state, error);
    _clearTransientGateway(state.gatewayId);
    if (_classifyAuthorizationFailureBeforeAwait(error)) return;
    if (await _handleAccountDeleting(
      error,
      knownGatewayIds: [state.gatewayId],
    )) {
      return;
    }
    if (_disposed || state.retired) return;
    state.lastFailure = _failureFor(error);
    if (_handleAuthorizationRejection(error)) return;
    _noteGatewayTransportFailure(state, error);
    if (!identical(state.socket, failedSocket)) return;
    await _bestEffort(() => state.socketSubscription?.cancel());
    if (_disposed || !identical(state.socket, failedSocket)) return;
    state.socketSubscription = null;
    final socket = state.socket;
    state.socket = null;
    state.socketDeviceLifecycleGeneration = null;
    state.socketCapabilityRevision = null;
    state.socketQuiescedForTopology = false;
    if (socket != null) await _bestEffort(socket.close);
    if (_disposed) return;
    try {
      _verifyIdentity();
    } on SyncOwnershipException {
      state.lastFailure = HermesRelaySessionFailure.identityChanged;
      unawaited(_startCleanup(HermesSocketRetireCause.error));
      return;
    }
    if (!early) _scheduleReconnect(state);
  }

  Future<void> _handleReconnectFailure(
    GatewaySession state,
    Object error,
  ) async {
    if (_classifyAuthorizationFailureBeforeAwait(error)) return;
    if (await _handleAccountDeleting(
      error,
      knownGatewayIds: [state.gatewayId],
    )) {
      return;
    }
    if (_disposed || state.retired) return;
    state.lastFailure = _failureFor(error);
    if (_handleAuthorizationRejection(error)) return;
    if (error is SyncOwnershipException) {
      unawaited(_startCleanup(HermesSocketRetireCause.error));
      return;
    }
    state.reconnectRequested = true;
    // Only an outage outlasts itself; a protocol or state failure keeps the
    // existing stop-until-topology behaviour rather than looping.
    if (_noteGatewayTransportFailure(state, error)) {
      state.reconnectAfterFailure = true;
    }
  }

  Future<void> _handlePeriodicTopologyFailure(Object error) async {
    if (_classifyAuthorizationFailureBeforeAwait(error)) return;
    if (await _handleAccountDeleting(error)) return;
    if (_disposed) return;
    if (_handleAuthorizationRejection(error)) return;
    if (error is SyncOwnershipException) {
      unawaited(_startCleanup(HermesSocketRetireCause.error));
    }
  }

  /// Retires [state], then runs a topology pass in case it was listed again.
  ///
  /// A background drain sets [keepOthers], so that pass leaves the gateways of
  /// [_keptByBackgroundDrain] alone too.
  Future<void> _retireGateway(
    GatewaySession state,
    HermesSocketRetireCause cause, {
    bool keepOthers = false,
  }) async {
    if (state.retired) return;
    _topology.recordSocketRetirement(state, cause);
    state.retired = true;
    _clearConversationAdmission(state.gatewayId);
    _pushRegistrar.notifyRegistration(state);
    _topology.clearEarlySocketState(state);
    _media.stopGatewayMedia(state.gatewayId);
    _clearTransientGateway(state.gatewayId);
    _publishCatchingUp(state.gatewayId, catchingUp: false);
    if (identical(_gateways[state.gatewayId], state)) {
      _gateways.remove(state.gatewayId);
    }
    state.retryTimer?.cancel();
    state.retryTimer = null;
    state.reconnectTimer?.cancel();
    state.reconnectTimer = null;
    state.reconnectDeferred = false;
    state.reconnectAfterTopology = false;
    _cancelDrainFollowUp(state);
    state.pushRetryTimer?.cancel();
    state.pushRetryTimer = null;
    final subscription = state.socketSubscription;
    state.socketSubscription = null;
    final socket = state.socket;
    state.socket = null;
    state.socketDeviceLifecycleGeneration = null;
    state.socketCapabilityRevision = null;
    state.socketQuiescedForTopology = false;
    final cleanup = _topology.closeGatewayTransport(subscription, socket);
    late final Future<void> retirement;
    retirement = _trackOwnedWork(
      _drainRetiredGateway(state, cleanup).whenComplete(() {
        if (identical(_retiringGateways[state.gatewayId], retirement)) {
          _retiringGateways.remove(state.gatewayId);
          if (!_disposed) {
            final followUp = _topology.nudgeTopology(
              kept: keepOthers ? _backgroundDrainKept : null,
            );
            unawaited(
              followUp.then<void>(
                (_) {},
                onError: (Object error, StackTrace stackTrace) {
                  _reportSessionError(error, 'retire_gateway');
                  return _handlePeriodicTopologyFailure(error);
                },
              ),
            );
          }
        }
      }),
    );
    _retiringGateways[state.gatewayId] = retirement;
    await cleanup;
  }

  Future<void> _drainRetiredGateway(
    GatewaySession state,
    Future<void> cleanup,
  ) async {
    await _bestEffortFuture(cleanup);
    while (state.ownedWork.isNotEmpty) {
      final work = state.ownedWork.toList(growable: false);
      await Future.wait(work.map(_bestEffortFuture));
    }
  }

  void _reportSessionError(Object error, String operation) =>
      AppLogger.instance.event(
        _sessionFailureEvent(error),
        fields: {
          ..._sessionFailureFields(error, operation),
          'lifecycleState': LogValue.token(_lifecycleState),
        },
      );

  void _verifyIdentity() {
    if (_disposed) throw StateError('relay session disposed');
    _identityGuard.requireOwnedAuthenticatedPartition();
  }

  bool _verifyFailureOwnership() {
    if (_disposed) return false;
    try {
      _verifyIdentity();
      return true;
      // log-hygiene: ignore ownership loss starts session cleanup and leaves the durable attempt for restart recovery
    } on SyncOwnershipException {
      unawaited(_startCleanup(HermesSocketRetireCause.error));
      return false;
    }
  }

  bool _handleAuthorizationRejection(Object error) {
    if (error is! HermesRelayTransportException ||
        (error.statusCode != 401 && error.statusCode != 403)) {
      return false;
    }
    if (_authorizationRejected || _accountAuthority.authorizationRejected) {
      return true;
    }
    _authorizationRejected = true;
    _accountAuthority.observeRemoteAuthorizationRejection();
    if (_disposed && !_accountTerminalObserved) return true;
    try {
      _identityGuard.requireOwnedAuthenticatedPartition();
      // log-hygiene: ignore a stale account must not fence its successor
    } on SyncOwnershipException {
      if (!_disposed) unawaited(_startCleanup(HermesSocketRetireCause.error));
      return true;
    }
    final callback = _onAuthorizationRejected;
    if (callback != null) unawaited(_bestEffort(callback));
    unawaited(_startCleanup(HermesSocketRetireCause.error));
    return true;
  }

  bool _classifyAuthorizationFailureBeforeAwait(Object error) =>
      !_isAccountDeleting(error) && _handleAuthorizationRejection(error);

  void _ensureActive() {
    if (_disposed || !_started) throw StateError('relay session is not active');
    _verifyIdentity();
  }

  Future<T> _queueTopologyMutation<T>(Future<T> Function() mutation) =>
      _topology.queueMutation(mutation);

  Future<void> _nudgeOutbox() => _outbox.requestOutboxPass();
  Future<void> _resumeConnectedOutbox(GatewaySession state) =>
      _outbox.resumeConnectedOutbox(state);
  Future<void> _wakeConnectedOutbox(GatewaySession state) =>
      _outbox.wakeConnectedOutbox(state);
  DateTime _localRetryAt(HermesOutboxAttemptFence attempt) =>
      _outbox.localRetryAt(attempt);

  Future<void> _nudgeTopology() => _topology.nudgeTopology();
  void _requestFreshTopologyPass() => _topology.requestFreshTopologyPass();
  void _requestFreshTopologyFromLiveHint() =>
      _topology.requestFreshTopologyFromLiveHint();
  Future<void> _pauseGatewayLocked(
    GatewaySession state, {
    String reason = 'recovery_pause',
  }) => _topology.pauseGatewayLocked(state, reason: reason);
  Future<GatewayRecoveryResult> _openGatewayLocked(
    GatewaySession state, {
    bool replaceCurrent = false,
    bool activateRecovery = true,
  }) => _topology.openGatewayLocked(
    state,
    replaceCurrent: replaceCurrent,
    activateRecovery: activateRecovery,
  );
  void _recordTransientAccepted(
    GatewaySession state,
    HermesTransientStatusEvent event, {
    bool answer = false,
  }) => _topology.recordTransientAccepted(state, event, answer: answer);
  Future<void> _handleLiveSocketFailure(GatewaySession state, Object error) =>
      _topology.handleLiveSocketFailure(state, error);
  void _handleLiveSocketDone(GatewaySession state) =>
      _topology.handleLiveSocketDone(state);
  void _handleDurableWake(GatewaySession state) =>
      _topology.handleDurableWake(state);
}
