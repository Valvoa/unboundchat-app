// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';

void main() {
  late List<String> logLines;

  setUp(() {
    logLines = [];
    AppLogger.instance.installSessionSink(logLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'returns the value when the operation completes within budget',
    () async {
      final result = await boundedRemote(
        Future<String>.value('ready'),
        event: LogEvents.syncPullTimedOut,
        within: const Duration(milliseconds: 50),
      );

      expect(result, 'ready');
      expect(logLines, isEmpty);
    },
  );

  test('throws a typed timeout and logs the event exactly once', () async {
    final operation = Completer<String>();

    await expectLater(
      boundedRemote(
        operation.future,
        event: LogEvents.syncPushTimedOut,
        within: const Duration(milliseconds: 5),
      ),
      throwsA(
        isA<BoundedRemoteTimeout>()
            .having(
              (error) => error.eventId,
              'eventId',
              LogEvents.syncPushTimedOut.id,
            )
            .having(
              (error) => error.budget,
              'budget',
              const Duration(milliseconds: 5),
            )
            .having((error) => error.cause, 'cause', isA<TimeoutException>()),
      ),
    );

    final eventLines = logLines
        .where((line) => line.contains(LogEvents.syncPushTimedOut.id))
        .toList();
    expect(eventLines, hasLength(1));
    expect(eventLines.single, contains('timedOut=true'));
  });

  test('a non-timeout error propagates unchanged and is logged', () async {
    final failure = StateError('test failure');

    try {
      await boundedRemote<void>(
        Future<void>.error(failure),
        event: LogEvents.syncPullTimedOut,
        within: const Duration(milliseconds: 50),
      );
      fail('The remote failure should have propagated.');
    } catch (error) {
      expect(identical(error, failure), isTrue);
      expect(error, isNot(isA<BoundedRemoteTimeout>()));
    }

    // chatapp-5eft: the failure is logged exactly once, but never under the
    // timeout-named id; the generic bounded failure event names it instead.
    expect(
      logLines.where((line) => line.contains(LogEvents.syncPullTimedOut.id)),
      everyElement(contains('boundedEvent=')),
    );
    final eventLines = logLines
        .where(
          (line) =>
              line.contains(LogEvents.performanceBoundedOperationFailed.id),
        )
        .toList();
    expect(eventLines, hasLength(1));
    expect(eventLines.single, contains('timedOut=false'));
    expect(eventLines.single, contains('errorType=StateError'));
  });

  test('boundedRemoteCall constructs and returns a lazy operation', () async {
    var constructed = false;

    final future = boundedRemoteCall(
      () async {
        constructed = true;
        return 42;
      },
      event: LogEvents.syncPullTimedOut,
      within: const Duration(milliseconds: 50),
    );

    expect(constructed, isTrue);
    await expectLater(future, completion(42));
    expect(logLines, isEmpty);
  });

  test('boundedRemoteCall gives lazy operations the same typed timeout', () {
    final operation = Completer<int>();

    expect(
      boundedRemoteCall(
        () => operation.future,
        event: LogEvents.syncCycleTimedOut,
        within: const Duration(milliseconds: 5),
      ),
      throwsA(
        isA<BoundedRemoteTimeout>().having(
          (error) => error.eventId,
          'eventId',
          LogEvents.syncCycleTimedOut.id,
        ),
      ),
    );
  });

  test('SyncTimeouts uses interaction defaults and honours injection', () {
    const defaults = SyncTimeouts();
    const injected = SyncTimeouts(
      read: Duration(milliseconds: 1),
      write: Duration(milliseconds: 2),
      cycle: Duration(milliseconds: 3),
    );

    expect(defaults.read, InteractionBudgets.network);
    expect(defaults.write, InteractionBudgets.network);
    expect(defaults.cycle, InteractionBudgets.longOperation);
    expect(injected.read, const Duration(milliseconds: 1));
    expect(injected.write, const Duration(milliseconds: 2));
    expect(injected.cycle, const Duration(milliseconds: 3));
  });

  test('a timeout never returns a success-shaped value', () async {
    final operation = Completer<String>();
    var returnedValue = false;

    try {
      final value = await boundedRemote(
        operation.future,
        event: LogEvents.syncPushTimedOut,
        within: const Duration(milliseconds: 5),
      );
      returnedValue = true;
      fail('Unexpected timeout result: $value');
    } on BoundedRemoteTimeout {
      // Expected: the remote outcome remains unknown.
    }

    expect(returnedValue, isFalse);
  });
}
