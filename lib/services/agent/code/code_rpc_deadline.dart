// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../logging/app_logger.dart';
import '../../logging/log_event.dart';

/// Approval refunds work time, but no cell may occupy its worker indefinitely.
const codeCellMaximumLifetime = Duration(seconds: 300);

/// Bounds sandbox work while excluding a pending user approval from its clock.
/// [elapsedTime] lets native fixtures advance time after real admission; the
/// production clock remains a monotonic stopwatch.
Future<T> waitForCodeRpcDeadline<T>(
  Future<T> work, {
  required Duration timeout,
  required bool Function() clockPaused,
  required LogEvent onTimeout,
  Duration? maximumLifetime,
  Duration Function()? elapsedTime,
}) async {
  final deadline = Completer<T>();
  final clock = Stopwatch()..start();
  var elapsed = Duration.zero;
  var last = Duration.zero;
  final ticker = Timer.periodic(const Duration(milliseconds: 50), (_) {
    final now = elapsedTime?.call() ?? clock.elapsed;
    if (!clockPaused()) elapsed += now - last;
    last = now;
    if ((elapsed >= timeout ||
            now >= (maximumLifetime ?? codeCellMaximumLifetime)) &&
        !deadline.isCompleted) {
      AppLogger.instance.event(onTimeout, fields: const {});
      deadline.completeError(TimeoutException('Code RPC timed out', timeout));
    }
  });
  try {
    return await Future.any([work, deadline.future]);
  } finally {
    ticker.cancel();
  }
}
