// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/notifications/android_notification_schedule.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('dexterous.com/flutter/local_notifications');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  var allowed = false;
  var granted = false;
  var prompts = 0;
  late List<AndroidScheduleMode> modes;

  setUp(() {
    allowed = granted = false;
    prompts = 0;
    modes = [];
    messenger.setMockMethodCallHandler(channel, (call) async {
      switch (call.method) {
        case 'canScheduleExactNotifications':
          return allowed;
        case 'requestExactAlarmsPermission':
          prompts++;
          return granted;
        default:
          throw StateError('Unexpected call ${call.method}');
      }
    });
  });
  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  Future<void> schedule({bool prompt = false}) => scheduleAndroidNotification(
    android: AndroidFlutterLocalNotificationsPlugin(),
    allowPermissionPrompt: prompt,
    schedule: (mode) async => modes.add(mode),
  );

  test('granted access uses exact alarms even while idle', () async {
    allowed = true;
    await schedule();
    expect(modes, [AndroidScheduleMode.exactAllowWhileIdle]);
    expect(prompts, 0);
  });

  test('agent/startup paths never prompt and keep inexact fallback', () async {
    await schedule();
    expect(modes, [AndroidScheduleMode.inexactAllowWhileIdle]);
    expect(prompts, 0);
  });

  for (final grant in [true, false]) {
    test('explicit user action may ask; grant=$grant', () async {
      granted = grant;
      await schedule(prompt: true);
      expect(prompts, 1);
      expect(modes, [
        grant
            ? AndroidScheduleMode.exactAllowWhileIdle
            : AndroidScheduleMode.inexactAllowWhileIdle,
      ]);
    });
  }

  test(
    'permission revoked during schedule retries once with inexact timing',
    () async {
      allowed = true;
      await scheduleAndroidNotification(
        android: AndroidFlutterLocalNotificationsPlugin(),
        schedule: (mode) async {
          modes.add(mode);
          if (mode == AndroidScheduleMode.exactAllowWhileIdle) {
            throw PlatformException(code: 'exact_alarms_not_permitted');
          }
        },
      );
      expect(modes, [
        AndroidScheduleMode.exactAllowWhileIdle,
        AndroidScheduleMode.inexactAllowWhileIdle,
      ]);
    },
  );

  test('unrelated scheduling errors are not swallowed or retried', () async {
    allowed = true;
    await expectLater(
      scheduleAndroidNotification(
        android: AndroidFlutterLocalNotificationsPlugin(),
        schedule: (mode) async {
          modes.add(mode);
          throw PlatformException(code: 'storage_unavailable');
        },
      ),
      throwsA(isA<PlatformException>()),
    );
    expect(modes, hasLength(1));
  });

  test('non-Android calls need no special access', () async {
    await scheduleAndroidNotification(
      android: null,
      allowPermissionPrompt: true,
      schedule: (mode) async => modes.add(mode),
    );
    expect(modes, [AndroidScheduleMode.inexactAllowWhileIdle]);
    expect(prompts, 0);
  });
}
