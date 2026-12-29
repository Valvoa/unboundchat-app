// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:async';
import '../../../../../features/agent/domain/agent_capability.dart';

/// Owns URL-image read admission, cancellation and a monotonic whole deadline.
/// Cleanup already issued by its caller retains ownership until settlement.
class VisionUrlReadOperation {
  VisionUrlReadOperation({
    required this.timeout,
    required this.check,
    required List<Future<void>> cancellationSignals,
  }) {
    _clock.start();
    _timer = Timer(timeout, () => _stop(deadline: true));
    for (final signal in cancellationSignals) {
      Future.any([signal, _finished.future]).then<void>(
        (_) {
          if (!_disposed) _stop();
        },
        onError: (Object error, StackTrace stack) {
          AppLogger.instance.event(
            error is TimeoutException
                ? LogEvents.agentRuntimeObservationTimedOut
                : LogEvents.agentRuntimeObservationDegraded,
            fields: asyncFailureFields(
              error,
              source: 'vision_url_read_operation',
              operation: 'initialize',
              category: 'agent',
            ),
          );

          if (!_disposed) _stop();
        },
      );
    }
  }
  final Duration timeout;
  final void Function() check;
  final _clock = Stopwatch();
  final _signal = Completer<void>();
  final _finished = Completer<void>();
  final _waiters = <void Function()>[];
  late final Timer _timer;
  bool _disposed = false;
  bool _stopped = false;
  bool _deadline = false;
  Future<void> get cancellationSignal => _signal.future;
  bool get stopped => _stopped || _disposed;
  void _stop({bool deadline = false}) {
    if (_disposed || _stopped) return;
    _deadline = deadline || _clock.elapsed >= timeout;
    _stopped = true;
    _signal.complete();
    for (final waiter in List<void Function()>.of(_waiters)) {
      waiter();
    }
  }

  Object _error() => _deadline
      ? const VisionUrlReadDeadline()
      : const AgentCapabilityCancelledException();
  void requireCurrent() {
    if (_clock.elapsed >= timeout) _stop(deadline: true);
    if (_stopped) throw _error();
    check();
  }

  Future<T> wait<T>(Future<T> work) async {
    // Observe foreign read errors even if the admission check already fails.
    work.ignore();
    requireCurrent();
    final stopped = Completer<T>();
    void stop() {
      if (!stopped.isCompleted) stopped.completeError(_error());
    }

    _waiters.add(stop);
    try {
      final joined = Future.any<T>([work, stopped.future]);
      final value = await joined;
      requireCurrent();
      return value;
    } finally {
      _waiters.remove(stop);
    }
  }

  void dispose() {
    _disposed = true;
    _timer.cancel();
    _waiters.clear();
    _finished.complete();
  }
}

/// Signals exhaustion of the whole monotonic URL-image admission budget.
class VisionUrlReadDeadline implements Exception {
  const VisionUrlReadDeadline();
}
