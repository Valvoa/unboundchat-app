// SPDX-License-Identifier: MIT
import 'dart:ui' show DartPluginRegistrant, PlatformDispatcher;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../l10n/app_localizations.dart';
import '../e2e/device_key_store.dart';
import '../hermes/hermes_e2e_gateway_store.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'server_alert_notification.dart';
import 'server_alert_settings.dart';

/// Native records outlive the headless engine and join the next log export.
Future<void> drainServerAlertBackgroundOutcomes() async {
  if (kIsWeb || defaultTargetPlatform != TargetPlatform.android) return;
  try {
    const channel = MethodChannel('com.marko.unboundchat/hermes_fcm/methods');
    recordServerAlertNativeOutcomes(
      await channel.invokeMethod<Object?>('drainServerAlertOutcomes'),
    );
  } on Object catch (error) {
    AppLogger.instance.event(
      LogEvents.apiServerAlertFailed,
      fields: {
        'reason': LogValue.token('diagnostics_unavailable'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
  }
}

void recordServerAlertNativeOutcomes(Object? raw) {
  if (raw is! List) return;
  const reasons = {
    'none',
    'local_policy',
    'invalid_payload',
    'device_locked',
    'worker_stopped',
    'engine_timeout',
    'engine_unavailable',
    'schedule_unavailable',
    'not_registered',
    'owner_changed',
    'duplicate',
    'timed_out',
    'display_unavailable',
  };
  for (final row in raw.take(32)) {
    if (row is! Map) continue;
    final outcome = row['outcome'];
    final event = switch (outcome) {
      'received' => LogEvents.apiServerAlertStarted,
      'shown' => LogEvents.apiServerAlertOk,
      'suppressed' => LogEvents.apiServerAlertBlocked,
      'failed' => LogEvents.apiServerAlertFailed,
      'timedOut' => LogEvents.apiServerAlertTimedOut,
      _ => null,
    };
    if (event == null) continue;
    final reason = reasons.contains(row['reason'])
        ? row['reason'] as String
        : 'unknown';
    AppLogger.instance.event(
      event,
      fields: {
        'reason': LogValue.token(reason),
        if (row['timestampMs'] case final int timestamp
            when timestamp >= 0 && timestamp <= 9007199254740991)
          'timestampMs': LogValue.number(timestamp),
        if (outcome != 'received' && outcome != 'shown') ...{
          'errorRuntimeType': LogValue.errorType(StateError('native_alert')),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      },
    );
  }
}

/// This library is reachable through the existing notification handler export.
/// Native WorkManager starts it directly, without running the foreground app.
@pragma('vm:entry-point')
Future<void> serverAlertBackgroundMain({
  ServerAlertNotificationHandler? handler,
}) async {
  WidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('com.marko.unboundchat/server_alert');
  var outcome = 'suppressed';
  var reason = 'local_policy';
  try {
    if (handler == null) {
      DartPluginRegistrant.ensureInitialized();
      handler = await _openHandler();
    }
    final job = await channel.invokeMethod<Object?>('job');
    if (await handler.handle(job)) {
      outcome = 'shown';
      reason = 'none';
    } else {
      reason = handler.lastSuppressionReason ?? 'local_policy';
      if (reason == 'timed_out') outcome = 'timedOut';
      if (reason == 'display_unavailable') outcome = 'failed';
    }
  } on Object catch (error) {
    AppLogger.instance.event(
      LogEvents.apiServerAlertFailed,
      fields: {
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
      },
    );
    outcome = 'failed';
    reason = 'engine_unavailable';
  } finally {
    await channel.invokeMethod<void>('complete', {
      'outcome': outcome,
      'reason': reason,
    });
  }
}

Future<ServerAlertNotificationHandler> _openHandler() async {
  const storage = DeviceKeyStore.platformStorage;
  const currentKey = 'unboundchat.current_local_data_authenticated_user_id_v1';
  final account = await storage.read(key: currentKey);
  final identity = account == null
      ? const LocalDataIdentity.guest()
      : LocalDataIdentity.authenticated(account);
  var current = true;
  final plugin = FlutterLocalNotificationsPlugin();
  await plugin.initialize(
    settings: const InitializationSettings(
      android: AndroidInitializationSettings('@mipmap/ic_launcher'),
    ),
  );
  final strings = await AppLocalizations.delegate.load(
    basicLocaleListResolution(
      PlatformDispatcher.instance.locales,
      AppLocalizations.supportedLocales,
    ),
  );
  return ServerAlertNotificationHandler(
    isCurrent: () => current,
    strings: () => strings,
    resolveLocal: (binding) async {
      final settings = await ServerAlertSettings(identity: identity).read();
      if (!settings.paid || !settings.enabled) return null;
      final gateways = await HermesE2eGatewayStore(
        identity: identity,
        requireCurrent: () {},
      ).gateways();
      current = await storage.read(key: currentKey) == account;
      if (!current || !gateways.containsKey(binding)) return null;
      // A background job never opens content or bypasses the app lock.
      return (label: '', showLabel: false);
    },
    display:
        ({required id, required title, required body, required details}) async {
          current = await storage.read(key: currentKey) == account;
          if (!current) throw StateError('Alert owner changed');
          await ServerAlertNotificationHandler.showWithPlugin(
            plugin,
            id: id,
            title: title,
            body: body,
            details: details,
          );
        },
  );
}
