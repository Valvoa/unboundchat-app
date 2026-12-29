// SPDX-License-Identifier: MIT
import 'gateway_session.dart';
import '../../../../features/hermes/hermes_recovery.dart';
import '../../../../features/hermes/hermes_messenger.dart';
import '../../hermes_relay_client.dart';
import '../../hermes_relay_protocol.dart';

/// Live, read-only session state and the owner's bounded work entry points.
///
/// Callbacks read the owner at use time; no account or topology state is copied.
final class RelaySessionContext {
  const RelaySessionContext({
    required bool Function() disposed,
    bool Function()? accountTerminalObserved,
    bool Function()? authorityTerminal,
    bool Function()? authorizationRejected,
    bool Function()? authorityAuthorizationRejected,
    HermesRelayVersionedTransport? Function()? versionedRelay,
    this.requireOwnedAuthenticatedPartition,
    bool Function()? mediaAccountUnavailable,
    bool Function()? liveSuspended,
    required bool Function() accountUsable,
    required HermesRelayProtocolDescriptor? Function() protocol,
    String? Function()? localDeviceId,
    HermesRecoveryRepository? Function()? recoveryRepository,
    String Function()? lifecycleState,
    this.gateway,
    this.gatewayRetiring,
    this.gatewayUnavailable,
    this.publishGateway,
    required this.verifyIdentity,
    required this.requestCleanup,
    required Iterable<GatewaySession> Function() gateways,
    required this.trackGatewayWork,
    required this.registrationIsCurrent,
    required this.handlePushFailure,
    required this.relay,
    required this.repository,
    required this.now,
    required Future<void> Function(Future<void>) track,
    required void Function(Object, String) reportError,
    required Iterable<String> Function() liveGatewayIds,
    required Future<void> Function() requestOutboxPass,
    required void Function() requestTopologyPass,
  }) : _accountTerminalObserved = accountTerminalObserved,
       _authorityTerminal = authorityTerminal,
       _authorizationRejected = authorizationRejected,
       _authorityAuthorizationRejected = authorityAuthorizationRejected,
       _versionedRelay = versionedRelay,
       _localDeviceId = localDeviceId,
       _recoveryRepository = recoveryRepository,
       _lifecycleState = lifecycleState,
       _mediaAccountUnavailable = mediaAccountUnavailable,
       _liveSuspended = liveSuspended,
       _gateways = gateways,
       _disposed = disposed,
       _accountUsable = accountUsable,
       _protocol = protocol,
       _track = track,
       _reportError = reportError,
       _liveGatewayIds = liveGatewayIds,
       _requestOutboxPass = requestOutboxPass,
       _requestTopologyPass = requestTopologyPass;

  final bool Function()? _accountTerminalObserved;
  bool get accountTerminalObserved => _accountTerminalObserved?.call() ?? false;
  final bool Function()? _authorityTerminal;
  bool get authorityTerminal => _authorityTerminal?.call() ?? false;
  final bool Function()? _authorizationRejected;
  bool get authorizationRejected => _authorizationRejected?.call() ?? false;
  final bool Function()? _authorityAuthorizationRejected;
  bool get authorityAuthorizationRejected =>
      _authorityAuthorizationRejected?.call() ?? false;
  final HermesRelayVersionedTransport? Function()? _versionedRelay;
  HermesRelayVersionedTransport? get versionedRelay => _versionedRelay?.call();
  final void Function()? requireOwnedAuthenticatedPartition;

  final String? Function()? _localDeviceId;
  final HermesRecoveryRepository? Function()? _recoveryRepository;
  final String Function()? _lifecycleState;
  String? get localDeviceId => _localDeviceId?.call();
  HermesRecoveryRepository? get recoveryRepository =>
      _recoveryRepository?.call();
  String get lifecycleState => _lifecycleState?.call() ?? 'unknown';
  final GatewaySession? Function(String)? gateway;
  final bool Function(String)? gatewayRetiring;
  final bool Function(String)? gatewayUnavailable;
  final void Function(GatewaySession)? publishGateway;
  final void Function() verifyIdentity;
  final Future<void> Function() requestCleanup;
  final Iterable<GatewaySession> Function() _gateways;
  final Future<void> Function(GatewaySession, Future<void>) trackGatewayWork;
  final bool Function(GatewaySession) registrationIsCurrent;
  final Future<void> Function(GatewaySession, Object) handlePushFailure;

  /// A live iterable view; callers cannot mutate the gateway collection.
  Iterable<GatewaySession> get gateways => _gateways();

  final bool Function()? _mediaAccountUnavailable;
  final bool Function()? _liveSuspended;
  bool get mediaAccountUnavailable =>
      _mediaAccountUnavailable?.call() ?? !accountUsable;
  bool get liveSuspended => _liveSuspended?.call() ?? false;

  final bool Function() _disposed;
  final bool Function() _accountUsable;
  final HermesRelayProtocolDescriptor? Function() _protocol;
  final HermesRelayTransport relay;
  final HermesMessengerRepository repository;
  final DateTime Function() now;
  final Future<void> Function(Future<void>) _track;
  final void Function(Object, String) _reportError;
  final Iterable<String> Function() _liveGatewayIds;
  final Future<void> Function() _requestOutboxPass;
  final void Function() _requestTopologyPass;

  bool get disposed => _disposed();
  bool get accountUsable => _accountUsable();
  HermesRelayProtocolDescriptor? get protocol => _protocol();

  /// A snapshot that cannot mutate the owner's gateway collection.
  Set<String> get liveGatewayIds => Set.unmodifiable(_liveGatewayIds());

  Future<void> track(Future<void> work) => _track(work);
  void reportError(Object error, String operation) =>
      _reportError(error, operation);
  Future<void> requestOutboxPass() => _requestOutboxPass();
  void requestTopologyPass() => _requestTopologyPass();
}
