// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../sync/sync_identity_guard.dart';
import '../../hermes_relay_client.dart';
import '../../hermes_push_registration_log.dart';
import '../../hermes_relay_reachability.dart';
import 'gateway_session.dart';
import 'relay_session_context.dart';

abstract interface class HermesPushTokenSource {
  Future<HermesPushToken?> currentToken();

  Stream<HermesPushToken?> get tokenChanges;
}

/// Optional observer; a null device means this registration has departed.
typedef HermesRegistrationCallback =
    void Function(
      String gatewayId,
      String? deviceId,
      bool Function() isCurrent,
    );

/// Owns push token reads, revisions, registration serialization and retries.
final class HermesPushRegistrar {
  HermesPushRegistrar({
    required RelaySessionContext context,
    required List<Duration> retryDelays,
    required Duration sourceReadTimeout,
    HermesRegistrationCallback? onRegistrationChanged,
    HermesRelayTimerFactory timerFactory = hermesRelayRealTimer,
  }) : _onRegistrationChanged = onRegistrationChanged,
       _context = context,
       _pushRetryDelays = List.unmodifiable(retryDelays),
       _pushSourceReadTimeout = sourceReadTimeout,
       _timer = timerFactory;

  final HermesRegistrationCallback? _onRegistrationChanged;
  final RelaySessionContext _context;
  final HermesRelayTimerFactory _timer;
  final List<Duration> _pushRetryDelays;
  final Duration _pushSourceReadTimeout;
  StreamSubscription<HermesPushToken?>? _pushSubscription;
  Timer? _pushSourceRetryTimer;
  Future<void>? _pushSourceWork;
  Completer<_PushSourceReadResult>? _pushSourceReadInterrupt;
  HermesPushTokenSource? _pushTokenSource;
  HermesPushToken? _desiredPushToken;
  int _pushRevision = 0;
  int _pushSourceReadGeneration = 0;
  int _pushSourceRetryAttempt = 0;
  bool _pushSourceRerun = false;

  int get revision => _pushRevision;
  HermesPushToken? get desiredToken => _desiredPushToken;

  void start(HermesPushTokenSource source) {
    _pushTokenSource = source;
    _pushSubscription = source.tokenChanges.listen(
      (token) {
        _acceptPushToken(token);
      },
      // log-hygiene: ignore RelaySessionContext.reportError delegates to HermesRelaySession._reportSessionError, which emits the existing session event
      onError: (Object error, StackTrace stack) {
        _context.reportError(error, 'push_token_watch');
        return _handlePushSourceStreamError(error, stack);
      },
    );
    unawaited(_nudgePushSource());
  }

  void refresh() {
    if (_pushTokenSource != null) {
      _acceptPushToken(_desiredPushToken, force: true);
    }
  }

  void stop() {
    _pushSourceReadGeneration++;
    final pushSourceReadInterrupt = _pushSourceReadInterrupt;
    if (pushSourceReadInterrupt != null &&
        !pushSourceReadInterrupt.isCompleted) {
      pushSourceReadInterrupt.complete(const _PushSourceReadInterrupted());
    }
    _desiredPushToken = null;
    _pushTokenSource = null;
    _pushSourceRerun = false;
    _pushSourceRetryTimer?.cancel();
    _pushSourceRetryTimer = null;
  }

  Future<void>? cancelSubscription() => _pushSubscription?.cancel();

  void notifyRegistration(GatewaySession state) {
    final callback = _onRegistrationChanged;
    if (callback == null) return;
    final lifecycle = state.deviceLifecycleGeneration;
    final revision = _pushRevision;
    bool isCurrent() =>
        _context.registrationIsCurrent(state) &&
        lifecycle == state.deviceLifecycleGeneration &&
        revision == _pushRevision &&
        state.appliedPushRevision == revision;
    try {
      if (state.retired || _desiredPushToken == null) {
        callback(state.gatewayId, null, () => false);
      } else if (revision > 0 && state.appliedPushRevision == revision) {
        callback(state.gatewayId, state.deviceId, isCurrent);
      }
    } on Object {
      // Optional observers cannot break recovery or the live socket.
      AppLogger.instance.event(LogEvents.apiHermesPreviewDegraded);
    }
  }

  Future<void> _applyPushUpdate(GatewaySession state) async {
    if (state.retired || !state.recoveryReady) return;
    if (state.appliedPushRevision >= _pushRevision) return;
    final targetRevision = _pushRevision;
    final targetLifecycleGeneration = state.deviceLifecycleGeneration;
    final token = _desiredPushToken;
    _context.verifyIdentity();
    await updateHermesPushRegistration(
      relay: _context.relay,
      gatewayId: state.gatewayId,
      deviceId: state.deviceId,
      revision: targetRevision,
      token: token,
    );
    if (_context.disposed ||
        state.retired ||
        !state.recoveryReady ||
        state.deviceLifecycleGeneration != targetLifecycleGeneration) {
      return;
    }
    _context.verifyIdentity();
    state.appliedPushRevision = targetRevision;
    notifyRegistration(state);
  }

  Future<void> nudge(GatewaySession state) {
    if (_context.disposed || state.retired || !state.recoveryReady) {
      return Future.value();
    }
    state.pushRerun = true;
    final active = state.pushWork;
    if (active != null) return active;
    late final Future<void> handled;
    handled = _context.trackGatewayWork(
      state,
      _drivePush(state)
          .then<void>(
            (_) {},
            // log-hygiene: ignore RelaySessionContext.reportError delegates to HermesRelaySession._reportSessionError, which emits the existing session event
            onError: (Object error, StackTrace stackTrace) {
              _context.reportError(error, 'nudge_push');
              return _context.handlePushFailure(state, error);
            },
          )
          .whenComplete(() {
            if (state.pushWork == handled) state.pushWork = null;
          }),
    );
    state.pushWork = handled;
    return handled;
  }

  Future<void> _nudgePushSource() {
    if (_context.disposed || _pushTokenSource == null) return Future.value();
    _pushSourceRerun = true;
    final active = _pushSourceWork;
    if (active != null) return active;
    late final Future<void> work;
    work = _context.track(
      _drivePushSource().whenComplete(() {
        if (_pushSourceWork == work) _pushSourceWork = null;
      }),
    );
    _pushSourceWork = work;
    return work;
  }

  Future<void> _drivePushSource() async {
    while (!_context.disposed && _pushSourceRerun) {
      _pushSourceRerun = false;
      final source = _pushTokenSource;
      if (source == null) return;
      final revisionBeforeRead = _pushRevision;
      final readGeneration = ++_pushSourceReadGeneration;
      final interrupt = Completer<_PushSourceReadResult>();
      _pushSourceReadInterrupt = interrupt;
      final timeout = _timer(_pushSourceReadTimeout, () {
        if (!interrupt.isCompleted) {
          interrupt.complete(const _PushSourceReadTimedOut());
        }
      });
      try {
        final result = await Future.any([
          Future<HermesPushToken?>.sync(
            source.currentToken,
          ).then<_PushSourceReadResult>(_PushSourceReadToken.new),
          interrupt.future,
        ]);
        if (_context.disposed ||
            readGeneration != _pushSourceReadGeneration ||
            !identical(source, _pushTokenSource)) {
          return;
        }
        if (result is _PushSourceReadInterrupted) return;
        if (result is _PushSourceReadTimedOut) {
          _schedulePushSourceRetry();
          return;
        }
        final token = (result as _PushSourceReadToken).token;
        _context.verifyIdentity();
        _pushSourceRetryTimer?.cancel();
        _pushSourceRetryTimer = null;
        _pushSourceRetryAttempt = 0;
        if (_pushRevision == revisionBeforeRead) _acceptPushToken(token);
        // log-hygiene: ignore ownership loss is handled by the session-wide cleanup fence
      } on SyncOwnershipException {
        unawaited(_context.requestCleanup());
        return;
        // log-hygiene: ignore token-source failure is represented by its bounded retry lane and never blocks messages
      } on Object {
        if (_context.disposed || readGeneration != _pushSourceReadGeneration) {
          return;
        }
        _schedulePushSourceRetry();
        return;
      } finally {
        timeout.cancel();
        if (identical(_pushSourceReadInterrupt, interrupt)) {
          _pushSourceReadInterrupt = null;
        }
      }
    }
  }

  void _handlePushSourceStreamError(Object error, StackTrace stackTrace) {
    if (_context.disposed) return;
    _schedulePushSourceRetry();
  }

  Future<void> _drivePush(GatewaySession state) async {
    while (!_context.disposed &&
        state.recoveryReady &&
        !state.retired &&
        state.pushRerun) {
      state.pushRerun = false;
      await _applyPushUpdate(state);
      state.pushRetryTimer?.cancel();
      state.pushRetryTimer = null;
      state.pushRetryAttempt = 0;
    }
  }

  void scheduleRetry(GatewaySession state) {
    if (_context.disposed ||
        state.retired ||
        !state.recoveryReady ||
        state.pushRetryTimer?.isActive == true) {
      return;
    }
    final delay = _nextPushDelay(state.pushRetryAttempt++);
    state.pushRetryTimer = _timer(delay, () {
      state.pushRetryTimer = null;
      state.lastPushWork = nudge(state);
    });
  }

  void _schedulePushSourceRetry() {
    if (_context.disposed ||
        _pushTokenSource == null ||
        _pushSourceRetryTimer?.isActive == true) {
      return;
    }
    final delay = _nextPushDelay(_pushSourceRetryAttempt++);
    _pushSourceRetryTimer = _timer(delay, () {
      _pushSourceRetryTimer = null;
      if (_context.disposed) return;
      unawaited(_nudgePushSource());
    });
  }

  Duration _nextPushDelay(int attempt) =>
      _pushRetryDelays[attempt < _pushRetryDelays.length
          ? attempt
          : _pushRetryDelays.length - 1];

  void _acceptPushToken(HermesPushToken? token, {bool force = false}) {
    if (_context.disposed) return;
    try {
      _context.verifyIdentity();
      // log-hygiene: ignore ownership loss is handled by the session-wide cleanup fence
    } on SyncOwnershipException {
      unawaited(_context.requestCleanup());
      return;
    }
    if (!force &&
        _pushRevision > 0 &&
        _desiredPushToken?.provider == token?.provider &&
        _desiredPushToken?.value == token?.value &&
        _desiredPushToken?.environment == token?.environment &&
        _desiredPushToken?.topic == token?.topic) {
      return;
    }
    _pushSourceRetryTimer?.cancel();
    _pushSourceRetryTimer = null;
    _pushSourceRetryAttempt = 0;
    _desiredPushToken = token;
    _pushRevision++;
    for (final state in _context.gateways) {
      if (token == null) notifyRegistration(state);
      state.lastPushWork = nudge(state);
    }
  }
}

sealed class _PushSourceReadResult {
  const _PushSourceReadResult();
}

final class _PushSourceReadToken extends _PushSourceReadResult {
  const _PushSourceReadToken(this.token);

  final HermesPushToken? token;
}

final class _PushSourceReadInterrupted extends _PushSourceReadResult {
  const _PushSourceReadInterrupted();
}

final class _PushSourceReadTimedOut extends _PushSourceReadResult {
  const _PushSourceReadTimedOut();
}
