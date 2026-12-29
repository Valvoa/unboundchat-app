// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' show ClientException;
import 'package:unboundchat/core/async/bounded.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_fields.dart';

void main() {
  late List<String> emittedLines;

  setUp(() {
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(AppLogger.instance.clearSessionSink);

  test(
    'generic failure event becomes timed out with a stable reason',
    () async {
      await boundedOr<int>(
        Completer<int>().future,
        fallback: -1,
        within: const Duration(milliseconds: 1),
        onFailure: LogEvents.agentOrchestratorRunFailed,
      );
      expect(
        emittedLines.single,
        contains('event=performance.bounded_operation.timed_out'),
      );
      expect(
        emittedLines.single,
        contains('boundedEvent=agent_orchestrator_run_failed'),
      );
      expect(emittedLines.single, contains('reason=deadline_exceeded'));
      expect(emittedLines.single, contains('errorCode=operation_timed_out'));
      expect(emittedLines.single, isNot(contains('ERROR')));
    },
  );

  test(
    'untyped bounded failure says why without exporting its message',
    () async {
      await boundedOr<int>(
        Future.error(StateError('PRIVATE_FAILURE_CANARY')),
        fallback: -1,
        within: const Duration(seconds: 1),
        onFailure: LogEvents.syncPushTimedOut,
      );
      expect(emittedLines.single, contains('reason=invalid_state'));
      expect(
        emittedLines.single,
        contains('errorCode=operation_invalid_state'),
      );
      expect(emittedLines.single, isNot(contains('PRIVATE_FAILURE_CANARY')));
    },
  );

  test('bounded returns the value when the future completes in time', () async {
    final result = await bounded(
      Future.value(42),
      within: const Duration(milliseconds: 20),
      onTimeout: LogEvents.syncPushTimedOut,
    );

    expect(result, 42);
    expect(emittedLines, isEmpty);
  });

  test('bounded throws TimeoutException and logs exactly once', () async {
    final pending = Completer<int>();

    await expectLater(
      bounded(
        pending.future,
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.syncPushTimedOut,
      ),
      throwsA(isA<TimeoutException>()),
    );

    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('WARNING'),
        contains('event=sync.push.timed_out'),
        contains('timedOut=true'),
        contains('errorType=TimeoutException'),
      ),
    );
  });

  for (final deadline in [false, true]) {
    test(
      'domain reporter owns the terminal error; deadline=$deadline',
      () async {
        final failure = StateError('PRIVATE_FAILURE_CANARY');
        final reported = <Object>[];
        await expectLater(
          bounded<int>(
            deadline ? Completer<int>().future : Future.error(failure),
            within: const Duration(milliseconds: 1),
            onTimeout: LogEvents.apiAgentCredentialsTimedOut,
            reportError: (error, elapsed) {
              reported.add(error);
              expect(elapsed, greaterThanOrEqualTo(Duration.zero));
              AppLogger.instance.event(
                deadline
                    ? LogEvents.apiAgentCredentialsTimedOut
                    : LogEvents.apiAgentCredentialsFailed,
                fields: failureReasonFields(
                  error,
                  fallbackCode: AppErrorCode.agentCredentialsRemoteFailed,
                ),
              );
            },
          ),
          throwsA(deadline ? isA<TimeoutException>() : same(failure)),
        );
        expect(reported, hasLength(1));
        expect(emittedLines, hasLength(1));
        expect(emittedLines.single, contains('event=api.agent_credentials.'));
        expect(emittedLines.single, isNot(contains('PRIVATE_FAILURE_CANARY')));
      },
    );
  }

  for (final event in [
    LogEvents.syncPushTimedOut,
    LogEvents.chatSendMessageFailed,
  ]) {
    test(
      'bounded preserves explicit cancellation with caller ${event.id}',
      () async {
        const cancellation = AsyncOperationCancelledException(
          'binding_retired',
        );
        await expectLater(
          bounded(
            Future<int>.error(cancellation),
            within: const Duration(seconds: 1),
            onTimeout: event,
          ),
          throwsA(same(cancellation)),
        );
        expect(emittedLines, hasLength(1));
        expect(
          emittedLines.single,
          contains('event=performance.bounded_operation.cancelled'),
        );
        expect(emittedLines.single, contains('WARNING'));
        expect(emittedLines.single, contains('reason=binding_retired'));
        expect(
          emittedLines.single,
          contains('errorCode=async_operation_cancelled'),
        );
        expect(emittedLines.single, contains('boundedEvent='));
      },
    );
    test(
      'boundedOr preserves explicit cancellation with caller ${event.id}',
      () async {
        final result = await boundedOr(
          Future<int>.error(
            const AsyncOperationCancelledException('owner_closed'),
          ),
          fallback: -1,
          within: const Duration(seconds: 1),
          onFailure: event,
        );
        expect(result, -1);
        expect(emittedLines, hasLength(1));
        expect(
          emittedLines.single,
          contains('event=performance.bounded_operation.cancelled'),
        );
        expect(emittedLines.single, contains('reason=owner_closed'));
        expect(
          emittedLines.single,
          contains('errorCode=async_operation_cancelled'),
        );
        expect(emittedLines.single, isNot(contains('ERROR')));
      },
    );
  }

  test('bounded rethrows a non-timeout error after logging', () async {
    final failure = StateError('test failure');

    await expectLater(
      bounded(
        Future<int>.error(failure),
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.chatSendMessageFailed,
      ),
      throwsA(same(failure)),
    );

    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('ERROR'),
        contains('event=chat.send_message.failed'),
        contains('timedOut=false'),
        contains('errorType=StateError'),
      ),
    );
  });

  test('bounded never labels a non-timeout error as a timeout', () async {
    // chatapp-5eft: the id is what field triage reads first, so a
    // `timed_out` event must not be emitted for an error that was not a
    // timeout. It is logged once under the generic bounded failure event,
    // which names the caller's event.
    final failure = StateError('test failure');

    await expectLater(
      bounded(
        Future<int>.error(failure),
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.syncPushTimedOut,
      ),
      throwsA(same(failure)),
    );

    expect(emittedLines, hasLength(1));
    final line = emittedLines.single;
    expect(line, contains(LogEvents.performanceBoundedOperationFailed.id));
    expect(line, contains('boundedEvent=sync_push_timed_out'));
    expect(line, contains('timedOut=false'));
    expect(line, isNot(contains('event=sync.push.timed_out')));
  });

  test('bounded stays silent for an error its owner reported', () async {
    final failure = StateError('test failure');

    await expectLater(
      bounded(
        Future<int>.error(failure),
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.syncPushTimedOut,
        reportedElsewhere: (error) => identical(error, failure),
      ),
      throwsA(same(failure)),
    );

    expect(emittedLines, isEmpty);
  });

  test('bounded logs as before when the error was not reported', () async {
    final failure = StateError('test failure');

    await expectLater(
      bounded(
        Future<int>.error(failure),
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.syncPushTimedOut,
        reportedElsewhere: (_) => false,
      ),
      throwsA(same(failure)),
    );
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains(LogEvents.performanceBoundedOperationFailed.id),
        contains('boundedEvent=sync_push_timed_out'),
        contains('timedOut=false'),
      ),
    );

    emittedLines.clear();
    await expectLater(
      bounded(
        Completer<int>().future,
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.syncPushTimedOut,
        reportedElsewhere: (_) => false,
      ),
      throwsA(isA<TimeoutException>()),
    );
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(contains('event=sync.push.timed_out'), contains('timedOut=true')),
    );
  });

  test('bounded gives a broken transport its network class', () async {
    // A connection closed mid-response is a network failure, not an
    // unclassified bounded one.
    const failure = HttpException('closed');

    await expectLater(
      bounded(
        Future<int>.error(failure),
        within: const Duration(milliseconds: 20),
        onTimeout: LogEvents.syncPushTimedOut,
      ),
      throwsA(same(failure)),
    );

    final line = emittedLines.single;
    expect(line, contains(LogEvents.performanceBoundedOperationFailed.id));
    expect(line, contains('boundedEvent=sync_push_timed_out'));
    expect(line, contains('reason=transport_error'));
    expect(line, contains('errorCode=provider_network_error'));
    expect(line, isNot(contains('errorCode=bounded_operation_failed')));
  });

  test(
    'bounded keeps a read deadline on an open connection a timeout',
    () async {
      // package:http reports a socket read deadline as a ClientException; the
      // request may have landed, so the outcome is unknown like any timeout.
      final failure = ClientException('Connection timed out');

      await expectLater(
        bounded(
          Future<int>.error(failure),
          within: const Duration(milliseconds: 20),
          onTimeout: LogEvents.syncPushTimedOut,
        ),
        throwsA(same(failure)),
      );

      final line = emittedLines.single;
      expect(line, contains('event=sync.push.timed_out'));
      expect(line, contains('reason=deadline_exceeded'));
      expect(line, contains('errorCode=provider_timeout'));
      expect(line, contains('timedOut=true'));
    },
  );

  test('boundedOr never labels a non-timeout failure as a timeout', () async {
    final result = await boundedOr<int>(
      Future<int>.error(StateError('test failure')),
      fallback: -1,
      within: const Duration(milliseconds: 20),
      onFailure: LogEvents.syncPushTimedOut,
    );

    expect(result, -1);
    expect(emittedLines, hasLength(1));
    final line = emittedLines.single;
    expect(line, contains(LogEvents.performanceBoundedOperationFailed.id));
    expect(line, contains('boundedEvent=sync_push_timed_out'));
    expect(line, contains('timedOut=false'));
    expect(line, isNot(contains('event=sync.push.timed_out')));
  });

  test('boundedOr returns the value without logging on success', () async {
    final result = await boundedOr(
      Future.value(42),
      fallback: -1,
      within: const Duration(milliseconds: 20),
      onFailure: LogEvents.chatNewChatAdmissionDegraded,
    );

    expect(result, 42);
    expect(emittedLines, isEmpty);
  });

  test('boundedOr returns fallback on timeout and never throws', () async {
    final pending = Completer<int>();

    final result = await boundedOr(
      pending.future,
      fallback: -1,
      within: const Duration(milliseconds: 20),
      onFailure: LogEvents.chatNewChatAdmissionDegraded,
    );

    expect(result, -1);
    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      allOf(
        contains('event=performance.bounded_operation.timed_out'),
        contains('timedOut=true'),
        contains('errorType=TimeoutException'),
      ),
    );
  });

  test('boundedOr returns fallback on failure and never throws', () async {
    final result = await boundedOr(
      Future<int>.error(StateError('test failure')),
      fallback: -1,
      within: const Duration(milliseconds: 20),
      onFailure: LogEvents.chatNewChatAdmissionDegraded,
    );

    expect(result, -1);
    expect(emittedLines, hasLength(1));
    expect(emittedLines.single, contains('timedOut=false'));
    expect(emittedLines.single, contains('errorType=StateError'));
  });

  test('failure line carries elapsedMs and caller fields', () async {
    await boundedOr(
      Future<int>.error(StateError('test failure')),
      fallback: -1,
      within: const Duration(milliseconds: 20),
      onFailure: LogEvents.chatNewChatAdmissionDegraded,
      fields: {'attempted': LogValue.count(7)},
    );

    expect(emittedLines, hasLength(1));
    expect(
      emittedLines.single,
      matches(RegExp(r'attempted=7 elapsedMs=\d+ timedOut=false')),
    );
  });
}
