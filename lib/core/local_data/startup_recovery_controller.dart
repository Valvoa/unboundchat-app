// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';

import '../async/bounded.dart';
import '../config/interaction_budgets.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';

/// Process-local startup state. No identity or server message reaches the view.
enum StartupRecoveryStatus {
  initializing,
  retrying,
  offline,
  paused,
  unresolved,
  ready,
}

enum StartupRecoveryPausedReason {
  user,
  background,
  inventoryUnqualified,
  automaticRetriesExhausted,
  server,
}

/// Readiness is explicit: selecting an identity alone never grants access.
@immutable
final class StartupRecoveryResult {
  const StartupRecoveryResult(
    this.status, {
    this.retryDelay,
    this.pausedReason,
    this.accountDeletionStarted = false,
    this.retryUnavailable = false,
  });

  const StartupRecoveryResult.ready() : this(StartupRecoveryStatus.ready);

  final StartupRecoveryStatus status;
  final Duration? retryDelay;
  final StartupRecoveryPausedReason? pausedReason;

  /// An unresolved startup alone does not establish a deletion intent.
  final bool accountDeletionStarted;

  /// A retry in this process is unlikely to help; the next launch may.
  final bool retryUnavailable;

  bool get isReady => status == StartupRecoveryStatus.ready;
}

/// Authority passed through a cutover, checked after each asynchronous stage.
final class StartupRecoveryAttempt {
  const StartupRecoveryAttempt({
    required this.isCurrent,
    required this.retryHermesCleanup,
  });

  final bool Function() isCurrent;
  final bool retryHermesCleanup;
}

/// Owns observation and retry scheduling, never the deletion implementation.
///
/// A deadline ends observation only. The live operation still owns its lock,
/// and its settlement is observed even after this owner is invalidated.
final class StartupRecoveryController extends ChangeNotifier {
  StartupRecoveryController({
    required Future<StartupRecoveryResult> Function(StartupRecoveryAttempt)
    attempt,
    this.deadline = InteractionBudgets.network,
    DateTime Function()? clock,
    bool Function()? isCurrent,
  }) : _isCurrent = isCurrent,
       _attempt = attempt,
       _clock = clock ?? DateTime.now;

  final Future<StartupRecoveryResult> Function(StartupRecoveryAttempt) _attempt;
  final bool Function()? _isCurrent;
  final Duration deadline;
  final DateTime Function() _clock;
  StartupRecoveryResult _state = const StartupRecoveryResult(
    StartupRecoveryStatus.initializing,
  );
  StartupRecoveryResult get state => _state;
  bool get isReady => _state.isReady;
  bool get isBusy => _inFlight;
  bool get hasScheduledRetry => _timer?.isActive ?? false;
  int get epoch => _epoch;

  final Completer<bool> _readiness = Completer<bool>();

  /// True only after full completion; false retires a waiting continuation.
  /// Observation deadlines never release this gate.
  Future<bool> get whenReady => _readiness.future;

  Future<void> _settlement = Future<void>.value();

  /// Unlike the observation deadline, this waits for all writes to stop.
  Future<void> get whenSettled => _settlement;

  int _epoch = 0;
  bool _valid = true;
  bool _disposed = false;
  bool _foreground = true;
  bool _userPaused = false;
  bool _inFlight = false;
  Future<void>? _observation;
  Timer? _timer;
  DateTime? _retryAt;
  StartupRecoveryResult? _lastResult;

  /// Start or explicitly retry. Repeated taps share the same observation.
  Future<void> retry() {
    if (!_valid || isReady) return Future<void>.value();
    if (_inFlight) return _observation ?? Future<void>.value();
    _userPaused = false;
    if (!_foreground) return Future<void>.value();
    final retryAt = _retryAt;
    if (retryAt != null && _clock().isBefore(retryAt)) {
      _schedule();
      return Future<void>.value();
    }
    return _start(manual: true);
  }

  Future<void> _start({required bool manual}) {
    if (!_valid || _inFlight || !_foreground || _userPaused || isReady) {
      return Future<void>.value();
    }
    _timer?.cancel();
    _timer = null;
    _retryAt = null;
    final capturedEpoch = ++_epoch;
    bool current() =>
        _valid && capturedEpoch == _epoch && (_isCurrent?.call() ?? true);
    final retryCleanup =
        manual &&
        _lastResult?.pausedReason ==
            StartupRecoveryPausedReason.automaticRetriesExhausted;
    _inFlight = true;
    final observed = Completer<void>();
    _observation = observed.future;
    _publish(const StartupRecoveryResult(StartupRecoveryStatus.retrying));
    final operation =
        Future<StartupRecoveryResult>.sync(() {
          if (!current()) {
            return const StartupRecoveryResult(
              StartupRecoveryStatus.unresolved,
            );
          }
          return _attempt(
            StartupRecoveryAttempt(
              isCurrent: current,
              retryHermesCleanup: retryCleanup,
            ),
          );
        }).then(
          (result) {
            _inFlight = false;
            if (current()) _settle(result);
          },
          onError: (Object error, StackTrace stackTrace) {
            _inFlight = false;
            AppLogger.instance.event(
              LogEvents.storageAccountDeletionCutoverFailed,
              error: error,
              stackTrace: stackTrace,
            );
            if (current()) {
              _settle(
                const StartupRecoveryResult(StartupRecoveryStatus.unresolved),
              );
            }
          },
        );
    _settlement = operation;
    unawaited(_observe(operation, current, observed));
    return observed.future;
  }

  Future<void> _observe(
    Future<void> operation,
    bool Function() current,
    Completer<void> observed,
  ) async {
    // boundedOr logs the deadline; the original operation still has both
    // settlement handlers attached and retains its partition lock.
    var settled = false;
    await boundedOr<void>(
      operation.then((_) => settled = true),
      fallback: null,
      within: deadline,
      onFailure: LogEvents.storageLocalDataPartitionRetryFailed,
    );
    if (!settled && current()) {
      _publish(const StartupRecoveryResult(StartupRecoveryStatus.unresolved));
    }
    observed.complete();
  }

  void _settle(StartupRecoveryResult result) {
    _lastResult = result;
    if (result.isReady) {
      _publish(result);
      if (_valid && !_readiness.isCompleted) _readiness.complete(true);
      return;
    }
    if (result.status == StartupRecoveryStatus.retrying &&
        result.retryDelay != null) {
      _retryAt = _clock().add(result.retryDelay!);
    }
    if (_userPaused || !_foreground) {
      _publishPaused();
    } else {
      _publish(result);
      _schedule();
    }
  }

  void _schedule() {
    _timer?.cancel();
    _timer = null;
    if (!_valid || _userPaused || !_foreground || _inFlight) return;
    final retryAt = _retryAt;
    if (retryAt == null) return;
    _publish(_lastResult!);
    if (!_valid || _userPaused || !_foreground || _inFlight) return;
    final capturedEpoch = _epoch;
    final remaining = retryAt.difference(_clock());
    _timer = Timer(remaining.isNegative ? Duration.zero : remaining, () {
      _timer = null;
      if (!_valid || capturedEpoch != _epoch) return;
      unawaited(_start(manual: false));
    });
  }

  /// Stops local waits, not server work or a live local cutover.
  void pause() {
    if (!_valid || isReady) return;
    _userPaused = true;
    _timer?.cancel();
    _timer = null;
    _publishPaused();
  }

  /// Backgrounding cancels waits without discarding the server's retry date.
  void setForeground(bool foreground) {
    if (!_valid || isReady || _foreground == foreground) return;
    _foreground = foreground;
    if (!foreground) {
      _timer?.cancel();
      _timer = null;
      _publishPaused();
    } else if (!_userPaused) {
      if (_inFlight) {
        _publish(const StartupRecoveryResult(StartupRecoveryStatus.unresolved));
      } else {
        _publish(
          _lastResult ??
              const StartupRecoveryResult(StartupRecoveryStatus.initializing),
        );
        if (_lastResult == null) {
          unawaited(_start(manual: false));
        } else {
          _schedule();
        }
      }
    }
  }

  void _publishPaused() {
    _publish(
      StartupRecoveryResult(
        StartupRecoveryStatus.paused,
        accountDeletionStarted: _lastResult?.accountDeletionStarted ?? false,
        pausedReason: _userPaused
            ? StartupRecoveryPausedReason.user
            : StartupRecoveryPausedReason.background,
      ),
    );
  }

  void _publish(StartupRecoveryResult value) {
    if (!_valid) return;
    _state = value;
    notifyListeners();
  }

  /// Retires this identity's authority. A new identity needs a new owner.
  /// The old operation must still settle before its container is released.
  void invalidate() {
    if (!_valid) return;
    _epoch++;
    _timer?.cancel();
    _timer = null;
    _state = const StartupRecoveryResult(StartupRecoveryStatus.unresolved);
    _valid = false;
    if (!_readiness.isCompleted) _readiness.complete(false);
    notifyListeners();
  }

  @override
  void dispose() {
    if (_disposed) return;
    _valid = false;
    _epoch++;
    _timer?.cancel();
    _timer = null;
    _state = const StartupRecoveryResult(StartupRecoveryStatus.unresolved);
    _disposed = true;
    if (!_readiness.isCompleted) _readiness.complete(false);
    super.dispose();
  }
}
