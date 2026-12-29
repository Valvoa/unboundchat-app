// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_mailbox.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  testWidgets(
    'foreground presence coalesces traffic and never runs in background',
    (tester) async {
      var elapsed = 0, requests = 0;
      final held = Completer<void>();
      final presence = HermesForegroundPresence(
        binding: 'gw-vector',
        elapsedNow: () => elapsed,
        request: () {
          requests++;
          return held.future;
        },
      );
      addTearDown(presence.dispose);
      presence.setForeground(true);
      elapsed = 59000;
      await tester.pump(const Duration(seconds: 59));
      expect(requests, 0);
      presence.activity();
      elapsed = 118000;
      await tester.pump(const Duration(seconds: 59));
      expect(requests, 0, reason: 'Encrypted traffic replaces heartbeat work');
      elapsed = 119000;
      await tester.pump(const Duration(seconds: 1));
      expect(requests, 1);
      elapsed = 299000;
      await tester.pump(const Duration(minutes: 3));
      expect(requests, 1, reason: 'Heartbeat is single flight');
      presence.setForeground(false);
      held.complete();
      await tester.pump();
      elapsed = 899000;
      await tester.pump(const Duration(minutes: 10));
      expect(requests, 1);
      presence.setForeground(true);
      await tester.pump(const Duration(milliseconds: 1));
      expect(requests, 2);
      presence.dispose();
    },
  );

  testWidgets(
    'presence failure is diagnosed and attempts remain minute bounded',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var elapsed = 0, calls = 0;
      final presence = HermesForegroundPresence(
        binding: 'gw-vector',
        elapsedNow: () => elapsed,
        request: () async {
          calls++;
          throw StateError('PRIVATE CONTENT');
        },
      );
      addTearDown(presence.dispose);
      presence.setForeground(true);
      elapsed = 60000;
      await tester.pump(const Duration(seconds: 60));
      await tester.pump();
      expect(calls, 1);
      expect(
        logs.join(),
        allOf(
          contains('operation=foreground_presence'),
          contains('stage=foreground_presence'),
          contains('reason=presence_request_failed'),
          contains('api.hermes_connect.degraded'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=async_read_failed'),
          isNot(contains('PRIVATE')),
        ),
      );
      elapsed = 119999;
      await tester.pump(const Duration(milliseconds: 59999));
      expect(calls, 1);
      presence.setForeground(false);
      elapsed = 180000;
      await tester.pump(const Duration(minutes: 1));
      expect(calls, 1);
      presence.dispose();
    },
  );
}
