// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import '../../../../../helpers/research_native/native_fixture_signals.dart';
import '../research/budget_clock.dart';

void main() {
  test('waits for a complete native receipt after delayed startup', () async {
    final root = await Directory.systemTemp.createTemp('native-signal-');
    try {
      final requests = File('${root.path}/requests.jsonl')
        ..writeAsStringSync('');
      final clock = BudgetClock();
      var observed = false;
      Object? failure;
      final waiting = runZoned(
        () => waitForCapturedRequest(root, 'held_native_command').then<void>(
          (_) => observed = true,
          onError: (Object error, StackTrace stack) => failure = error,
        ),
        zoneSpecification: ZoneSpecification(
          createTimer: (_, _, _, delay, callback) =>
              clock.timer(delay, callback),
        ),
      );

      // Native work can be descheduled without changing its eventual outcome.
      // Advance the host deadline without spending real time or completing I/O.
      clock.advance(const Duration(seconds: 11));
      await Future<void>.value();
      expect(observed, isFalse);
      requests.writeAsStringSync('{"kind":"held_native_command"}\n');
      await waiting;
      expect(failure, isNull);
      expect(observed, isTrue);
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('fails when the owner settles without the requested receipt', () async {
    final root = await Directory.systemTemp.createTemp('native-signal-');
    try {
      File('${root.path}/requests.jsonl').writeAsStringSync('');
      final settled = Completer<void>();
      final waiting = expectLater(
        waitForCapturedRequest(
          root,
          'held_native_command',
          ownerSettled: settled.future,
        ),
        throwsA(
          isA<StateError>().having(
            (error) => error.message,
            'message',
            'native_fixture_owner_settled_before_signal',
          ),
        ),
      );
      settled.complete();
      await waiting;
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('a final durable receipt wins over owner settlement', () async {
    final root = await Directory.systemTemp.createTemp('native-signal-');
    try {
      final requests = File('${root.path}/requests.jsonl')
        ..writeAsStringSync('');
      final settled = Completer<void>();
      final waiting = waitForCapturedRequest(
        root,
        'held_native_command',
        ownerSettled: settled.future,
      );
      requests.writeAsStringSync('{"kind":"held_native_command"}\n');
      settled.complete();
      await waiting;
    } finally {
      await root.delete(recursive: true);
    }
  });

  test('propagates an owner failure while its receipt is pending', () async {
    final root = await Directory.systemTemp.createTemp('native-signal-');
    try {
      File('${root.path}/requests.jsonl').writeAsStringSync('');
      final settled = Completer<void>();
      final error = StateError('native_owner_failed');
      final waiting = expectLater(
        waitForCapturedRequest(
          root,
          'held_native_command',
          ownerSettled: settled.future,
        ),
        throwsA(same(error)),
      );
      settled.completeError(error);
      await waiting;
    } finally {
      await root.delete(recursive: true);
    }
  });

  test(
    'an existing receipt leaves later owner errors with its caller',
    () async {
      final root = await Directory.systemTemp.createTemp('native-signal-');
      try {
        File(
          '${root.path}/requests.jsonl',
        ).writeAsStringSync('{"kind":"held_native_command"}\n');
        final settled = Completer<void>();
        await waitForCapturedRequest(
          root,
          'held_native_command',
          ownerSettled: settled.future,
        );
        final handled = expectLater(settled.future, throwsStateError);
        settled.completeError(StateError('owner_failure_after_receipt'));
        await handled;
      } finally {
        await root.delete(recursive: true);
      }
    },
  );

  test('ignores incomplete records and unrelated filesystem events', () async {
    final root = await Directory.systemTemp.createTemp('native-signal-');
    try {
      final requests = File('${root.path}/requests.jsonl')
        ..writeAsStringSync('');
      final partialSeen = Completer<void>();
      const partial = '{"kind":"held_native_command"}';
      var observed = false;
      // The outer observer exposes when the actual watch has read partial data.
      final inspected = waitForNativeFixtureSignal(root, () {
        if (requests.readAsStringSync() == partial) {
          if (!partialSeen.isCompleted) partialSeen.complete();
        }
        return requests.readAsStringSync().endsWith('\n');
      });
      final waiting = waitForCapturedRequest(
        root,
        'held_native_command',
      ).then((_) => observed = true);
      requests.writeAsStringSync(partial);
      File('${root.path}/unrelated').writeAsStringSync('');
      await partialSeen.future;
      expect(observed, isFalse);
      requests.writeAsStringSync('\n', mode: FileMode.append);
      await Future.wait([inspected, waiting]);
      expect(observed, isTrue);
    } finally {
      await root.delete(recursive: true);
    }
  });
}
