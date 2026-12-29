// SPDX-License-Identifier: MIT
part of 'hermes_relay_session.dart';

/// Live-socket reconnect policy: backoff, the unreachable state, the
/// reachability probe and background suspension.
extension _HermesRelayReconnect on HermesRelaySession {
  HermesRelaySessionFailure _failureFor(Object error) =>
      error is SyncOwnershipException
      ? HermesRelaySessionFailure.identityChanged
      : error is HermesMessengerException
      ? HermesRelaySessionFailure.malformedState
      : HermesRelaySessionFailure.remoteWork;

  void _recordLiveSuspension(bool suspended) {
    AppLogger.instance.event(
      LogEvents.syncSchedulerLifecycleOk,
      fields: {
        'operation': LogValue.token('hermes_live_suspension'),
        'lifecycleState': LogValue.token(_lifecycleState),
        'suspended': LogValue.flag(suspended),
      },
    );
  }

  void _setLiveSuspended(bool suspended, {String? lifecycleState}) {
    if (_disposed) return;
    final next = switch (lifecycleState) {
      'resumed' ||
      'inactive' ||
      'hidden' ||
      'paused' ||
      'detached' => lifecycleState!,
      _ => suspended ? 'paused' : 'resumed',
    };
    if (next != _lifecycleState || suspended != _liveSuspended) {
      _lifecycleState = next;
      _recordLiveSuspension(suspended);
    }
    _applyLiveSuspension(suspended);
  }

  void _applyLiveSuspension(bool suspended) {
    if (_disposed || _liveSuspended == suspended) return;
    _liveSuspended = suspended;
    if (suspended) {
      for (final state in _gateways.values) {
        final timer = state.reconnectTimer;
        if (timer != null && timer.isActive) {
          timer.cancel();
          state.reconnectTimer = null;
          state.reconnectDeferred = true;
        }
        _armDrainFollowUp(state);
      }
      _media.suspendCancellationRetry();
      return;
    }
    for (final state in _gateways.values.toList(growable: false)) {
      _cancelDrainFollowUp(state);
      if (!state.reconnectDeferred) continue;
      state.reconnectDeferred = false;
      // Foreground is fresh evidence to probe, even after an earlier outage.
      _scheduleReconnect(state, afterFailure: true, immediate: true);
    }
    _media.scheduleMediaCancellations(Duration.zero);
  }

  /// Arms the next reconnect for [state].
  ///
  /// [afterFailure] re-arms a gateway that a failed reconnect or topology pass
  /// left paused. Without it a paused gateway (`recoveryReady == false`) is
  /// deliberately not reconnected, which used to strand a gateway after its
  /// first refused reconnect until the next topology pass or app resume.
  void _scheduleReconnect(
    GatewaySession state, {
    bool afterFailure = false,
    bool immediate = false,
  }) {
    if (_disposed ||
        state.retired ||
        (!afterFailure && !state.recoveryReady) ||
        state.reconnectTimer?.isActive == true) {
      return;
    }
    if (afterFailure &&
        (_accountUnavailable ||
            _authorizationRejected ||
            !identical(_gateways[state.gatewayId], state))) {
      return;
    }
    if (state.reconnectWork != null) {
      state.reconnectRequested = true;
      state.reconnectAfterFailure |= afterFailure;
      return;
    }
    if (_liveSuspended) {
      state.reconnectDeferred = true;
      _armDrainFollowUp(state);
      return;
    }
    final backoff = hermesRelayBackoffDelay(
      schedule: _reconnectDelays,
      attempt: state.reconnectAttempt++,
      extended: state.unreachable,
      cap: _unreachableReconnectCap,
      retryAfter: state.reconnectRetryAfter,
      jitter: true,
    );
    final delay = immediate ? Duration.zero : backoff;
    if (immediate) {
      AppLogger.instance.event(
        LogEvents.apiHermesLiveSocketObserved,
        fields: {
          'operation': LogValue.token('resume_reconnect'),
          'reason': LogValue.token('foreground_reprobe'),
          'lifecycleState': LogValue.token(_lifecycleState),
          'delayMs': LogValue.elapsed(delay),
        },
      );
    }
    state.reconnectRetryAfter = null;
    final socketEpoch = state.socketEpoch;
    state.reconnectTimer = _timer(delay, () {
      state.reconnectTimer = null;
      if (_disposed || state.retired) return;
      if (_liveSuspended) {
        state.reconnectDeferred = true;
        return;
      }
      if (state.reconnectWork != null) {
        state.reconnectRequested = true;
        return;
      }
      // A topology pass or resume sync attached a fresh socket meanwhile;
      // tearing it down for a full reconnect would only re-open it.
      if (state.socketEpoch != socketEpoch &&
          state.socket != null &&
          state.recoveryReady) {
        return;
      }
      late final Future<void> handled;
      handled = _trackGatewayWork(
        state,
        _probeThenReconnect(state)
            .then<void>(
              (_) {},
              onError: (Object error, StackTrace stackTrace) {
                AppLogger.instance.event(
                  error is TimeoutException
                      ? LogEvents.syncHermesSessionTimedOut
                      : LogEvents.syncHermesSessionDegraded,
                  fields: asyncFailureFields(
                    error,
                    source: 'hermes_relay_reconnect',
                    operation: 'schedule_reconnect',
                    category: 'sync',
                    lifecycleState: _lifecycleState,
                  ),
                );
                return _handleReconnectFailure(state, error);
              },
            )
            .whenComplete(() {
              if (state.reconnectWork == handled) state.reconnectWork = null;
              if (state.reconnectRequested) {
                final afterFailure = state.reconnectAfterFailure;
                state.reconnectRequested = false;
                state.reconnectAfterFailure = false;
                _scheduleReconnect(state, afterFailure: afterFailure);
              }
            }),
      );
      state.reconnectWork = handled;
    });
  }

  /// While a gateway is unreachable, spend one cheap read on the relay before
  /// the full reconnect, which pauses the gateway, re-registers the device
  /// (a write), rewrites recovery state and pages events. A refused probe
  /// leaves the gateway exactly as it was and only advances the backoff.
  Future<void> _probeThenReconnect(GatewaySession state) async {
    if (state.unreachable) {
      _verifyIdentity();
      await _relay.listActiveGateways();
      if (_disposed || state.retired) return;
    }
    await _reconnect(state);
  }

  /// Records a relay-level failure against [state]'s reconnect policy.
  ///
  /// Returns whether the failure is one a later reconnect can outlast.
  bool _noteGatewayTransportFailure(GatewaySession state, Object error) {
    final failureClass = classifyHermesRelayFailure(error);
    if (failureClass == HermesRelayFailureClass.other) return false;
    state.unreachable = true;
    if (error is HermesRelayTransportException && error.retryAfter != null) {
      state.reconnectRetryAfter = error.retryAfter;
      state.reconnectNotBefore = _now().add(error.retryAfter!);
    }
    return true;
  }

  /// A socket accepted by the relay proves the gateway reachable again.
  void _noteGatewayReachable(GatewaySession state) {
    state.unreachable = false;
    state.reconnectRetryAfter = null;
    state.reconnectNotBefore = null;
    state.reconnectAttempt = 0;
    _cancelDrainFollowUp(state);
  }

  void _cancelDrainFollowUp(GatewaySession state) {
    state.drainFollowUp = false;
    state.drainFollowUpTimer?.cancel();
    state.drainFollowUpTimer = null;
  }
}
