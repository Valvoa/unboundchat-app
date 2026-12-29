// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/e2e/desktop_stream/native_desktop_capture_guard.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/desktop_capture');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late List<String> logs;
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    debugDefaultTargetPlatformOverride = null;
    messenger.setMockMethodCallHandler(channel, null);
    AppLogger.instance.clearSessionSink();
  });
  test(
    'capture guard owns its native protection until explicit release',
    () async {
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return true;
      });
      final a = NativeDesktopCaptureGuard(), b = NativeDesktopCaptureGuard();
      expect(await a.protect(), isTrue);
      expect(await b.protect(), isTrue);
      await a.release();
      expect(calls.map((c) => c.method), ['protect', 'protect', 'release']);
      final first = calls.first.arguments as Map;
      expect(first['owner'], isNot((calls[1].arguments as Map)['owner']));
      expect((calls.last.arguments as Map)['owner'], first['owner']);
      expect(logs.join(), isNot(contains(first['owner'])));
      expect(logs.join(), contains('operation=capture_protect'));
      expect(logs.join(), contains('operation=capture_release'));
    },
  );
  test(
    'missing native protection refuses pixels and logs a stable code',
    () async {
      expect(await NativeDesktopCaptureGuard().protect(), isFalse);
      expect(logs.join(), contains('errorCode=desktop_admission_blocked'));
      expect(logs.join(), contains('errorType='));
    },
  );
  test(
    'native refusal and release errors are visible in exported logs',
    () async {
      var allow = false;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'release') {
          throw PlatformException(code: 'private_failure');
        }
        return allow;
      });
      final guard = NativeDesktopCaptureGuard();
      expect(await guard.protect(), isFalse);
      allow = true;
      expect(await guard.protect(), isTrue);
      await expectLater(guard.release(), throwsA(isA<PlatformException>()));
      expect(logs.join(), contains('errorCode=desktop_operation_failed'));
      expect(logs.join(), contains('operation=capture_release'));
      expect(logs.join(), isNot(contains('private_failure')));
    },
  );
  test('unsupported platforms refuse capture and log the refusal', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    expect(await NativeDesktopCaptureGuard().protect(), isFalse);
    expect(logs.join(), contains('errorCode=desktop_admission_blocked'));
  });
  testWidgets(
    'capture timeout stays unknown and a late owner can be released',
    (tester) async {
      final pending = Completer<bool>();
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return call.method == 'protect' ? pending.future : true;
      });
      final guard = NativeDesktopCaptureGuard();
      final timedOut = expectLater(
        guard.protect(),
        throwsA(isA<TimeoutException>()),
      );
      await tester.pump();
      await tester.pump(const Duration(seconds: 11));
      await timedOut;
      pending.complete(true);
      await tester.pump();
      await guard.release();
      expect(calls.map((c) => c.method), ['protect', 'release']);
      expect(logs.join(), contains('errorCode=desktop_operation_timed_out'));
      expect(logs.join(), isNot(contains('agent.desktop_operation.failed')));
      debugDefaultTargetPlatformOverride = null;
    },
  );
}
