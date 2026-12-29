// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/agent/code/code_rpc_deadline.dart';
import 'package:unboundchat/services/logging/log_events.dart';

Future<void> _until(bool Function() condition) async {
  final stop = Stopwatch()..start();
  while (!condition()) {
    if (stop.elapsed > const Duration(seconds: 10)) {
      throw TimeoutException('Expected deadline clock read was not reached.');
    }
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  test(
    'approval refunds cannot exceed the 300-second total wall cap',
    () async {
      expect(codeCellMaximumLifetime, const Duration(seconds: 300));
      await expectLater(
        waitForCodeRpcDeadline(
          Completer<void>().future,
          timeout: const Duration(seconds: 1),
          clockPaused: () => true,
          maximumLifetime: const Duration(milliseconds: 100),
          onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
        ),
        throwsA(isA<TimeoutException>()),
      );
    },
  );

  test('approval longer than one second does not consume its budget', () async {
    final work = Completer<String>();
    var paused = true;
    var settled = false;
    var elapsed = Duration.zero;
    var reads = 0;
    final result = waitForCodeRpcDeadline(
      work.future,
      timeout: const Duration(seconds: 1),
      clockPaused: () => paused,
      onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
      elapsedTime: () {
        reads++;
        return elapsed;
      },
    );
    Object? originalFailure;
    StackTrace? originalFailureStack;
    // Observe rejection before waiting; teardown reports the original failure.
    final observed = result.then<void>(
      (_) {
        settled = true;
      },
      onError: (Object error, StackTrace stack) {
        settled = true;
        originalFailure = error;
        originalFailureStack = stack;
      },
    );
    addTearDown(() async {
      // Restore the original one-second active bound and settle owned work,
      // including when an earlier expectation fails.
      paused = false;
      if (!work.isCompleted) work.complete('approved');
      await observed;
      if (originalFailure != null) {
        Error.throwWithStackTrace(originalFailure!, originalFailureStack!);
      }
    });

    await _until(() => reads > 0);
    elapsed = const Duration(milliseconds: 1400);
    final before = reads;
    await _until(() => reads > before);
    expect(settled, false);
    paused = false;
    work.complete('approved');
    expect(await result, 'approved');
  });

  test('unpaused work still expires at the one second budget', () async {
    await expectLater(
      waitForCodeRpcDeadline(
        Completer<void>().future,
        timeout: const Duration(seconds: 1),
        clockPaused: () => false,
        onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
      ),
      throwsA(isA<TimeoutException>()),
    );
  });

  test('a failed approved operation keeps its original failure', () async {
    final error = StateError('controlled_rpc_failure');
    await expectLater(
      waitForCodeRpcDeadline(
        Future<void>.error(error),
        timeout: const Duration(seconds: 1),
        clockPaused: () => true,
        onTimeout: LogEvents.agentCodeSandboxRunTimedOut,
      ),
      throwsA(same(error)),
    );
  });
}
