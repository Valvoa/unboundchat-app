// SPDX-License-Identifier: MIT
import 'dart:async';

/// Advances only deadline timers, leaving file/SQLite completion events real.
/// This avoids adding a dependency or trapping I/O in a fake microtask queue.
class ControlledDeadlineClock {
  Duration _elapsed = Duration.zero;
  final _timers = <_DeadlineTimer>[];

  bool get hasPendingTimer => _timers.any((timer) => timer.isActive);

  Timer timer(Duration duration, void Function() callback) {
    final timer = _DeadlineTimer(
      _elapsed + duration,
      Zone.current.bindCallback(callback),
    );
    _timers.add(timer);
    return timer;
  }

  /// Keep other timers real, even when cleanup reuses the work budget.
  Future<T> runWithDeadline<T>(
    Duration deadline,
    Future<T> Function() operation,
  ) {
    var captured = false;
    return _run(
      operation,
      control: (duration) {
        if (captured || duration != deadline) return false;
        captured = true;
        return true;
      },
    );
  }

  Future<T> run<T>(Future<T> Function() operation) => _run(operation);

  Future<T> _run<T>(
    Future<T> Function() operation, {
    bool Function(Duration)? control,
  }) => runZoned(
    operation,
    zoneSpecification: ZoneSpecification(
      createTimer: (self, parent, zone, duration, callback) =>
          duration == Duration.zero || !(control?.call(duration) ?? true)
          ? parent.createTimer(zone, duration, callback)
          : timer(duration, zone.bindCallback(callback)),
    ),
  );

  void elapse(Duration duration) {
    final target = _elapsed + duration;
    while (true) {
      final pending =
          _timers
              .where((timer) => timer.isActive && timer.deadline <= target)
              .toList()
            ..sort((a, b) => a.deadline.compareTo(b.deadline));
      if (pending.isEmpty) break;
      final next = pending.first;
      _elapsed = next.deadline;
      next.fire();
    }
    _elapsed = target;
  }
}

class _DeadlineTimer implements Timer {
  _DeadlineTimer(this.deadline, this.callback);
  final Duration deadline;
  final void Function() callback;
  bool _active = true;
  int _tick = 0;

  void fire() {
    if (!_active) return;
    _active = false;
    _tick = 1;
    callback();
  }

  @override
  void cancel() => _active = false;
  @override
  bool get isActive => _active;
  @override
  int get tick => _tick;
}
