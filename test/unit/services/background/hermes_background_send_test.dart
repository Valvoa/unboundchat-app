// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/background/hermes_background_send.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;
  setUp(() {
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  test('OS wake is durable before accepted send commits', () async {
    final order = <String>[];
    final scheduled = Completer<void>();
    final owner = HermesBackgroundSend(
      schedule: () async {
        order.add('schedule');
        await scheduled.future;
      },
    );
    final accepted = owner.accept(() async => order.add('commit'));
    await Future<void>.delayed(Duration.zero);
    expect(order, ['schedule']);
    expect(owner.admitting, isTrue);
    scheduled.complete();
    await accepted;
    expect(order, ['schedule', 'commit']);
    expect(owner.admitting, isFalse);
    expect(logs.join('\n'), contains('sync.hermes_background_schedule.ok'));
  });

  test('scheduler failure cannot acknowledge a durable send', () async {
    var committed = false;
    final owner = HermesBackgroundSend(
      schedule: () async {
        throw StateError('scheduler unavailable');
      },
    );
    await expectLater(
      owner.accept(() async {
        committed = true;
      }),
      throwsStateError,
    );
    expect(committed, isFalse);
    expect(owner.admitting, isFalse);
    expect(logs.join('\n'), contains('sync.hermes_background_send.failed'));
    expect(logs.join('\n'), contains('phase=schedule'));
  });

  test('a failed drain logs its code and the next wake retries', () async {
    final owner = HermesBackgroundSend(schedule: () async {});
    expect(
      await owner.run(() async => throw StateError('synthetic content')),
      isFalse,
    );
    expect(logs.join('\n'), contains('sync.hermes_background_send.failed'));
    expect(
      logs.join('\n'),
      contains('errorCode=hermes_background_send_failed'),
    );
    expect(logs.join('\n'), isNot(contains('synthetic content')));
    expect(await owner.run(() async => true), isTrue);
    expect(logs.join('\n'), contains('sync.hermes_background_send.ok'));
  });

  test('an unknown deadline logs timedOut and remains retryable', () async {
    final owner = HermesBackgroundSend(schedule: () async {});
    expect(await owner.run(() async => false), isFalse);
    expect(logs.join('\n'), contains('sync.hermes_background_send.timed_out'));
    expect(
      logs.join('\n'),
      contains('errorCode=hermes_background_send_pending'),
    );
    expect(
      logs.join('\n'),
      isNot(contains('sync.hermes_background_send.failed')),
    );
    expect(await owner.run(() async => true), isTrue);
  });

  test(
    'schedule timeout is unknown and never commits local acceptance',
    () async {
      var committed = false;
      final owner = HermesBackgroundSend(
        schedule: () async => throw TimeoutException('synthetic'),
      );
      await expectLater(
        owner.accept(() async {
          committed = true;
        }),
        throwsA(isA<TimeoutException>()),
      );
      expect(committed, isFalse);
      expect(owner.admitting, isFalse);
      expect(
        logs.join('\n'),
        contains('sync.hermes_background_send.timed_out'),
      );
      expect(logs.join('\n'), contains('phase=schedule'));
    },
  );

  test(
    'duplicate wake joins original drain and failure permits retry',
    () async {
      final owner = HermesBackgroundSend(schedule: () async {});
      final done = Completer<bool>();
      var calls = 0;
      Future<bool> drain() {
        calls++;
        return done.future;
      }

      final first = owner.run(drain);
      final duplicate = owner.run(drain);
      expect(identical(first, duplicate), isTrue);
      done.complete(false);
      expect(await first, isFalse);
      expect(calls, 1);
      expect(
        await owner.run(() async {
          calls++;
          return true;
        }),
        isTrue,
      );
      expect(calls, 2);
    },
  );
}
