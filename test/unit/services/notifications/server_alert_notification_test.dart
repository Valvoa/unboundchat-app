// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_ios_apns.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/notifications/server_alert_notification.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final strings = lookupAppLocalizations(const Locale('en'));
  Map<String, Object> payload(String event, [int time = 100]) => {
    'binding': 'gw-test',
    'event': event,
    'time': time,
  };

  test('strictly accepts only the three content-free fields', () {
    expect(ServerAlertSignal.fromPush(payload('server_offline')), isNotNull);
    expect(
      ServerAlertSignal.fromPush({...payload('server_offline'), 'time': '100'}),
      isNotNull,
    );
    for (final bad in [
      {...payload('server_offline'), 'label': 'private-canary'},
      payload('crashed'),
      {...payload('server_offline'), 'time': -1},
      {...payload('server_offline'), 'binding': 'private text'},
    ]) {
      expect(ServerAlertSignal.fromPush(bad), isNull);
    }
  });

  test(
    'uses local labels, shipped strings and the existing OS channel',
    () async {
      final posts =
          <({String title, String body, NotificationDetails details})>[];
      final handler = ServerAlertNotificationHandler(
        resolveLocal: (binding) async {
          expect(binding, 'gw-test');
          return (label: 'Local server', showLabel: true);
        },
        isCurrent: () => true,
        strings: () => strings,
        display:
            ({
              required id,
              required title,
              required body,
              required details,
            }) async {
              posts.add((title: title, body: body, details: details));
            },
      );
      for (final event in [
        'server_offline',
        'server_recovered',
        'server_outage_summary',
      ]) {
        await handler.handle(payload(event, posts.length + 100));
      }
      expect(posts.map((p) => p.title), [
        strings.serverAlertOfflineTitle('Local server'),
        strings.serverAlertRecoveredTitle('Local server'),
        'Local server',
      ]);
      expect(posts.map((p) => p.body), [
        strings.serverAlertOfflineBody,
        strings.serverAlertRecoveredBody,
        strings.notificationGenericBody,
      ]);
      expect(
        posts.map((p) => p.details.android!.channelId),
        everyElement('hermes_wake'),
      );
    },
  );

  test(
    'keeps labels private and deduplicates old or repeated pushes',
    () async {
      var count = 0;
      final handler = ServerAlertNotificationHandler(
        resolveLocal: (_) async => (label: 'private-canary', showLabel: false),
        isCurrent: () => true,
        strings: () => strings,
        display:
            ({
              required id,
              required title,
              required body,
              required details,
            }) async {
              count++;
              expect(title, strings.serverAlertOfflineGeneric);
              expect(body, strings.serverAlertOfflineBody);
            },
      );
      await Future.wait([
        handler.handle(payload('server_offline')),
        handler.handle(payload('server_offline')),
        handler.handle(payload('server_offline', 99)),
      ]);
      expect(count, 1);
    },
  );

  for (final event in ['server_offline', 'server_recovered']) {
    test('generic $event text hides the local label', () async {
      final handler = ServerAlertNotificationHandler(
        resolveLocal: (_) async =>
            (label: 'private-label-canary', showLabel: false),
        isCurrent: () => true,
        strings: () => strings,
        display:
            ({
              required id,
              required title,
              required body,
              required details,
            }) async {
              expect(
                title,
                event == 'server_offline'
                    ? strings.serverAlertOfflineGeneric
                    : strings.serverAlertRecoveredGeneric,
              );
              expect(
                body,
                event == 'server_offline'
                    ? strings.serverAlertOfflineBody
                    : strings.serverAlertRecoveredBody,
              );
              expect(title, isNot(contains('private-label-canary')));
            },
      );
      expect(await handler.handle(payload(event)), isTrue);
    });
  }

  for (final failure in ['lookup', 'display', 'timeout', 'missing', 'owner']) {
    test(
      'logs $failure without content; a late lookup cannot display',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var current = true;
        var posts = 0;
        final late = Completer<ServerAlertLocalBinding?>();
        final handler = ServerAlertNotificationHandler(
          resolveLocal: (_) async {
            if (failure == 'lookup') throw StateError('private-canary');
            if (failure == 'timeout') return late.future;
            if (failure == 'missing') return null;
            if (failure == 'owner') current = false;
            return (label: 'private-canary', showLabel: true);
          },
          isCurrent: () => current,
          strings: () => strings,
          within: const Duration(milliseconds: 10),
          display:
              ({
                required id,
                required title,
                required body,
                required details,
              }) async {
                if (failure == 'display') throw StateError('private-canary');
                posts++;
              },
        );
        await handler.handle(payload('server_offline'));
        if (failure == 'timeout') {
          late.complete((label: 'private-canary', showLabel: true));
          await Future<void>.delayed(Duration.zero);
        }
        expect(posts, 0);
        expect(logs.join('\n'), isNot(contains('private-canary')));
        final outcome = switch (failure) {
          'timeout' => 'timed_out',
          'missing' || 'owner' => 'blocked',
          _ => 'failed',
        };
        expect(logs, contains(contains('event=api.server_alert.$outcome')));
        if (outcome != 'blocked') {
          expect(logs, contains(contains('errorCode=async_read_failed')));
          expect(logs, contains(contains('errorRuntimeType=')));
        }
      },
    );
  }

  test('both bridges log a missing display owner without content', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final platform = _Platform();
    final android = HermesAndroidFcmBridge(platform: platform);
    final ios = HermesIosApnsBridge(platform: platform);
    platform.controller.add(payload('server_offline'));
    expect(
      logs.where((line) => line.contains('operation=missing_display_owner')),
      hasLength(2),
    );
    expect(logs, everyElement(contains('event=api.server_alert.blocked')));
    expect(logs, everyElement(contains('errorCode=async_read_failed')));
    await android.dispose();
    await ios.dispose();
    await platform.controller.close();
  });

  test('both platform bridges pass alert codes to the display owner', () async {
    var posts = 0;
    final platform = _Platform();
    final handler = ServerAlertNotificationHandler(
      resolveLocal: (_) async => (label: 'Local server', showLabel: true),
      isCurrent: () => true,
      strings: () => strings,
      display:
          ({
            required id,
            required title,
            required body,
            required details,
          }) async => posts++,
    );
    final android = HermesAndroidFcmBridge(
      platform: platform,
      serverAlerts: handler,
    );
    final ios = HermesIosApnsBridge(platform: platform, serverAlerts: handler);
    platform.controller.add(payload('server_offline'));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(posts, 1);
    await android.dispose();
    await ios.dispose();
    await platform.controller.close();
  });
}

class _Platform implements HermesAndroidFcmPlatform, HermesIosApnsPlatform {
  final controller = StreamController<Object?>.broadcast(sync: true);
  @override
  Stream<Object?> get events => controller.stream;
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) async =>
      null;
  @override
  Future<void> dispose() async {}
}
