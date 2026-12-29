// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/platform/screen_awake.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/screen_awake');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  tearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    AppLogger.instance.clearSessionSink();
  });

  testWidgets(
    'overlapping routes share the flag and serialize rapid closure',
    (tester) async {
      final calls = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.arguments as bool);
        return null;
      });
      final awake = ScreenAwake(), a = Object(), b = Object();
      awake.setEnabled(a, enabled: true, reason: 'active_screen');
      awake.setEnabled(b, enabled: true, reason: 'active_screen');
      awake.setEnabled(a, enabled: false, reason: 'page_closed');
      await tester.pump();
      expect(calls, [true]);
      awake.setEnabled(b, enabled: false, reason: 'final_state');
      awake.setEnabled(a, enabled: true, reason: 'active_screen');
      awake.setEnabled(a, enabled: false, reason: 'page_closed');
      await tester.pump();
      expect(calls, [true, false, true, false]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'release does not wait for an earlier native acknowledgement',
    (tester) async {
      final enabledReply = Completer<void>();
      final calls = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.arguments as bool);
        if (call.arguments == true) await enabledReply.future;
        return null;
      });
      final awake = ScreenAwake(), lease = Object();
      awake.setEnabled(lease, enabled: true, reason: 'active_screen');
      awake.setEnabled(lease, enabled: false, reason: 'page_closed');
      await tester.pump();
      expect(calls, [true, false]);
      enabledReply.complete();
      await tester.pump();
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
  );

  testWidgets(
    'native refusal logs its typed failure and still attempts release',
    (tester) async {
      final logs = <String>[], calls = <bool>[];
      AppLogger.instance.installSessionSink(logs.add);
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.arguments as bool);
        if (call.arguments == true) {
          throw PlatformException(code: 'unavailable');
        }
        return null;
      });
      final awake = ScreenAwake(), lease = Object();
      awake.setEnabled(lease, enabled: true, reason: 'active_screen');
      await tester.pump();
      expect(
        logs.join(),
        allOf(
          contains('event=api.add_code.degraded'),
          contains('operation=screen_awake'),
          contains('errorRuntimeType=ApplicationError'),
          contains('errorCode='),
        ),
      );
      awake.setEnabled(lease, enabled: false, reason: 'page_closed');
      await tester.pump();
      expect(calls, [true, false]);
      expect(
        logs.join(),
        allOf(contains('enabled=false'), contains('waitingFor=page_closed')),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.iOS),
  );

  testWidgets(
    'desktop never changes a native screen setting',
    (tester) async {
      var calls = 0;
      messenger.setMockMethodCallHandler(channel, (_) async => calls++);
      final awake = ScreenAwake(), lease = Object();
      awake.setEnabled(lease, enabled: true, reason: 'active_screen');
      awake.setEnabled(lease, enabled: false, reason: 'page_closed');
      await tester.pump();
      expect(calls, 0);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
