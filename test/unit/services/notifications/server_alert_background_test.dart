// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/notifications/server_alert_background.dart';
import 'package:unboundchat/services/notifications/server_alert_notification.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/server_alert');
  final logs = <String>[];
  setUp(() {
    logs.clear();
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    AppLogger.instance.clearSessionSink();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  test('native outcomes are logged; arbitrary IDs and text are dropped', () {
    recordServerAlertNativeOutcomes([
      {'outcome': 'received', 'reason': 'none'},
      {'outcome': 'shown', 'reason': 'none'},
      {'outcome': 'suppressed', 'reason': 'secret-token-canary'},
      {'outcome': 'secret-id-canary', 'reason': 'none'},
    ]);
    expect(logs, hasLength(3));
    expect(logs.last, contains('api.server_alert.blocked'));
    expect(logs.join(), isNot(contains('canary')));
  });

  test('failed native log drain logs a safe code', () async {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    const native = MethodChannel('com.marko.unboundchat/hermes_fcm/methods');
    addTearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(native, null);
    });
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(
          native,
          (_) async => throw PlatformException(
            code: 'unavailable',
            message: 'private-platform-canary',
          ),
        );
    await drainServerAlertBackgroundOutcomes();
    expect(logs.join(), contains('api.server_alert.failed'));
    expect(logs.join(), contains('reason=diagnostics_unavailable'));
    expect(logs.join(), isNot(contains('private-platform-canary')));
  });

  for (final failure in [
    'not_registered',
    'display_unavailable',
    'timed_out',
  ]) {
    test(
      'killed-app hand-off keeps the $failure reason for log export',
      () async {
        Object? result;
        final pending = Completer<ServerAlertLocalBinding?>();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'job') {
                return {
                  'kind': 'server_alert',
                  'binding': 'gw-test',
                  'event': 'server_offline',
                  'time': '100',
                };
              }
              if (call.method == 'complete') result = call.arguments;
              return null;
            });
        await serverAlertBackgroundMain(
          handler: ServerAlertNotificationHandler(
            resolveLocal: (_) async {
              if (failure == 'timed_out') return pending.future;
              if (failure == 'display_unavailable') {
                throw StateError('private-error-canary');
              }
              return null;
            },
            isCurrent: () => true,
            within: const Duration(milliseconds: 1),
            strings: () => lookupAppLocalizations(const Locale('en')),
            display:
                ({
                  required id,
                  required title,
                  required body,
                  required details,
                }) async {
                  fail('Suppressed alert must never display');
                },
          ),
        );
        expect(result, {
          'outcome': failure == 'timed_out'
              ? 'timedOut'
              : failure == 'display_unavailable'
              ? 'failed'
              : 'suppressed',
          'reason': failure,
        });
        if (!pending.isCompleted) pending.complete(null);
        expect(logs.join(), isNot(contains('private-error-canary')));
      },
    );
  }

  for (final event in [
    'server_offline',
    'server_recovered',
    'server_outage_summary',
  ]) {
    test(
      'native killed-app entry point shows $event without an app or account',
      () async {
        var shown = 0;
        Object? result;
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, (call) async {
              if (call.method == 'job') {
                return {
                  'kind': 'server_alert',
                  'binding': 'gw-private-id-canary',
                  'event': event,
                  'time': '100',
                };
              }
              if (call.method == 'complete') result = call.arguments;
              return null;
            });
        await serverAlertBackgroundMain(
          handler: ServerAlertNotificationHandler(
            resolveLocal: (_) async =>
                (label: 'private-label-canary', showLabel: false),
            isCurrent: () => true,
            strings: () => lookupAppLocalizations(const Locale('en')),
            display:
                ({
                  required id,
                  required title,
                  required body,
                  required details,
                }) async {
                  shown++;
                  expect(title, isNot(contains('canary')));
                },
          ),
        );
        expect(shown, 1);
        expect(result, {'outcome': 'shown', 'reason': 'none'});
        expect(logs.join(), contains('api.server_alert.started'));
        expect(logs.join(), contains('api.server_alert.ok'));
        expect(logs.join(), isNot(contains('canary')));
      },
    );
  }
}
