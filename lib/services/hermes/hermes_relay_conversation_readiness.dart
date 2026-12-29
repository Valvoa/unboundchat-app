// SPDX-License-Identifier: MIT
import '../../features/hermes/hermes_conversation_repository.dart';
import 'hermes_relay_client.dart';
import 'relay_session/src/gateway_session.dart';

/// The delete fence no longer held at the HTTP handoff; nothing was sent.
final class HermesDeleteDispatchRefused implements Exception {
  const HermesDeleteDispatchRefused();
}

/// Deduplicates deletes on one socket without suppressing a later consent.
final class HermesDeleteAttempts {
  HermesDeleteAttempts(this.epoch);

  final int epoch;
  final _ordinary = <String>{};
  final _guarded = <String, int>{};
  bool _ordinaryScanDeferred = false;

  bool contains(String actionId, int? savedFence) => savedFence == null
      ? _ordinary.contains(actionId)
      : _guarded[actionId] == savedFence;

  void record(String actionId, int? savedFence) {
    if (savedFence == null) {
      _ordinary.add(actionId);
    } else {
      _guarded[actionId] = savedFence;
    }
  }

  void deferOrdinary(String actionId) {
    _ordinary.remove(actionId);
    _ordinaryScanDeferred = true;
  }

  bool takeDeferredOrdinaryScan() {
    final deferred = _ordinaryScanDeferred;
    _ordinaryScanDeferred = false;
    return deferred;
  }
}

/// One transport invocation's consumable, synchronous send permission.
final class HermesDeleteHandoff {
  HermesDeleteHandoff(this._check, this._onDispatch);

  final bool Function() _check;
  final void Function() _onDispatch;
  bool _checked = false;
  bool _dispatched = false;

  bool get dispatched => _dispatched;

  void requireDispatch(String actionId) {
    if (_checked) throw const HermesDeleteDispatchRefused();
    _checked = true;
    if (!_check()) throw const HermesDeleteDispatchRefused();
    _dispatched = true;
    _onDispatch();
  }
}

/// Tracks committed snapshots and serializes mutation scans per gateway owner.
final class HermesRelayConversationReadiness {
  final _snapshots = Expando<HermesRelayConversationScope>();
  final _failedSocketEpochs = Expando<int>();
  final _mutationGates = Expando<GatewaySerialGate>();
  final _deleteAttempts = Expando<HermesDeleteAttempts>();

  /// Revoke this socket's tokens before transport cleanup can yield.
  void invalidateSocket(GatewaySession state) {
    _failedSocketEpochs[state] = state.socketEpoch;
  }

  /// Report whether the transport definitively rejected the metadata change.
  static HermesConversationOutcome failureOutcome(
    HermesRelayTransportException error,
  ) {
    final rejected =
        error.failure == HermesRelayTransportFailure.remoteRejected &&
        error.statusCode != null &&
        error.statusCode! >= 400 &&
        error.statusCode! < 500 &&
        ![408, 429].contains(error.statusCode) &&
        error.code != HermesRelayErrorCode.staleCapabilityProfile &&
        error.code != HermesRelayErrorCode.deviceGenerationMismatch &&
        error.code != HermesRelayErrorCode.topologyChanged;
    return rejected
        ? HermesConversationOutcome.rejected
        : HermesConversationOutcome.unknown;
  }

  void setSnapshot(GatewaySession state, HermesRelayConversationScope? scope) {
    _snapshots[state] = scope;
  }

  Future<void> drain(
    GatewaySession state,
    Future<void> Function(HermesDeleteAttempts deletes) scan,
  ) => (_mutationGates[state] ??= GatewaySerialGate()).run(() async {
    final current = _deleteAttempts[state];
    final attempts = current != null && current.epoch == state.socketEpoch
        ? current
        : HermesDeleteAttempts(state.socketEpoch);
    _deleteAttempts[state] = attempts;
    await scan(attempts);
  });

  bool takeDeferredOrdinaryScan(GatewaySession state) {
    final attempts = _deleteAttempts[state];
    return attempts != null &&
        attempts.epoch == state.socketEpoch &&
        attempts.takeDeferredOrdinaryScan();
  }

  void publish(
    GatewaySession state,
    HermesConversationRepository? repository,
    bool Function() sessionOwnsGateway,
  ) {
    if (repository is! HermesGuardedConversationDelete) return;
    final scope = _snapshots[state];
    final socket = state.socket;
    if (scope == null || socket == null) return;
    final epoch = state.socketEpoch;
    final lifecycleGeneration = state.deviceLifecycleGeneration;
    bool isCurrent() =>
        sessionOwnsGateway() &&
        !state.retired &&
        state.recoveryReady &&
        !state.socketQuiescedForTopology &&
        identical(state.socket, socket) &&
        state.socketEpoch == epoch &&
        _failedSocketEpochs[state] != epoch &&
        state.deviceLifecycleGeneration == lifecycleGeneration &&
        identical(_snapshots[state], scope) &&
        state.deviceGeneration == scope.deviceGeneration &&
        state.capabilityProfile?.capabilityRevision == scope.capabilityRevision;
    if (isCurrent()) {
      (repository as HermesGuardedConversationDelete).deleteAdmissions.publish(
        state.gatewayId,
        HermesDeleteAdmission(
          deviceGeneration: scope.deviceGeneration,
          capabilityRevision: scope.capabilityRevision,
          isCurrent: isCurrent,
        ),
      );
    }
  }
}
