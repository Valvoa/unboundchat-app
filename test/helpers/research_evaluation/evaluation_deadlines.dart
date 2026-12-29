// SPDX-License-Identifier: MIT
import 'dart:async';

// Eight Flutter shards and the browser side lane share the slow gate CPU.
// These guard hangs, not latency: real I/O may take several seconds to start.
const evaluationFixtureWait = Duration(seconds: 10);
const evaluationRetirementWait = Duration(seconds: 15);

/// A controlled fixture can expire the real task wait after its effect starts.
/// Normal evaluation retains Future.timeout and the manifest's remaining budget.
Future<T> waitForEvaluationDeadline<T>(
  Future<T> work,
  Duration remaining, {
  Timer Function(Duration, void Function())? deadlineTimer,
  String deadlineCode = 'evaluation_task_deadline',
}) async {
  if (deadlineTimer == null) return work.timeout(remaining);
  final expired = Completer<T>();
  final timer = deadlineTimer(remaining, () {
    if (!expired.isCompleted) {
      expired.completeError(TimeoutException(deadlineCode));
    }
  });
  try {
    return await Future.any([work, expired.future]);
  } finally {
    timer.cancel();
  }
}
