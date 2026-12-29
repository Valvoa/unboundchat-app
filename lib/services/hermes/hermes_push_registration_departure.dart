// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

typedef HermesLiveSessionStop = Future<void> Function();

/// Account-scoped departure state that survives provider reconstruction.
final class HermesPushRegistrationDepartureState {
  bool _isFenced = false;
  bool _cleanupSucceeded = false;

  bool get isFenced => _isFenced;

  void fence() => _isFenced = true;

  void releaseFailedDeparture() {
    _cleanupSucceeded = false;
    _isFenced = false;
  }
}

/// Fences push registration and drains admitted local work before auth leaves.
final class HermesPushRegistrationDeparture {
  HermesPushRegistrationDeparture({
    required HermesLiveSessionStop stopAndDrainLiveSession,
    HermesPushRegistrationDepartureState? state,
  }) : _stopAndDrainLiveSession = stopAndDrainLiveSession,
       _state = state ?? HermesPushRegistrationDepartureState();

  final HermesLiveSessionStop _stopAndDrainLiveSession;
  final HermesPushRegistrationDepartureState _state;
  Future<void>? _departureInFlight;

  bool get isFenced => _state._isFenced;

  Future<void> prepare() {
    _state.fence();
    final active = _departureInFlight;
    if (active != null) return active;
    if (_state._cleanupSucceeded) return Future<void>.value();
    _state._cleanupSucceeded = false;

    late final Future<void> tracked;
    tracked = Future<void>.sync(_prepare)
        .then((_) => _state._cleanupSucceeded = true)
        .whenComplete(() {
          if (identical(_departureInFlight, tracked)) {
            _departureInFlight = null;
          }
        });
    _departureInFlight = tracked;
    return tracked;
  }

  void rearm({void Function()? notifyResumed}) {
    if (_departureInFlight != null || !_state._cleanupSucceeded) {
      throw StateError('Hermes push departure has not completed');
    }
    _state._cleanupSucceeded = false;
    _state._isFenced = false;
    try {
      notifyResumed?.call();
    } on Object {
      _state._cleanupSucceeded = true;
      _state._isFenced = true;
      rethrow;
    }
  }

  Future<void> _prepare() async {
    final elapsed = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.apiHermesPushDepartureStarted);
    try {
      // Sign-out must remain possible when topology is absent or unreachable.
      // Fencing and draining stop registration writes before auth is cleared.
      await _stopAndDrainLiveSession();
      AppLogger.instance.event(
        LogEvents.apiHermesPushDepartureOk,
        fields: {'elapsedMs': LogValue.elapsed(elapsed.elapsed)},
      );
    } catch (error) {
      AppLogger.instance.event(
        asyncFailureIsTimeout(error)
            ? LogEvents.apiHermesPushDepartureTimedOut
            : LogEvents.apiHermesPushDepartureFailed,
        fields: {
          'elapsedMs': LogValue.elapsed(elapsed.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            asyncFailureIsTimeout(error)
                ? AppErrorCode.providerTimeout
                : AppErrorCode.hermesPushDepartureFailed,
          ),
        },
      );
      rethrow;
    }
  }
}
