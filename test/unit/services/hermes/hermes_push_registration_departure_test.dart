// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_push_registration_departure.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  test('departure fences before draining', () async {
    final stopped = Completer<void>();
    final departure = HermesPushRegistrationDeparture(
      stopAndDrainLiveSession: () => stopped.future,
    );
    final work = departure.prepare();
    expect(departure.isFenced, isTrue);
    expect(departure.rearm, throwsStateError);
    stopped.complete();
    await work;
    departure.rearm();
    expect(departure.isFenced, isFalse);
  });

  test('concurrent departures share one local drain', () async {
    final stopped = Completer<void>();
    var drains = 0;
    final departure = HermesPushRegistrationDeparture(
      stopAndDrainLiveSession: () {
        drains++;
        return stopped.future;
      },
    );
    final first = departure.prepare();
    final second = departure.prepare();
    expect(identical(first, second), isTrue);
    stopped.complete();
    await Future.wait([first, second]);
    await departure.prepare();
    expect(drains, 1);
  });

  test('failed local drain stays fenced, logs and retries', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var drains = 0;
    final departure = HermesPushRegistrationDeparture(
      stopAndDrainLiveSession: () async {
        if (++drains == 1) throw StateError('private transport detail');
      },
    );
    await expectLater(departure.prepare(), throwsStateError);
    expect(departure.isFenced, isTrue);
    expect(departure.rearm, throwsStateError);
    final output = logs.join('\n');
    expect(output, contains('event=api.hermes_push_departure.failed'));
    expect(output, contains('errorCode=hermes_push_departure_failed'));
    expect(output, contains('errorRuntimeType=StateError'));
    expect(output, isNot(contains('private transport detail')));
    await departure.prepare();
    departure.rearm();
    expect(departure.isFenced, isFalse);
    expect(drains, 2);
    expect(logs.join('\n'), contains('event=api.hermes_push_departure.ok'));
  });

  test('drain timeout logs an unknown outcome and remains fenced', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final departure = HermesPushRegistrationDeparture(
      stopAndDrainLiveSession: () async => throw TimeoutException('private'),
    );
    await expectLater(departure.prepare(), throwsA(isA<TimeoutException>()));
    expect(departure.isFenced, isTrue);
    expect(departure.rearm, throwsStateError);
    final output = logs.join('\n');
    expect(output, contains('event=api.hermes_push_departure.timed_out'));
    expect(output, contains('errorCode=provider_timeout'));
    expect(output, contains('errorRuntimeType=TimeoutException'));
    expect(output, isNot(contains('event=api.hermes_push_departure.failed')));
    expect(output, isNot(contains('private')));
  });

  test('failed resume notification restores the fence and can retry', () async {
    final departure = HermesPushRegistrationDeparture(
      stopAndDrainLiveSession: () async {},
    );
    await departure.prepare();
    expect(
      () => departure.rearm(notifyResumed: () => throw StateError('resume')),
      throwsStateError,
    );
    expect(departure.isFenced, isTrue);
    var notifications = 0;
    departure.rearm(notifyResumed: () => notifications++);
    expect(notifications, 1);
    expect(departure.isFenced, isFalse);
  });
}
