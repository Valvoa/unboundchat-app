// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/utils/log_ref.dart';
import '../../../../features/hermes/hermes_transient_status.dart';
import '../../hermes_relay_capabilities.dart';
import '../../hermes_relay_client.dart'
    show HermesRelayLiveSocket, HermesRelayTransportException;
import '../../hermes_relay_session.dart' show HermesRelaySessionFailure;

/// Mutable per-gateway state owned by the relay session.
final class GatewaySession {
  GatewaySession({
    required this.gatewayId,
    required this.deviceId,
    required this.deviceCreatedAt,
    this.deviceGeneration,
  });

  final String gatewayId;
  final String deviceId;
  final Set<Future<void>> ownedWork = {};
  final GatewaySerialGate serial = GatewaySerialGate();
  int deviceCreatedAt;
  String? deviceGeneration;
  HermesRelayCapabilityProfile? capabilityProfile;
  bool refreshCapabilityProfile = false;
  int deviceLifecycleGeneration = 0;
  int topologyRevision = 0;
  HermesRelayLiveSocket? socket;
  LogRef? socketRef;
  StreamSubscription<Object?>? socketSubscription;
  int? socketDeviceLifecycleGeneration;
  int? socketCapabilityRevision;
  DateTime? socketAttachedAt;
  DateTime? socketDetachedAt;
  Duration? catchUpDuration;
  Duration? earlySocketBlindDuration;
  bool earlySocketEnded = false;
  Future<void>? earlySocketFailureWork;
  int socketStatusCount = 0;
  final transientDiagnostics = <String, TransientDiagnostic>{};
  bool transientResetReported = false;
  bool socketQuiescedForTopology = false;
  Timer? retryTimer;
  Timer? reconnectTimer;
  Timer? pushRetryTimer;
  Future<void>? activeWork;
  Future<void>? lastSignalWork;
  Future<void>? reconnectWork;
  Future<void>? pushWork;
  Future<void>? lastPushWork;
  bool rerun = false;
  bool pushRerun = false;
  int retryAttempt = 0;
  bool mediaDebtPending = false;
  Object? mediaDebtEpoch;
  int? mediaDebtProjectionCursor;
  Set<String> mediaDebtBlockedChannels = {};
  int reconnectAttempt = 0;
  int pushRetryAttempt = 0;

  /// Set by a network-level or throttling failure; cleared only when the
  /// relay accepts a live socket again. While set the reconnect backoff keeps
  /// growing to the unreachable cap and each attempt starts with a probe.
  bool unreachable = false;
  Duration? reconnectRetryAfter;

  /// When the relay's last Retry-After ends. Unlike [reconnectRetryAfter] it
  /// outlives the timer that waits for it, which suspension cancels.
  DateTime? reconnectNotBefore;

  /// Whether the relay still asks this gateway to wait at [now].
  bool mustWait(DateTime now) => reconnectNotBefore?.isAfter(now) == true;

  /// Set while a background drain that left this gateway alone still allows it
  /// one later pass. [drainFollowUpTimer] runs that pass if the gateway cannot
  /// send while live sockets are suspended.
  bool drainFollowUp = false;
  Timer? drainFollowUpTimer;
  bool reconnectAfterFailure = false;
  bool reconnectDeferred = false;
  bool reconnectAfterTopology = false;

  /// Bumped on every socket attach, so a stale reconnect timer can tell that
  /// another path already healed the gateway.
  int socketEpoch = 0;
  int appliedPushRevision = 0;
  bool reconnectRequested = false;
  bool recoveryReady = false;

  // Recipient admission can be complete while its inbound file is unresolved.
  // The closure captures that exact recovery/profile owner, not a sticky flag.
  bool Function()? mediaSendIsCurrent;
  bool deferredStartupMedia = false;
  final Set<Completer<void>> mediaSendWaiters = {};
  bool get outboxReady => recoveryReady || mediaSendIsCurrent?.call() == true;
  bool pendingDurableWake = false;
  bool optionalEnrichmentReady = true;
  int? unresolvedTopologyCursor;
  bool retired = false;
  HermesRelaySessionFailure? lastFailure;
}

/// The gateways one topology pass could not serve, each with its own failure.
///
/// A [background] pass goes on without them, so the others can still send.
final class TopologyPassRefusals {
  TopologyPassRefusals({
    required this.background,
    required bool Function(GatewaySession, Object) note,
    required HermesRelaySessionFailure Function(Object) failureFor,
  }) : _note = note,
       _failureFor = failureFor;

  final bool background;
  final bool Function(GatewaySession, Object) _note;
  final HermesRelaySessionFailure Function(Object) _failureFor;
  final _setAside = <GatewaySession, HermesRelayTransportException?>{};

  /// The gateway whose failure ends the pass.
  GatewaySession? ended;

  /// The first failure that named no wait; the pass throws it once it is done.
  HermesRelayTransportException? unanswered;

  Iterable<GatewaySession> get setAside => _setAside.keys;

  /// Records [error] against [state] and tells whether the pass goes on.
  bool goesOnWithout(
    GatewaySession state,
    HermesRelayTransportException error,
  ) {
    final outlasts = _note(state, error);
    if (!background || !outlasts) {
      ended = state;
      return false;
    }
    state.lastFailure = _failureFor(error);
    state.reconnectAfterTopology = true;
    _setAside[state] = error;
    if (error.retryAfter == null) unanswered ??= error;
    return true;
  }

  /// Keeps the wait that came with a refused channel read of [state].
  void noteUnread(GatewaySession state, HermesRelayTransportException error) {
    if (background && error.retryAfter != null && _note(state, error)) {
      state.reconnectAfterTopology = true;
    }
  }

  /// Sets [state] aside if the relay still asks it to wait at [now].
  bool holdsBack(GatewaySession state, DateTime now) {
    if (!state.mustWait(now)) return false;
    state.reconnectRetryAfter = state.reconnectNotBefore!.difference(now);
    state.reconnectAfterTopology = true;
    _setAside[state] = null;
    return true;
  }

  /// Reports every failure the pass went on from and does not throw.
  void report(void Function(Object, String) reportError) {
    for (final error in _setAside.values) {
      if (error != null && !identical(error, unanswered)) {
        reportError(error, 'gateway_registration');
      }
    }
  }
}

/// Serializes operations for one gateway.
final class GatewaySerialGate {
  Future<void> _tail = Future<void>.value();
  int _pending = 0;

  /// Whether previously admitted serial work still owns this gate.
  bool get busy => _pending > 0;

  Future<T> run<T>(FutureOr<T> Function() operation) {
    _pending++;
    final result = Completer<T>();
    final predecessor = _tail;
    _tail = predecessor.then((_) async {
      try {
        result.complete(await operation());
        // log-hygiene: ignore operation errors are forwarded to the returned result future
      } on Object catch (error, stackTrace) {
        result.completeError(error, stackTrace);
      } finally {
        _pending--;
      }
    });
    return result.future;
  }
}

/// Last observed transient status used to deduplicate diagnostics.
final class TransientDiagnostic {
  const TransientDiagnostic(this.operation, this.kind, this.lastActive);

  final String operation;
  final HermesTransientStatusKind? kind;
  final DateTime? lastActive;
}
