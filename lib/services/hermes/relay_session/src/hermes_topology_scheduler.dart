// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:uuid/uuid.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/database/tables.dart' show HermesRecoveryState;
import '../../hermes_relay_live.dart' show hermesTransientStatusTtl;
import '../../../../core/errors/exceptions.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../features/hermes/hermes_messenger.dart';
import '../../../../features/hermes/hermes_recovery.dart';
import '../../../../features/hermes/hermes_transient_status.dart';
import '../../../sync/sync_identity_guard.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_events/api_events.dart'
    show HermesSocketRetireCause;
import '../../../logging/log_fields.dart';
import '../../hermes_relay_client.dart';
import '../../hermes_relay_protocol.dart';
import '../../hermes_relay_session.dart' show HermesRelaySessionFailure;
import 'gateway_session.dart';
import 'relay_session_context.dart';

/// Owns topology passes, revision fences and live transport reconciliation.
final class HermesTopologyScheduler {
  HermesTopologyScheduler({
    required RelaySessionContext context,
    required Duration topologyRefreshInterval,
    required bool Function(Object) isAccountDeleting,
    required Future<void> Function({Iterable<String> knownGatewayIds})
    retireAccountDeletingGateways,
    required bool Function(Object) handleAuthorizationRejection,
    required Future<PreparedGateway?> Function({
      required GatewaySession state,
      required HermesGatewayRecoverySnapshot? stored,
      required int topologyRevision,
    })
    registerGatewayForTopology,
    required Future<void> Function(String) retireAccountDeletingGateway,
    required bool Function(GatewaySession, int) externalGatewayWorkIsCurrent,
    required bool Function(Object) isOptionalEnrichmentFailure,
    required Future<void> Function(
      GatewaySession,
      HermesSocketRetireCause, {
      bool keepOthers,
    })
    retireGateway,
    required Future<void> Function(GatewaySession, List<HermesRelayChannel>)
    refreshConversations,
    required HermesRelaySessionFailure Function(Object) failureFor,
    required bool Function(GatewaySession, Object) noteGatewayTransportFailure,
    required void Function(GatewaySession, {bool afterFailure, bool immediate})
    scheduleReconnect,
    required Future<GatewayRecoveryResult> Function(GatewaySession)
    recoverGatewayLocked,
    required Future<void> Function(GatewaySession) nudge,
    required Future<void> Function(GatewaySession) releaseParked,
    required Future<void> Function(GatewaySession) nudgePush,
    required Future<void> Function(GatewaySession, GatewayRecoveryResult)
    finishGatewayRecoveryResult,
    required void Function(String) clearTransientGateway,
    required Future<void> Function(GatewaySession, Object) handleSocketFailure,
    required bool Function(GatewaySession) gatewayPersistenceIsCurrent,
    required void Function(GatewaySession, HermesRelayLiveSocket) attachSocket,
    required void Function(GatewaySession) publishConversationReadiness,
    required Future<void> Function(Object) handlePeriodicTopologyFailure,
    required Future<void> Function(FutureOr<void> Function()) bestEffort,
    void Function(Set<String> namedGatewayIds, Set<String> connectedGatewayIds)?
    onTopologyApplied,
  }) : _onTopologyApplied = onTopologyApplied,
       _context = context,
       _topologyRefreshInterval = topologyRefreshInterval,
       _isAccountDeleting = isAccountDeleting,
       _retireAccountDeletingGateways = retireAccountDeletingGateways,
       _handleAuthorizationRejection = handleAuthorizationRejection,
       _registerGatewayForTopology = registerGatewayForTopology,
       _retireAccountDeletingGateway = retireAccountDeletingGateway,
       _externalGatewayWorkIsCurrent = externalGatewayWorkIsCurrent,
       _isOptionalEnrichmentFailure = isOptionalEnrichmentFailure,
       _retireGateway = retireGateway,
       _refreshConversations = refreshConversations,
       _failureFor = failureFor,
       _noteGatewayTransportFailure = noteGatewayTransportFailure,
       _scheduleReconnect = scheduleReconnect,
       _recoverGatewayLocked = recoverGatewayLocked,
       _nudge = nudge,
       _releaseParked = releaseParked,
       _nudgePush = nudgePush,
       _finishGatewayRecoveryResult = finishGatewayRecoveryResult,
       _clearTransientGateway = clearTransientGateway,
       _handleSocketFailure = handleSocketFailure,
       _gatewayPersistenceIsCurrent = gatewayPersistenceIsCurrent,
       _attachSocket = attachSocket,
       _publishConversationReadiness = publishConversationReadiness,
       _handlePeriodicTopologyFailure = handlePeriodicTopologyFailure,
       _bestEffort = bestEffort;

  final RelaySessionContext _context;
  final bool Function(Object) _isAccountDeleting;
  final Future<void> Function({Iterable<String> knownGatewayIds})
  _retireAccountDeletingGateways;
  final bool Function(Object) _handleAuthorizationRejection;
  final Future<PreparedGateway?> Function({
    required GatewaySession state,
    required HermesGatewayRecoverySnapshot? stored,
    required int topologyRevision,
  })
  _registerGatewayForTopology;
  final Future<void> Function(String) _retireAccountDeletingGateway;
  final bool Function(GatewaySession, int) _externalGatewayWorkIsCurrent;
  final bool Function(Object) _isOptionalEnrichmentFailure;
  final Future<void> Function(
    GatewaySession,
    HermesSocketRetireCause, {
    bool keepOthers,
  })
  _retireGateway;
  final Future<void> Function(GatewaySession, List<HermesRelayChannel>)
  _refreshConversations;
  final HermesRelaySessionFailure Function(Object) _failureFor;
  final bool Function(GatewaySession, Object) _noteGatewayTransportFailure;
  final void Function(GatewaySession, {bool afterFailure, bool immediate})
  _scheduleReconnect;
  final Future<GatewayRecoveryResult> Function(GatewaySession)
  _recoverGatewayLocked;
  final Future<void> Function(GatewaySession) _nudge;
  final Future<void> Function(GatewaySession) _releaseParked;
  final Future<void> Function(GatewaySession) _nudgePush;
  final Future<void> Function(GatewaySession, GatewayRecoveryResult)
  _finishGatewayRecoveryResult;
  final void Function(String) _clearTransientGateway;
  final Future<void> Function(GatewaySession, Object) _handleSocketFailure;
  final bool Function(GatewaySession) _gatewayPersistenceIsCurrent;
  final void Function(GatewaySession, HermesRelayLiveSocket) _attachSocket;
  final void Function(GatewaySession) _publishConversationReadiness;
  final Future<void> Function(Object) _handlePeriodicTopologyFailure;
  final Future<void> Function(FutureOr<void> Function()) _bestEffort;

  /// Told the gateway ids each applied snapshot's full relay list named, and
  /// those of them the list reported connected.
  final void Function(
    Set<String> namedGatewayIds,
    Set<String> connectedGatewayIds,
  )?
  _onTopologyApplied;

  final Duration _topologyRefreshInterval;
  Timer? _topologyTimer;
  Future<void>? _topologyWork;
  Future<void> _topologyMutationTail = Future<void>.value();
  int _topologyRevision = 0;
  bool rerun = false;

  /// Reads which gateways a requested pass keeps; [rerun] overrides it.
  Set<String> Function()? _keptRerun;
  bool _topologyPassActive = false;
  bool _topologyHintPending = false;
  bool get _usesProtocolV2 => (_context.protocol?.protocolVersion ?? 0) >= 2;
  int get revision => _topologyRevision;

  /// Each gateway's entry in the last applied snapshot, by gateway id.
  ///
  /// A relay availability loss invalidates the revision and forgets these:
  /// after a confirmed loss they no longer describe the relay.
  var _lastAppliedGateways = const <String, HermesTopologyGateway>{};

  void invalidate() {
    _topologyRevision++;
    _lastAppliedGateways = const {};
  }

  /// Without [kept] every gateway is refreshed. With [kept], read when the pass
  /// starts, those gateways are left as they are.
  ///
  /// A request that joins an active pass gets one more pass after it: the active
  /// one may be past, or still fail, a gateway that needs refreshing.
  Future<void> nudgeTopology({Set<String> Function()? kept}) {
    if (_context.disposed || _context.mediaAccountUnavailable) {
      return Future.value();
    }
    final active = _topologyWork;
    if (kept == null) {
      rerun = true;
    } else {
      _keptRerun = kept;
    }
    if (active != null) return active;
    late final Future<void> work;
    work = _context.track(
      _driveTopology().whenComplete(() {
        if (_topologyWork == work) _topologyWork = null;
      }),
    );
    _topologyWork = work;
    return work;
  }

  Future<void> _driveTopology() async {
    while (!_context.disposed && (rerun || _keptRerun != null)) {
      final kept = rerun ? null : _keptRerun;
      rerun = false;
      _keptRerun = null;
      try {
        await reconcileTopology(
          initial: false,
          preservedGatewayIds: kept?.call(),
        );
      } on HermesRelayTransportException catch (error) {
        // A drain that joined this one still gets its own pass, unless the
        // relay asked for a wait.
        if (kept == null || _keptRerun == null || error.retryAfter != null) {
          rethrow;
        }
        _context.reportError(error, 'joined_topology_pass');
      }
    }
  }

  /// [namedGatewayIds] is null when the relay list was incomplete.
  Future<bool> _applyTopologySnapshotIfCurrent(
    int revision,
    HermesTopologySnapshot snapshot,
    Set<String>? namedGatewayIds,
    Set<String> connectedGatewayIds,
  ) {
    return queueMutation(() async {
      if (_context.disposed || revision != _topologyRevision) return false;
      _context.verifyIdentity();
      await _context.repository.applyTopologySnapshot(snapshot);
      if (_context.disposed || revision != _topologyRevision) return false;
      _context.verifyIdentity();
      _lastAppliedGateways = {
        for (final gateway in snapshot.gateways) gateway.gatewayId: gateway,
      };
      if (_onTopologyApplied case final applied? when namedGatewayIds != null) {
        notifyObserver(
          'topology_applied',
          () => applied(namedGatewayIds, connectedGatewayIds),
        );
      }
      return true;
    });
  }

  /// Runs a session observer: a disposed or unusable session calls nothing,
  /// and a throwing observer is logged, never rethrown into the session.
  void notifyObserver(String operation, void Function() observer) {
    if (_context.disposed || !_context.accountUsable) return;
    try {
      observer();
      // log-hygiene: ignore RelaySessionContext.reportError delegates to the existing structured session diagnostic
    } on Object catch (error) {
      _context.reportError(error, operation);
    }
  }

  Future<T> queueMutation<T>(Future<T> Function() mutation) {
    final result = Completer<T>();
    final predecessor = _topologyMutationTail;
    _topologyMutationTail = predecessor.then((_) async {
      try {
        result.complete(await mutation());
        // log-hygiene: ignore mutation errors are forwarded to the returned result future
      } on Object catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      }
    });
    return result.future;
  }

  void requestFreshTopologyPass() {
    if (_context.disposed || _context.mediaAccountUnavailable) return;
    rerun = true;
    if (_topologyWork != null || _topologyPassActive) return;
    scheduleMicrotask(() {
      if (_context.disposed ||
          _context.mediaAccountUnavailable ||
          _topologyWork != null) {
        return;
      }
      unawaited(
        nudgeTopology().then<void>(
          (_) {},
          // log-hygiene: ignore RelaySessionContext.reportError delegates to the existing structured session diagnostic
          onError: (Object error, StackTrace stackTrace) {
            _context.reportError(error, 'request_fresh_topology_pass');
            return _handlePeriodicTopologyFailure(error);
          },
        ),
      );
    });
  }

  void requestFreshTopologyFromLiveHint() {
    if (_context.disposed ||
        _context.mediaAccountUnavailable ||
        _topologyHintPending) {
      return;
    }
    _topologyHintPending = true;
    Timer.run(() {
      _topologyHintPending = false;
      if (_context.disposed || _context.mediaAccountUnavailable) return;
      _context.requestTopologyPass();
    });
  }

  void startPeriodic() {
    _topologyTimer = Timer.periodic(_topologyRefreshInterval, (_) {
      // A backgrounded refresh would open live sockets the OS then cuts;
      // push wakes and the resume sync own background catch-up.
      if (_context.disposed || _context.liveSuspended) return;
      unawaited(
        nudgeTopology().then<void>(
          (_) {},
          // log-hygiene: ignore RelaySessionContext.reportError delegates to the existing structured session diagnostic
          onError: (Object error, StackTrace stackTrace) {
            _context.reportError(error, 'periodic_topology_refresh');
            return _handlePeriodicTopologyFailure(error);
          },
        ),
      );
    });
  }

  void stop() {
    _topologyTimer?.cancel();
    _topologyTimer = null;
  }

  List<HermesRelayGateway> _listedGateways(List<HermesRelayGateway> gateways) =>
      gateways
          .where(
            (gateway) =>
                gateway.active &&
                !_context.gatewayUnavailable!(gateway.gatewayId),
          )
          .toList(growable: false);

  Future<void> reconcileTopology({
    required bool initial,
    Set<String>? preservedGatewayIds,
  }) async {
    final localDeviceId = _context.localDeviceId;
    if (localDeviceId == null) throw StateError('local device is unavailable');
    _topologyPassActive = true;
    Object? passFailure;
    final refusals = TopologyPassRefusals(
      background: preservedGatewayIds != null,
      note: _noteGatewayTransportFailure,
      failureFor: _failureFor,
    );
    var quiescedLive = const <GatewaySession>[];
    try {
      final topologyRevision = _topologyRevision;
      _context.verifyIdentity();

      late final List<HermesRelayGateway> gateways;
      try {
        gateways = await _context.relay.listActiveGateways();
      } on HermesRelayTransportException catch (error) {
        if (_isAccountDeleting(error)) {
          await _retireAccountDeletingGateways();
          return;
        }
        if (_handleAuthorizationRejection(error)) return;
        rethrow;
      }
      if (!_topologyReadIsCurrent(topologyRevision)) return;
      final listedGateways = _listedGateways(gateways);
      final listedGatewayIds = {for (final g in listedGateways) g.gatewayId};
      final activeGateways = <HermesRelayGateway>[];
      final channelsByGateway = <String, List<HermesRelayChannel>>{};
      for (final gateway in listedGateways) {
        final known = _context.gateway!(gateway.gatewayId);
        // Carried like a gateway whose read failed, so nothing quiesces it. Its
        // wait may have begun after the pass chose what to keep.
        if (preservedGatewayIds != null &&
            (preservedGatewayIds.contains(gateway.gatewayId) ||
                known?.mustWait(_context.now()) == true) &&
            _lastAppliedGateways.containsKey(gateway.gatewayId)) {
          continue;
        }
        try {
          channelsByGateway[gateway.gatewayId] = await _context.relay
              .listChannels(gateway.gatewayId);
          activeGateways.add(gateway);
          // log-hygiene: ignore _reportUnreadableGateway reports nonterminal gateway failures.
        } on HermesRelayTransportException catch (error) {
          if (_isAccountDeleting(error)) {
            await _retireAccountDeletingGateways(
              knownGatewayIds: listedGateways.map(
                (gateway) => gateway.gatewayId,
              ),
            );
            return;
          }
          if (_handleAuthorizationRejection(error)) return;
          if (!_topologyReadIsCurrent(topologyRevision)) return;
          _reportUnreadableGateway(gateway.gatewayId, error);
          if (known != null) refusals.noteUnread(known, error);
        } on SyncOwnershipException {
          rethrow;
          // log-hygiene: ignore _reportUnreadableGateway emits the typed gateway diagnostic.
        } on Object catch (error) {
          if (!_topologyReadIsCurrent(topologyRevision)) return;
          _reportUnreadableGateway(gateway.gatewayId, error);
        }
        if (!_topologyReadIsCurrent(topologyRevision)) return;
      }

      final storedByGateway = <String, HermesGatewayRecoverySnapshot?>{};
      final recoveryRepository = _context.recoveryRepository;
      if (recoveryRepository != null) {
        for (final gateway in activeGateways) {
          storedByGateway[gateway.gatewayId] = await recoveryRepository
              .loadGatewayRecovery(gateway.gatewayId);
          if (!_topologyReadIsCurrent(topologyRevision)) return;
        }
      }
      final legacyPreflight = _legacyPreflight(
        localDeviceId: localDeviceId,
        activeGateways: activeGateways,
        storedByGateway: storedByGateway,
      );
      final carried = legacyPreflight.stopWholePass
          ? const <String, HermesTopologyGateway>{}
          : _carriedGateways(listedGatewayIds, channelsByGateway);
      quiescedLive = await _quiesceCurrentGatewaysForTopology(carried.keys);
      if (!_topologyReadIsCurrent(topologyRevision)) return;
      if (legacyPreflight.stopWholePass) return;

      final prepared = <String, PreparedGateway>{};
      for (final gateway in activeGateways) {
        if (!_topologyReadIsCurrent(topologyRevision)) return;
        final gatewayId = gateway.gatewayId;
        if (legacyPreflight.pausedGatewayIds.contains(gatewayId) ||
            _context.gatewayRetiring!(gatewayId)) {
          continue;
        }
        final stored = storedByGateway[gatewayId];
        final state =
            _context.gateway!(gatewayId) ??
            GatewaySession(
              gatewayId: gatewayId,
              deviceId: localDeviceId,
              deviceCreatedAt: 0,
              deviceGeneration: stored?.deviceGeneration,
            );
        if (preservedGatewayIds != null) {
          // The relay may refuse a running reconnect while this pass waits.
          if (state.reconnectWork case final work?) {
            await _bestEffort(() => work);
            if (!_topologyReadIsCurrent(topologyRevision)) return;
            if (state.retired) continue;
          }
          if (refusals.holdsBack(state, _context.now())) continue;
        }
        try {
          final registered = await _registerGatewayForTopology(
            state: state,
            stored: stored,
            topologyRevision: topologyRevision,
          );
          if (registered != null) prepared[gatewayId] = registered;
        } on HermesRelayTransportException catch (error) {
          if (_isAccountDeleting(error)) {
            await _retireAccountDeletingGateway(gatewayId);
            _context.requestTopologyPass();
            return;
          }
          if (_handleAuthorizationRejection(error)) return;
          if (refusals.goesOnWithout(state, error)) continue;
          rethrow;
        } on HermesMessengerException catch (error) {
          if (error.reason != HermesMessengerFailure.recoveryBlocked) rethrow;
        }
      }

      final topologyChannelsByGateway = <String, List<HermesTopologyChannel>>{
        for (final gateway in activeGateways)
          gateway.gatewayId: channelsByGateway[gateway.gatewayId]!
              .map(
                (channel) => HermesTopologyChannel(
                  channelId: channel.channelId,
                  displayName: channel.displayName,
                  archived: channel.archived,
                ),
              )
              .toList(growable: false),
      };
      for (final gateway in activeGateways) {
        final registered = prepared[gateway.gatewayId];
        if (registered == null || registered.optionalFailure != null) continue;
        final state = registered.state;
        if (_context.protocol?.protocolVersion == 3) continue;
        final profile = state.capabilityProfile;
        final protocol = _context.protocol;
        final relay = _context.relay;
        if (profile == null ||
            protocol == null ||
            relay is! HermesRelayRichTransport ||
            !profile
                .effectiveCapabilities(protocol)
                .contains(HermesRelayProtocolCapability.linkedThreads)) {
          continue;
        }
        final deviceGeneration = state.deviceGeneration;
        if (deviceGeneration == null) return;
        final capabilityRevision = profile.capabilityRevision;
        try {
          final qualified = await (relay as HermesRelayRichTransport)
              .listQualifiedChannels(
                gatewayId: state.gatewayId,
                deviceId: state.deviceId,
                deviceGeneration: deviceGeneration,
                capabilityRevision: capabilityRevision,
                protocol: protocol,
              );
          if (!_externalGatewayWorkIsCurrent(state, topologyRevision) ||
              state.deviceGeneration != deviceGeneration ||
              state.capabilityProfile?.capabilityRevision !=
                  capabilityRevision) {
            return;
          }
          topologyChannelsByGateway[gateway.gatewayId] = qualified.channels
              .map(
                (channel) => HermesTopologyChannel(
                  channelId: channel.channelId,
                  displayName: channel.displayName,
                  archived: channel.archived,
                  parent: channel.parentChannelId == null
                      ? const HermesTopologyParent.root()
                      : HermesTopologyParent.child(channel.parentChannelId!),
                ),
              )
              .toList(growable: false);
          // log-hygiene: ignore ownership loss triggers session cleanup before the base snapshot can publish
        } on HermesRelayRichResponseWithoutIdentity {
          unawaited(_context.requestCleanup());
          return;
        } on HermesRelayTransportException catch (error) {
          if (_isAccountDeleting(error)) {
            await _retireAccountDeletingGateway(state.gatewayId);
            _context.requestTopologyPass();
            return;
          }
          if (_handleAuthorizationRejection(error)) return;
          if (!_isOptionalEnrichmentFailure(error)) rethrow;
          _reportLinkedTopologyFallback();
        } on Object catch (error) {
          if (!_isOptionalEnrichmentFailure(error)) rethrow;
          _reportLinkedTopologyFallback();
        }
      }

      final keptGatewayIds = {...channelsByGateway.keys, ...carried.keys};
      final applied = await _applyTopologySnapshotIfCurrent(
        topologyRevision,
        HermesTopologySnapshot(
          localDeviceId: localDeviceId,
          listingComplete: hermesRelayListIsComplete(gateways),
          gateways: [
            for (final gateway in activeGateways)
              HermesTopologyGateway(
                gatewayId: gateway.gatewayId,
                conversationThreads: _context.protocol?.protocolVersion == 3,
                channels: topologyChannelsByGateway[gateway.gatewayId]!,
              ),
            ...carried.values,
          ],
          unreadableGatewayIds: listedGatewayIds.difference(keptGatewayIds),
        ),
        hermesRelayListIsComplete(gateways) ? listedGatewayIds : null,
        {
          for (final g in listedGateways)
            if (g.connected) g.gatewayId,
        },
      );
      if (!applied || !_topologyReadIsCurrent(topologyRevision)) return;

      for (final state in _context.gateways.toList(growable: false)) {
        if (!_topologyReadIsCurrent(topologyRevision)) return;
        if (!keptGatewayIds.contains(state.gatewayId)) {
          // Listed here: its read failed and no applied topology is known.
          await _retireGateway(
            state,
            listedGatewayIds.contains(state.gatewayId)
                ? HermesSocketRetireCause.error
                : HermesSocketRetireCause.syncCycle,
            keepOthers: preservedGatewayIds != null,
          );
          if (!_topologyReadIsCurrent(topologyRevision)) return;
        }
      }

      // Published even when new to this session, or its wait would be lost.
      for (final state in refusals.setAside) {
        if (state.retired || _context.gatewayRetiring!(state.gatewayId)) {
          continue;
        }
        _context.publishGateway!(state);
        state.topologyRevision = topologyRevision;
      }
      for (final gateway in activeGateways) {
        if (!_topologyReadIsCurrent(topologyRevision)) return;
        final registered = prepared[gateway.gatewayId];
        if (registered == null) continue;
        final state = registered.state;
        if (_context.gatewayRetiring!(state.gatewayId)) continue;
        _context.publishGateway!(state);
        state.topologyRevision = topologyRevision;
        if (_context.protocol?.protocolVersion == 3 &&
            registered.optionalFailure == null) {
          try {
            await _refreshConversations(
              state,
              channelsByGateway[gateway.gatewayId]!,
            );
          } on HermesRelayTransportException catch (error) {
            if (_isAccountDeleting(error) ||
                !refusals.goesOnWithout(state, error)) {
              rethrow;
            }
            continue;
          }
          if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) return;
        }
        if (registered.optionalFailure != null) {
          state.recoveryReady = true;
          state.optionalEnrichmentReady = false;
          state.lastFailure = _failureFor(registered.optionalFailure!);
          _noteGatewayTransportFailure(state, registered.optionalFailure!);
          _scheduleReconnect(state);
          // Closing this pass's quiescence pauses the gateway and cancels the
          // timer just armed; re-arm once the pass has settled.
          state.reconnectAfterTopology = true;
          continue;
        }
        try {
          final result = await state.serial.run(() async {
            if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) {
              return GatewayRecoveryResult.blocked;
            }
            if (_usesProtocolV2 &&
                (registered.recovery == null ||
                    !registered.recovery!.isReady)) {
              return GatewayRecoveryResult.blocked;
            }
            if (!_externalGatewayWorkIsCurrent(state, topologyRevision)) {
              return GatewayRecoveryResult.blocked;
            }
            var recovered = await _recoverGatewayLocked(state);
            if (recovered != GatewayRecoveryResult.ready &&
                recovered != GatewayRecoveryResult.readyAndReopen) {
              return recovered;
            }
            // Keep pre-attachment recovery fences, then close the acceptance
            // blind window with the same serialized receive/ACK owner. A
            // repair can replace the socket, so each new accept needs a scan.
            for (var attachment = 0; attachment < 3; attachment++) {
              final previousEpoch = state.socketEpoch;
              final opened = await openGatewayLocked(
                state,
                replaceCurrent:
                    recovered == GatewayRecoveryResult.readyAndReopen,
              );
              if (opened != GatewayRecoveryResult.ready ||
                  state.socketEpoch == previousEpoch) {
                return opened;
              }
              recovered = await _recoverGatewayLocked(state);
              if (recovered != GatewayRecoveryResult.ready &&
                  recovered != GatewayRecoveryResult.readyAndReopen) {
                return recovered;
              }
            }
            return GatewayRecoveryResult.blocked;
          });
          if (result == GatewayRecoveryResult.ready) {
            state.unresolvedTopologyCursor = null;
            // No socket may attach to release the parked sends, and a joined
            // pass would refresh a gateway that still looks parked.
            if (preservedGatewayIds != null) unawaited(_releaseParked(state));
            if (state.pendingDurableWake) {
              state.pendingDurableWake = false;
              state.lastSignalWork = _nudge(state);
            }
            state.lastPushWork = _nudgePush(state);
          } else {
            await _finishGatewayRecoveryResult(state, result);
          }
        } on HermesRelayTransportException catch (error) {
          if (_isAccountDeleting(error)) {
            await _retireAccountDeletingGateway(state.gatewayId);
            _context.requestTopologyPass();
            continue;
          }
          if (_handleAuthorizationRejection(error)) return;
          if (!initial) {
            state.lastFailure = _failureFor(error);
            if (_noteGatewayTransportFailure(state, error)) {
              state.reconnectAfterTopology = true;
            }
            continue;
          }
          rethrow;
        }
      }
      if (!_context.disposed) unawaited(_context.requestOutboxPass());
      if (refusals.unanswered case final error?) throw error;
      // Kept only to re-arm the gateways this pass paused; rethrown unchanged.
    } on Object catch (error) {
      // An unanswered gateway is already noted, and the others were served.
      if (!identical(error, refusals.unanswered)) passFailure = error;
      rethrow;
    } finally {
      await _closeUnresolvedTopologyQuiescence();
      _topologyPassActive = false;
      _rearmReconnectsAfterTopology(quiescedLive, passFailure, refusals.ended);
      refusals.report(_context.reportError);
    }
  }

  /// The last applied entry of each listed gateway whose channel read failed
  /// or that this pass was asked to keep.
  ///
  /// A failed read is not a removal: until a listing drops the gateway, the
  /// pass carries its last known topology and leaves its live socket alone.
  /// A pass that ends early leaves that socket as it was; account deletion,
  /// a rejected authorization or session cleanup retires it with every other
  /// gateway. A legacy whole-pass stop carries nothing, so it pauses this
  /// gateway with the rest.
  Map<String, HermesTopologyGateway> _carriedGateways(
    Set<String> listedGatewayIds,
    Map<String, List<HermesRelayChannel>> channelsByGateway,
  ) => {
    for (final gatewayId in listedGatewayIds)
      if (!channelsByGateway.containsKey(gatewayId))
        gatewayId: ?_lastAppliedGateways[gatewayId],
  };

  void _reportUnreadableGateway(String gatewayId, Object error) {
    final timedOut =
        error is TimeoutException ||
        error is HermesRelayTransportException &&
            error.failure == HermesRelayTransportFailure.timedOut;
    AppLogger.instance.event(
      timedOut
          ? LogEvents.syncHermesSessionTimedOut
          : LogEvents.syncHermesSessionDegraded,
      fields: {
        if (error is LoggableError) ...error.fields,
        'operation': LogValue.token('gateway_channels'),
        'reason': LogValue.token(
          timedOut ? 'gateway_read_unknown' : 'gateway_unreadable',
        ),
        'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          timedOut
              ? AppErrorCode.providerTimeout
              : error is LoggableError
              ? error.errorCode
              : AppErrorCode.hermesManagementGatewayUnreadable,
        ),
      },
    );
  }

  /// Re-arms reconnects for gateways a topology pass left paused.
  ///
  /// A pass that fails on the network after quiescing the live gateways used
  /// to leave every one of them without a socket and without a timer until
  /// the next periodic pass. Only transport failures re-arm: a protocol or
  /// authorization failure keeps its existing handling. A wait the relay asked
  /// of [refused] holds back later background drains of that gateway only.
  void _rearmReconnectsAfterTopology(
    List<GatewaySession> quiescedLive,
    Object? passFailure,
    GatewaySession? refused,
  ) {
    if (_context.disposed) return;
    if (passFailure != null) {
      for (final state in quiescedLive) {
        if (state.retired ||
            !identical(_context.gateway!(state.gatewayId), state)) {
          continue;
        }
        final notBefore = state.reconnectNotBefore;
        if (_noteGatewayTransportFailure(state, passFailure)) {
          state.reconnectAfterTopology = true;
        }
        if (refused != null && !identical(state, refused)) {
          state.reconnectNotBefore = notBefore;
        }
      }
    }
    for (final state in _context.gateways.toList(growable: false)) {
      if (!state.reconnectAfterTopology) continue;
      state.reconnectAfterTopology = false;
      if (state.socket != null && state.recoveryReady) continue;
      _scheduleReconnect(state, afterFailure: true);
    }
  }

  /// Whether an agent event saved for [channelId] ends that chat's typing row.
  ///
  /// Each answer ends a row once: media debt re-reads its pages, and text
  /// shown while a file was held is saved again with that file. A status that
  /// arrived after [requestedAt] was sent after the page's answers, so it is
  /// newer than they are and stays. [sequence] is the channel's newest agent
  /// event in the page.
  bool claimAnswerClear(
    GatewaySession state,
    String channelId,
    int sequence,
    DateTime requestedAt,
  ) {
    var ledger = _answeredThrough[state];
    if (ledger == null || ledger.generation != state.deviceGeneration) {
      // Sequences restart with a new device generation.
      ledger = _AnsweredThrough(state.deviceGeneration);
      _answeredThrough[state] = ledger;
    }
    final through = ledger.sequences[channelId];
    if (through != null && sequence <= through) return false;
    ledger.sequences.remove(channelId);
    // Bound memory like the transient history; a forgotten chat clears once.
    if (ledger.sequences.length >= 256) {
      ledger.sequences.remove(ledger.sequences.keys.first);
    }
    ledger.sequences[channelId] = sequence;
    final shown = state.transientDiagnostics[channelId];
    final arrived = shown?.operation == 'active' ? shown?.lastActive : null;
    return arrived == null || !arrived.isAfter(requestedAt);
  }

  final _answeredThrough = Expando<_AnsweredThrough>();

  /// Records an accepted status event; [answer] marks a clear sent because
  /// the agent's answer was saved, logged only when a row was showing.
  void recordTransientAccepted(
    GatewaySession state,
    HermesTransientStatusEvent event, {
    bool answer = false,
  }) {
    final now = _context.now();
    final history = state.transientDiagnostics;
    if (event is HermesTransientStatusReset) {
      if (!state.transientResetReported) {
        _emitTransientAccepted('reset', null, Duration.zero);
      }
      history.clear();
      state.transientResetReported = true;
      return;
    }
    state.transientResetReported = false;
    final channelId = switch (event) {
      HermesTransientStatusActive() => event.channelId,
      HermesTransientStatusClear() => event.channelId,
      HermesTransientStatusReset() => throw StateError('reset handled above'),
    };
    final previous = history.remove(channelId);
    final active = event is HermesTransientStatusActive;
    final operation = active ? 'active' : 'clear';
    final kind = active ? event.kind : previous?.kind;
    final lastActive = previous?.lastActive;
    final gap = lastActive == null ? Duration.zero : now.difference(lastActive);
    if (active) state.socketStatusCount++;
    if (answer) {
      if (previous?.operation == 'active' && gap <= hermesTransientStatusTtl) {
        _emitTransientAccepted('answer_clear', kind, gap);
      }
    } else if (previous == null ||
        previous.operation != operation ||
        previous.kind != kind ||
        (active && gap > hermesTransientStatusTtl)) {
      _emitTransientAccepted(operation, kind, gap);
    }
    // Bound diagnostic memory even on a long-lived, high-channel-count socket.
    if (history.length >= 256) history.remove(history.keys.first);
    history[channelId] = TransientDiagnostic(
      operation,
      kind,
      active ? now : lastActive,
    );
  }

  void _emitTransientAccepted(
    String operation,
    HermesTransientStatusKind? kind,
    Duration gap,
  ) {
    AppLogger.instance.event(
      LogEvents.apiHermesLiveTransientOk,
      fields: {
        'operation': LogValue.token(operation),
        'provider': LogValue.token('hermes'),
        if (kind != null) 'kind': LogValue.name(kind),
        'gapMs': LogValue.elapsed(gap),
      },
    );
  }

  int _socketCloseCode(HermesRelayLiveSocket? socket) =>
      socket is HermesRelaySocketCloseInfo
      ? (socket as HermesRelaySocketCloseInfo).closeCode ?? 0
      : 0;

  Future<void> closeGatewayTransport(
    StreamSubscription<Object?>? subscription,
    HermesRelayLiveSocket? socket,
  ) async {
    if (subscription != null) await _bestEffort(subscription.cancel);
    if (socket != null) await _bestEffort(socket.close);
  }

  /// Records a failed live socket before its transport is cleared.
  void recordSocketFailure(GatewaySession state, Object error) =>
      _recordSocketDetach(state, 'socket_error', error: error);

  /// Records the cause of retiring an attached live socket.
  void recordSocketRetirement(
    GatewaySession state,
    HermesSocketRetireCause cause,
  ) => _recordSocketDetach(
    state,
    'socket_retire',
    reason: 'gateway_retired',
    fields: {'cause': LogValue.name(cause)},
  );

  void _recordSocketDetach(
    GatewaySession state,
    String operation, {
    String? reason,
    Object? error,
    Map<String, LogValue> fields = const {},
  }) {
    final attachedAt = state.socketAttachedAt;
    if (attachedAt == null) return;
    final now = _context.now();
    state.socketDetachedAt = now;
    state.socketAttachedAt = null;
    final expected =
        _context.liveSuspended ||
        operation == 'socket_replace' ||
        operation == 'socket_retire';
    AppLogger.instance.event(
      expected
          ? LogEvents.apiHermesLiveSocketObserved
          : LogEvents.apiHermesLiveSocketDegraded,
      fields: {
        'operation': LogValue.token(operation),
        'provider': LogValue.token('hermes'),
        ...fields,
        'detachReason': LogValue.token(
          reason ??
              (_context.liveSuspended
                  ? 'background_close'
                  : operation == 'socket_done'
                  ? 'unexpected_end'
                  : 'transport_fault'),
        ),
        'closeExpected': LogValue.flag(expected),
        'lifecycleState': LogValue.token(_context.lifecycleState),
        'socketRef': LogValue.ref(state.socketRef ?? LogRef.uuid(null)),
        'closeCode': LogValue.count(_socketCloseCode(state.socket)),
        'upMs': LogValue.elapsed(now.difference(attachedAt)),
        'statusCount': LogValue.count(state.socketStatusCount),
        if (!expected)
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.providerNetworkError,
          ),
      },
      error: expected
          ? null
          : error ??
                const HermesRelayTransportException(
                  HermesRelayTransportFailure.networkUnavailable,
                ),
    );
  }

  bool _topologyReadIsCurrent(int revision) {
    if (_context.disposed || revision != _topologyRevision) return false;
    _context.verifyIdentity();
    return true;
  }

  /// Returns the gateways that held a live socket before quiescing, so a
  /// pass that then fails on the network can re-arm their reconnects.
  /// [carriedGatewayIds] keep their last applied topology and stay untouched.
  Future<List<GatewaySession>> _quiesceCurrentGatewaysForTopology(
    Iterable<String> carriedGatewayIds,
  ) async {
    final carried = carriedGatewayIds.toSet();
    final live = <GatewaySession>[];
    await Future.wait(
      _context.gateways
          .where((state) => !carried.contains(state.gatewayId))
          .toList(growable: false)
          .map(
            (state) => state.serial.run(() async {
              if (state.socket != null && state.recoveryReady) live.add(state);
              if (!_usesProtocolV2 || state.capabilityProfile == null) {
                await pauseGatewayLocked(state, reason: 'topology_refresh');
                return;
              }
              clearEarlySocketState(state);
              state.recoveryReady = false;
              state.rerun = false;
              state.pushRerun = false;
              state.retryTimer?.cancel();
              state.retryTimer = null;
              state.reconnectTimer?.cancel();
              state.reconnectTimer = null;
              state.pushRetryTimer?.cancel();
              state.pushRetryTimer = null;
              final subscription = state.socketSubscription;
              if (subscription != null && state.socket != null) {
                subscription.pause();
                state.socketQuiescedForTopology = true;
              }
            }),
          ),
    );
    return live;
  }

  Future<void> _closeUnresolvedTopologyQuiescence() => Future.wait(
    _context.gateways
        .where((state) => state.socketQuiescedForTopology)
        .toList(growable: false)
        .map(
          (state) => state.serial.run(
            () => pauseGatewayLocked(state, reason: 'topology_unresolved'),
          ),
        ),
  );

  void _reportLinkedTopologyFallback() {
    AppLogger.instance.event(
      LogEvents.apiProviderDegraded,
      fields: {
        'operation': LogValue.token('hermes_linked_topology_fallback'),
        'provider': LogValue.token('hermes'),
      },
    );
  }

  _LegacyPreflight _legacyPreflight({
    required String localDeviceId,
    required List<HermesRelayGateway> activeGateways,
    required Map<String, HermesGatewayRecoverySnapshot?> storedByGateway,
  }) {
    if (_usesProtocolV2 || _context.recoveryRepository == null) {
      return const _LegacyPreflight();
    }
    final paused = <String>{};
    for (final gateway in activeGateways) {
      final stored = storedByGateway[gateway.gatewayId];
      if (stored == null) continue;
      final sameRecipient = stored.recipientId == localDeviceId;
      final proofBound =
          stored.deviceGeneration != null ||
          stored.pendingAckCursor != null ||
          stored.recoveryState != HermesRecoveryState.normal ||
          stored.historyGaps.isNotEmpty ||
          (stored.restoredAwaitingRecipient && sameRecipient);
      if (!proofBound) continue;
      if (!sameRecipient) {
        return const _LegacyPreflight(stopWholePass: true);
      }
      paused.add(gateway.gatewayId);
    }
    return _LegacyPreflight(pausedGatewayIds: Set.unmodifiable(paused));
  }

  Future<void> handleLiveSocketFailure(GatewaySession state, Object error) {
    final early = !state.recoveryReady;
    final socket = state.socket;
    final socketRef = state.socketRef;
    final work = _handleSocketFailure(state, error);
    if (!early) return work;
    final previous = state.earlySocketFailureWork;
    final all = previous == null ? work : Future.wait([previous, work]);
    final boundedWork =
        boundedOr<bool>(
          all.then((_) => true),
          fallback: false,
          within: const Duration(seconds: 2),
          onFailure: LogEvents.apiHermesLiveSocketTimedOut,
          fields: {
            'operation': LogValue.token('live_socket_cleanup_unknown'),
            'detachReason': LogValue.token('cleanup_unknown'),
            'lifecycleState': LogValue.token(_context.lifecycleState),
            'socketRef': LogValue.ref(socketRef ?? LogRef.uuid(null)),
            'closeCode': LogValue.count(_socketCloseCode(socket)),
            'errorCode': LogValue.errorCode(
              AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
            ),
          },
        ).then<void>((settled) {
          // Timeout means unknown. Fence the old transport before a fresh accept;
          // its eventual cleanup must never tear down the replacement.
          if (!settled && identical(state.socket, socket)) {
            state.socket = null;
            state.socketSubscription = null;
            state.socketDeviceLifecycleGeneration = null;
            state.socketCapabilityRevision = null;
          }
        });
    state.earlySocketFailureWork = boundedWork;
    return boundedWork;
  }

  void handleLiveSocketDone(GatewaySession state) {
    _recordSocketDetach(state, 'socket_done');
    _clearTransientGateway(state.gatewayId);
    // An early socket still belongs to the opener, which replaces it.
    if (!state.recoveryReady) {
      state.earlySocketEnded = true;
      return;
    }
    // Left attached, the ended socket still counted as the gateway's live
    // transport: a topology pass or resume sync adopted it instead of
    // opening a fresh one, so nothing listened until the reconnect fired.
    // Detach it like a failed socket; recovery stays ready because HTTP
    // catch-up and outbox sends do not need the socket.
    final socket = state.socket;
    state.socket = null;
    state.socketSubscription = null;
    state.socketDeviceLifecycleGeneration = null;
    state.socketCapabilityRevision = null;
    state.socketQuiescedForTopology = false;
    if (socket != null) {
      state.lastSignalWork = _context.trackGatewayWork(
        state,
        _bestEffort(socket.close),
      );
    }
    _scheduleReconnect(state);
  }

  void clearEarlySocketState(GatewaySession state) {
    state.pendingDurableWake = false;
    state.earlySocketEnded = false;
    state.earlySocketFailureWork = null;
    state.earlySocketBlindDuration = null;
    state.catchUpDuration = null;
  }

  void handleDurableWake(GatewaySession state) {
    state.mediaDebtEpoch = null;
    state.mediaDebtProjectionCursor = null;
    state.retryAttempt = 0;
    state.retryTimer?.cancel();
    state.retryTimer = null;
    if (!state.recoveryReady) {
      state.pendingDurableWake = true;
      return;
    }
    state.lastSignalWork = _nudge(state);
  }

  Future<void> _closeEarlyGatewayTransport(
    StreamSubscription<Object?>? subscription,
    HermesRelayLiveSocket? socket, {
    LogRef? socketRef,
  }) => boundedOr<void>(
    closeGatewayTransport(subscription, socket),
    fallback: null,
    within: const Duration(seconds: 2),
    onFailure: LogEvents.apiHermesLiveSocketTimedOut,
    fields: {
      'operation': LogValue.token('live_socket_cleanup_unknown'),
      'detachReason': LogValue.token('cleanup_unknown'),
      'lifecycleState': LogValue.token(_context.lifecycleState),
      'socketRef': LogValue.ref(socketRef ?? LogRef.uuid(null)),
      'closeCode': LogValue.count(_socketCloseCode(socket)),
      'errorCode': LogValue.errorCode(
        AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
      ),
    },
  );

  Future<void> pauseGatewayLocked(
    GatewaySession state, {
    String reason = 'recovery_pause',
  }) async {
    final early =
        !state.recoveryReady && state.earlySocketBlindDuration != null;
    _recordSocketDetach(state, 'socket_replace', reason: reason);
    clearEarlySocketState(state);
    _clearTransientGateway(state.gatewayId);
    state.recoveryReady = false;
    state.rerun = false;
    state.pushRerun = false;
    state.retryTimer?.cancel();
    state.retryTimer = null;
    state.reconnectTimer?.cancel();
    state.reconnectTimer = null;
    state.pushRetryTimer?.cancel();
    state.pushRetryTimer = null;
    final subscription = state.socketSubscription;
    state.socketSubscription = null;
    final socket = state.socket;
    state.socket = null;
    state.socketDeviceLifecycleGeneration = null;
    state.socketCapabilityRevision = null;
    state.socketQuiescedForTopology = false;
    if (early) {
      await _closeEarlyGatewayTransport(
        subscription,
        socket,
        socketRef: state.socketRef,
      );
    } else {
      await closeGatewayTransport(subscription, socket);
    }
  }

  Future<GatewayRecoveryResult> openGatewayLocked(
    GatewaySession state, {
    bool replaceCurrent = false,
    bool activateRecovery = true,
  }) async {
    // Await every early failure, including a data-handler error followed by
    // onError. Each wait is bounded and old handlers are socket-fenced.
    await state.earlySocketFailureWork;
    state.earlySocketFailureWork = null;
    final endedEarly = state.earlySocketEnded;
    if (endedEarly || state.socket == null) {
      replaceCurrent = state.earlySocketEnded;
      state.earlySocketEnded = false;
      state.earlySocketBlindDuration = null;
    }
    if (!_gatewayPersistenceIsCurrent(state)) {
      return GatewayRecoveryResult.blocked;
    }
    final currentSocket = state.socket;
    if (currentSocket != null &&
        !replaceCurrent &&
        state.socketDeviceLifecycleGeneration ==
            state.deviceLifecycleGeneration &&
        state.socketCapabilityRevision ==
            state.capabilityProfile?.capabilityRevision) {
      if (activateRecovery) {
        state.recoveryReady = true;
        final blindDuration = state.earlySocketBlindDuration;
        if (blindDuration != null) {
          AppLogger.instance.event(
            LogEvents.apiHermesLiveSocketOk,
            fields: {
              'operation': LogValue.token('live_socket_ready'),
              'detachReason': LogValue.token('none'),
              'lifecycleState': LogValue.token(_context.lifecycleState),
              'socketRef': LogValue.ref(state.socketRef ?? LogRef.uuid(null)),
              'closeCode': LogValue.count(_socketCloseCode(currentSocket)),
              'provider': LogValue.token('hermes'),
              'blindMs': LogValue.elapsed(blindDuration),
              'catchUpMs': LogValue.elapsed(
                state.catchUpDuration ?? Duration.zero,
              ),
            },
          );
        }
        state.earlySocketBlindDuration = null;
        state.catchUpDuration = null;
      }
      if (state.socketQuiescedForTopology) {
        state.socketSubscription?.resume();
        state.socketQuiescedForTopology = false;
      }
      if (activateRecovery) _publishConversationReadiness(state);
      return GatewayRecoveryResult.ready;
    }
    if (currentSocket != null) {
      _recordSocketDetach(
        state,
        'socket_replace',
        reason: 'socket_parameters_changed',
      );
      _clearTransientGateway(state.gatewayId);
      final subscription = state.socketSubscription;
      state.socketSubscription = null;
      state.socket = null;
      state.socketDeviceLifecycleGeneration = null;
      state.socketCapabilityRevision = null;
      state.socketQuiescedForTopology = false;
      if (endedEarly) {
        await _closeEarlyGatewayTransport(
          subscription,
          currentSocket,
          socketRef: state.socketRef,
        );
      } else {
        await closeGatewayTransport(subscription, currentSocket);
      }
    }
    // Durable HTTP recovery may finish, but live transport is optional.
    if (_context.liveSuspended) {
      state.reconnectDeferred = true;
      if (activateRecovery) state.recoveryReady = true;
      AppLogger.instance.event(
        LogEvents.apiHermesLiveSocketObserved,
        fields: {
          'operation': LogValue.token('live_socket_deferred'),
          'detachReason': LogValue.token('background_suspended'),
          'lifecycleState': LogValue.token(_context.lifecycleState),
          'socketRef': LogValue.ref(LogRef.uuid(null)),
          'closeCode': LogValue.count(0),
        },
      );
      return GatewayRecoveryResult.ready;
    }
    final openingRef = LogRef.uuid(const Uuid().v4());
    HermesRelayLiveSocket? socket;
    try {
      final profile = state.capabilityProfile;
      final relay = _context.relay;
      if (profile != null && relay is HermesRelayRichTransport) {
        socket = await (relay as HermesRelayRichTransport).openRichLive(
          gatewayId: state.gatewayId,
          deviceId: state.deviceId,
          deviceGeneration: state.deviceGeneration!,
          capabilityRevision: profile.capabilityRevision,
          protocol: _context.protocol!,
        );
      } else {
        socket = await relay.openLive(
          gatewayId: state.gatewayId,
          deviceId: state.deviceId,
        );
      }
      final openedSocket = socket;
      if (!_gatewayPersistenceIsCurrent(state)) {
        await _bestEffort(openedSocket.close);
        return GatewayRecoveryResult.blocked;
      }
      if (_context.liveSuspended) {
        await _bestEffort(openedSocket.close);
        state.reconnectDeferred = true;
        if (activateRecovery) state.recoveryReady = true;
        AppLogger.instance.event(
          LogEvents.apiHermesLiveSocketObserved,
          fields: {
            'operation': LogValue.token('live_socket_discarded'),
            'detachReason': LogValue.token('background_during_open'),
            'lifecycleState': LogValue.token(_context.lifecycleState),
            'socketRef': LogValue.ref(openingRef),
            'closeCode': LogValue.count(_socketCloseCode(openedSocket)),
          },
        );
        return GatewayRecoveryResult.ready;
      }
      if (activateRecovery) state.recoveryReady = true;
      final blindDuration = state.socketDetachedAt == null
          ? Duration.zero
          : _context.now().difference(state.socketDetachedAt!);
      state.earlySocketBlindDuration = activateRecovery ? null : blindDuration;
      state.socketRef = openingRef;
      _attachSocket(state, openedSocket);
      if (activateRecovery) _publishConversationReadiness(state);
      AppLogger.instance.event(
        LogEvents.apiHermesLiveSocketOk,
        fields: {
          'operation': LogValue.token('live_socket_attach'),
          'detachReason': LogValue.token('none'),
          'lifecycleState': LogValue.token(_context.lifecycleState),
          'socketRef': LogValue.ref(openingRef),
          'closeCode': LogValue.count(_socketCloseCode(openedSocket)),
          'provider': LogValue.token('hermes'),
          'blindMs': LogValue.elapsed(blindDuration),
          if (activateRecovery && state.catchUpDuration != null)
            'catchUpMs': LogValue.elapsed(state.catchUpDuration!),
        },
      );
      state.socketDetachedAt = null;
      state.catchUpDuration = null;
      return GatewayRecoveryResult.ready;
    } on SyncOwnershipException {
      unawaited(_context.requestCleanup());
      if (socket != null) await _bestEffort(socket.close);
      rethrow;
    } on Object catch (error) {
      if (socket != null) await _bestEffort(socket.close);
      if (!activateRecovery) {
        // Early attachment is advisory; the final open retains normal failure
        // handling after the authoritative rescan. Account deletion and 401
        // are rechecked there. A topology hint can block final activation;
        // the topology pass then heals it. A replacement logs another attach
        // because a second relay accept really occurred.
        AppLogger.instance.event(
          LogEvents.apiHermesLiveSocketDegraded,
          fields: {
            'operation': LogValue.token('live_socket_attach_early'),
            'detachReason': LogValue.token('early_open_failed'),
            'lifecycleState': LogValue.token(_context.lifecycleState),
            'socketRef': LogValue.ref(openingRef),
            'closeCode': LogValue.count(_socketCloseCode(socket)),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.providerNetworkError,
            ),
            'provider': LogValue.token('hermes'),
          },
          error: error,
        );
        return GatewayRecoveryResult.blocked;
      }
      rethrow;
    }
  }
}

final class _LegacyPreflight {
  const _LegacyPreflight({
    this.stopWholePass = false,
    this.pausedGatewayIds = const {},
  });

  final bool stopWholePass;
  final Set<String> pausedGatewayIds;
}

/// Newest agent event per chat that already ended its typing row.
final class _AnsweredThrough {
  _AnsweredThrough(this.generation);

  final String? generation;
  final sequences = <String, int>{};
}

/// Stamps each live frame when it arrives and buffers it here, not upstream.
///
/// A topology pass pauses the listener while it reconciles. Pausing the socket
/// stream itself would leave buffered frames unstamped until resume, so a
/// status hint replayed then lived one full TTL from the replay instead of
/// from its arrival. Pause is deliberately not forwarded; data, errors and
/// done keep their order through this controller's own buffer.
Stream<({Object? frame, DateTime receivedAt})> stampLiveArrivals(
  Stream<Object?> frames,
  DateTime Function() now,
) {
  StreamSubscription<Object?>? source;
  late final StreamController<({Object? frame, DateTime receivedAt})>
  controller;
  controller = StreamController<({Object? frame, DateTime receivedAt})>(
    sync: true,
    onListen: () {
      source = frames.listen(
        (frame) => controller.add((frame: frame, receivedAt: now())),
        onError: (Object error, StackTrace stackTrace) {
          source = null;
          controller.addError(error, stackTrace);
        },
        onDone: () {
          source = null;
          unawaited(controller.close());
        },
        cancelOnError: true,
      );
    },
    // Null once the socket has ended: a cancel future here would defer the
    // listener's done or error behind it, unlike listening to the socket.
    onCancel: () => source?.cancel(),
  );
  return controller.stream;
}

/// Recovery outcome shared with the session-owned recovery callbacks.
enum GatewayRecoveryResult {
  ready,
  readyAndReopen,
  blocked,
  needsTopology,
  restart,
  restartAndReopen,
}

/// Registration prepared by recovery for the current topology revision.
final class PreparedGateway {
  const PreparedGateway({
    required this.state,
    required this.recovery,
    this.optionalFailure,
  });

  final GatewaySession state;
  final HermesGatewayRecoverySnapshot? recovery;
  final Object? optionalFailure;
}
