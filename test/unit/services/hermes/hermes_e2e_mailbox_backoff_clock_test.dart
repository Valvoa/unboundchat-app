// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/hermes_runtime_fixture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final jump in [-3600000, 3600000]) {
    test('wall jump $jump cannot change shared mailbox backoff', () async {
      final f = await runtimeTestFixture();
      var wall = DateTime.utc(2026, 11, 4).millisecondsSinceEpoch;
      var elapsed = const Duration(hours: 2);
      final runtime = HermesE2eRuntime(
        identity: f.runtime.identity,
        repository: f.runtime.repository,
        requireCurrent: () {},
        connect: f.runtime.connect,
        mailboxBackoffNow: () => wall,
        mailboxBackoffElapsed: () => elapsed,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(() async {
        await runtime.close();
        await f.runtime.close();
        await f.db.close();
        AppLogger.instance.clearSessionSink();
      });
      f.mailbox.fetchErrorCode = 'mailbox_unavailable';
      // Drive each tick explicitly so host scheduling cannot add a reconnect.
      await runZoned(
        () => runtime.start(runtimeTestRoutes),
        zoneSpecification: ZoneSpecification(
          createPeriodicTimer: (self, parent, zone, duration, callback) {
            expect(duration, const Duration(seconds: 3));
            return _ManualPollTimer();
          },
        ),
      );
      expect(f.connections(), 1);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=mailbox_backoff'),
            contains('retryAfterMs=30000'),
            contains('errorCode=hermes_mailbox_unavailable'),
            contains('errorRuntimeType='),
          ),
        ),
      );

      // A new socket cannot retain unread frames from the failed connection.
      f.mailbox.frames.clear();
      wall += jump;
      await runtime.tick();
      expect(f.connections(), 1, reason: 'wall time cannot skip the delay');
      elapsed += const Duration(milliseconds: 29999);
      await runtime.tick();
      expect(f.connections(), 1, reason: 'the entire delay must elapse');
      elapsed += const Duration(milliseconds: 1);
      await runtime.tick();
      expect(f.connections(), 2, reason: 'wall time cannot extend the delay');

      // A second refusal starts a fresh exponential window from this attempt.
      f.mailbox.frames.clear();
      elapsed += const Duration(milliseconds: 59999);
      await runtime.tick();
      expect(f.connections(), 2);
      elapsed += const Duration(milliseconds: 1);
      await runtime.tick();
      expect(f.connections(), 3);
      expect(
        logs,
        contains(
          allOf(
            contains('stage=mailbox_backoff'),
            contains('retryAfterMs=60000'),
            contains('count=2'),
          ),
        ),
      );
    });
  }
}

class _ManualPollTimer implements Timer {
  @override
  bool isActive = true;
  @override
  int get tick => 0;
  @override
  void cancel() => isActive = false;
}
