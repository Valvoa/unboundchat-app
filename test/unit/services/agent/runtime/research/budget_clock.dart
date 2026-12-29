// SPDX-License-Identifier: MIT
import 'dart:async';

/// Manual deadline clock for tests that also use real in-memory SQLite futures.
class BudgetClock {
  DateTime now = DateTime.utc(2026);
  final _timers = <_BudgetTimer>[];
  Timer timer(Duration delay, void Function() callback) {
    final value = _BudgetTimer(now.add(delay), callback);
    _timers.add(value);
    return value;
  }

  void advance(Duration elapsed) {
    now = now.add(elapsed);
    for (final value in _timers.toList()) {
      if (value.isActive && !value.at.isAfter(now)) {
        value.cancel();
        value.callback();
      }
    }
  }
}

class _BudgetTimer implements Timer {
  _BudgetTimer(this.at, this.callback);
  final DateTime at;
  final void Function() callback;
  @override
  bool isActive = true;
  @override
  int get tick => isActive ? 0 : 1;
  @override
  void cancel() => isActive = false;
}
