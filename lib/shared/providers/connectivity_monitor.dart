// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';

import '../../core/async/bounded.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/logging/startup_zone_errors.dart';

/// Device transport availability, independent of any particular backend.
enum NetworkStatus { online, offline, unknown }

/// Owns snapshot recovery independently of platform change notifications.
/// A transport snapshot is advisory, never permission to attempt a send.
class ConnectivityMonitor with WidgetsBindingObserver {
  ConnectivityMonitor(this._check) {
    _active.add(this);
    WidgetsBinding.instance.addObserver(this);
    unawaited(Future<void>.microtask(() => refresh('startup')));
  }

  // Transport owners report only completed remote I/O, never cached state or
  // an attempted send. No request metadata crosses this boundary.
  static final _active = <ConnectivityMonitor>{};

  static void reportTrafficSuccess() {
    for (final monitor in _active.toList()) {
      monitor._trafficSucceeded();
    }
  }

  // A rolling lease: every completed exchange renews evidence, while losing
  // traffic restores platform authority within the same bounded window.
  static const trafficValidity = Duration(seconds: 15);
  Timer? _trafficExpiry;

  void _trafficSucceeded() {
    if (_disposed) return;
    _generation++;
    _trafficExpiry?.cancel();
    _trafficExpiry = Timer(trafficValidity, () {
      _trafficExpiry = null;
      // Retire positive evidence even if an older platform probe is pending.
      // Unknown keeps polling until a fresh snapshot can settle availability.
      _generation++;
      _publish(NetworkStatus.unknown, 'traffic_expired');
      unawaited(refresh('traffic_expired'));
    });
    _publish(NetworkStatus.online, 'traffic');
  }

  final Future<NetworkStatus> Function() _check;
  final _controller = StreamController<NetworkStatus>();
  Stream<NetworkStatus> get stream => _controller.stream;
  NetworkStatus _status = NetworkStatus.unknown;
  Timer? _retry;
  Future<void>? _pending;
  Completer<NetworkStatus>? _probeResult;
  bool _disposed = false;
  int _generation = 0;
  final _offlineDuration = Stopwatch();
  int _offlineChecks = 0;

  /// Includes the snapshot deadline: recovery takes at most five seconds
  /// after the preceding check completes, even with no platform event, unless
  /// repeated snapshot failures have backed the retry off.
  static const retryInterval = Duration(seconds: 3);
  static const probeTimeout = Duration(seconds: 2);

  /// A snapshot that keeps failing can cost a platform client and a log row
  /// per attempt, so the retry doubles after this many consecutive failures.
  static const failuresBeforeBackoff = 3;
  static const maxRetryInterval = Duration(minutes: 5);
  int _failedProbes = 0;

  Duration get _retryDelay {
    var delay = retryInterval;
    for (var i = failuresBeforeBackoff; i < _failedProbes; i++) {
      delay *= 2;
      if (delay >= maxRetryInterval) return maxRetryInterval;
    }
    return delay;
  }

  void observe(NetworkStatus status) {
    _generation++;
    _failedProbes = 0;
    _publish(status, 'platform_stream');
  }

  void sourceFailed(Object error, StackTrace stack) {
    // The raw platform provider reports stream failures. Keep retrying snapshots
    // even when notifications have stopped, without inventing an offline result.
    _schedule();
  }

  void _publish(NetworkStatus status, String source) {
    if (_disposed) return;
    // A platform transport hint cannot contradict a recent remote response.
    if (_trafficExpiry != null && status != NetworkStatus.online) {
      status = NetworkStatus.online;
    }
    if (status != _status) {
      if (status == NetworkStatus.offline) {
        _offlineDuration
          ..reset()
          ..start();
        _offlineChecks = 0;
        AppLogger.instance.event(
          LogEvents.apiConnectivityOfflineDegraded,
          fields: {
            'source': LogValue.token(source),
            'durationMs': LogValue.elapsed(Duration.zero),
          },
        );
      } else if (status == NetworkStatus.online &&
          _status == NetworkStatus.offline) {
        _offlineDuration.stop();
        AppLogger.instance.event(
          LogEvents.apiConnectivityOfflineOk,
          fields: {
            'source': LogValue.token(source),
            'durationMs': LogValue.elapsed(_offlineDuration.elapsed),
            'checkCount': LogValue.count(_offlineChecks),
          },
        );
      }
      _status = status;
      _controller.add(status);
    }
    _schedule();
  }

  void _schedule() {
    _retry?.cancel();
    if (_disposed || _status == NetworkStatus.online) return;
    _retry = Timer(_retryDelay, () => unawaited(refresh('offline_timer')));
  }

  /// Coalesces callers; stale snapshots cannot overwrite newer stream evidence.
  Future<void> refresh(String source) {
    if (_disposed) return Future.value();
    return _pending ??= _probe(source).whenComplete(() => _pending = null);
  }

  Future<void> _probe(String source) async {
    final generation = _generation;
    // Complete synchronously on retirement so Future.timeout cancels its
    // deadline during dispose, rather than leaving it alive until a microtask.
    final result = Completer<NetworkStatus>.sync();
    _probeResult = result;
    _retry?.cancel();
    if (_status == NetworkStatus.offline) _offlineChecks++;
    try {
      final probe = bounded(
        result.future,
        within: probeTimeout,
        onTimeout: LogEvents.apiConnectivityProbeFailed,
        fields: {'source': LogValue.token(source)},
      );
      unawaited(
        Future<NetworkStatus>.sync(
          () => runWithErrorSource('connectivity_snapshot', _check),
        ).then(
          (status) {
            if (!result.isCompleted) result.complete(status);
          },
          // log-hygiene: ignore live failures propagate to bounded via result.completeError; retired probes are already settled.
          onError: (Object error, StackTrace stack) {
            // bounded owns live probe diagnostics. Retired probes have already
            // settled; consume late platform failures without publishing them.
            if (!result.isCompleted) result.completeError(error, stack);
          },
        ),
      );
      final status = await probe;
      _failedProbes = 0;
      if (!_disposed && generation == _generation) _publish(status, source);
    } catch (_) {
      // Diagnostic owner: bounded reports the failed snapshot, retaining the
      // last observation while the timer retries independently of the stream.
      _failedProbes++;
    } finally {
      _probeResult = null;
      if (!_disposed) _schedule();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) return;
    _failedProbes = 0;
    unawaited(refresh('resume'));
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _active.remove(this);
    _trafficExpiry?.cancel();
    final result = _probeResult;
    if (result != null && !result.isCompleted) {
      result.complete(NetworkStatus.unknown);
    }
    _retry?.cancel();
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_controller.close());
  }
}
