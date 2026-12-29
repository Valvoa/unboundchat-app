// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_local_notifications/flutter_local_notifications.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../../l10n/app_localizations.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

export 'server_alert_background.dart' show serverAlertBackgroundMain;

/// The relay never supplies display text or a notification destination.
final class ServerAlertSignal {
  const ServerAlertSignal(this.binding, this.event, this.time);

  final String binding;
  final String event;
  final int time;

  static ServerAlertSignal? fromPush(Object? value) {
    if (value is Map<Object?, Object?> && value['kind'] == 'server_alert') {
      value = Map<Object?, Object?>.from(value)..remove('kind');
    }
    if (value is! Map<Object?, Object?> ||
        value.length != 3 ||
        !value.keys.toSet().containsAll({'binding', 'event', 'time'})) {
      return null;
    }
    final binding = value['binding'];
    final event = value['event'];
    final rawTime = value['time'];
    final time = switch (rawTime) {
      int number => number,
      String text when RegExp(r'^(0|[1-9][0-9]{0,15})$').hasMatch(text) =>
        int.tryParse(text),
      _ => null,
    };
    if (binding is! String ||
        !RegExp(r'^gw-[A-Za-z0-9_-]{1,80}$').hasMatch(binding) ||
        event is! String ||
        !const {
          'server_offline',
          'server_recovered',
          'server_outage_summary',
        }.contains(event) ||
        time == null ||
        time < 0 ||
        time > 9007199254740991) {
      return null;
    }
    return ServerAlertSignal(binding, event, time);
  }
}

typedef ServerAlertLocalBinding = ({String label, bool showLabel});
typedef ServerAlertDisplay =
    Future<void> Function({
      required int id,
      required String title,
      required String body,
      required NotificationDetails details,
    });

/// Display seam for the native push owner. Lookup must use the active local
/// partition, including its lock state; a push itself grants no access.
final class ServerAlertNotificationHandler {
  ServerAlertNotificationHandler({
    required this.resolveLocal,
    required this.isCurrent,
    required this.strings,
    required this.display,
    this.within = const Duration(seconds: 10),
  });

  final Future<ServerAlertLocalBinding?> Function(String binding) resolveLocal;
  final bool Function() isCurrent;
  final AppLocalizations Function() strings;
  final ServerAlertDisplay display;
  final Duration within;
  final _latest = <String, int>{};
  Future<void> _tail = Future.value();
  String? _lastSuppressionReason;
  String? get lastSuppressionReason => _lastSuppressionReason;

  /// Uses the shipped Hermes OS channel and the existing permission setup.
  static Future<void> showWithPlugin(
    FlutterLocalNotificationsPlugin plugin, {
    required int id,
    required String title,
    required String body,
    required NotificationDetails details,
  }) => plugin.show(
    id: id,
    title: title,
    body: body,
    notificationDetails: details,
  );

  Future<bool> handle(Object? payload) {
    final work = _tail.then((_) => _handle(payload));
    _tail = work.then<void>((_) {});
    return work;
  }

  Future<bool> _handle(Object? payload) async {
    _lastSuppressionReason = null;
    final signal = ServerAlertSignal.fromPush(payload);
    if (signal == null) {
      _lastSuppressionReason = 'invalid_payload';
      AppLogger.instance.event(
        LogEvents.apiServerAlertBlocked,
        fields: {
          'errorRuntimeType': LogValue.errorType(
            const FormatException('server_alert_shape'),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      return false;
    }
    AppLogger.instance.event(
      LogEvents.apiServerAlertStarted,
      fields: {'operation': LogValue.token(signal.event)},
    );
    if (!isCurrent() || signal.time <= (_latest[signal.binding] ?? -1)) {
      _lastSuppressionReason = !isCurrent() ? 'owner_changed' : 'duplicate';
      AppLogger.instance.event(
        LogEvents.apiServerAlertBlocked,
        fields: {
          'reason': LogValue.token(
            !isCurrent() ? 'owner_changed' : 'duplicate',
          ),
          'errorRuntimeType': LogValue.errorType(
            StateError('alert_suppressed'),
          ),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      return false;
    }
    final watch = Stopwatch()..start();
    var expired = false;
    final done = await boundedOr(
      _display(signal, () => expired),
      fallback: false,
      within: within,
      onFailure: LogEvents.apiServerAlertTimedOut,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        'errorRuntimeType': LogValue.errorType(
          TimeoutException('server_alert'),
        ),
      },
    );
    expired = true;
    if (!done) _lastSuppressionReason ??= 'timed_out';
    if (done) {
      _latest.remove(signal.binding);
      _latest[signal.binding] = signal.time;
      if (_latest.length > 256) _latest.remove(_latest.keys.first);
      AppLogger.instance.event(
        LogEvents.apiServerAlertOk,
        fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
      );
    }
    return done;
  }

  Future<bool> _display(
    ServerAlertSignal signal,
    bool Function() expired,
  ) async {
    try {
      final binding = await resolveLocal(signal.binding);
      if (expired() || !isCurrent() || binding == null) {
        _lastSuppressionReason = binding == null
            ? 'not_registered'
            : 'owner_changed';
        AppLogger.instance.event(
          LogEvents.apiServerAlertBlocked,
          fields: {
            'reason': LogValue.token(
              binding == null ? 'not_registered' : 'owner_changed',
            ),
            'errorRuntimeType': LogValue.errorType(
              StateError('server_alert_owner'),
            ),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
        );
        return false;
      }
      final l10n = strings();
      final body = switch (signal.event) {
        'server_offline' => l10n.serverAlertOfflineBody,
        'server_recovered' => l10n.serverAlertRecoveredBody,
        _ => l10n.notificationGenericBody,
      };
      await display(
        id: signal.binding.codeUnits.fold<int>(
          0x5341,
          (hash, unit) => ((hash * 31) + unit) & 0x7fffffff,
        ),
        title: switch (signal.event) {
          'server_offline' =>
            binding.showLabel
                ? l10n.serverAlertOfflineTitle(binding.label)
                : l10n.serverAlertOfflineGeneric,
          'server_recovered' =>
            binding.showLabel
                ? l10n.serverAlertRecoveredTitle(binding.label)
                : l10n.serverAlertRecoveredGeneric,
          _ =>
            binding.showLabel ? binding.label : l10n.notificationGenericTitle,
        },
        body: signal.event == 'server_outage_summary' && !binding.showLabel
            ? l10n.notificationGenericBody
            : body,
        details: NotificationDetails(
          android: AndroidNotificationDetails(
            'hermes_wake',
            l10n.hermesNotificationChannelName,
            channelDescription: l10n.hermesNotificationChannelDescription,
            importance: Importance.high,
            priority: Priority.high,
          ),
          iOS: const DarwinNotificationDetails(),
          macOS: const DarwinNotificationDetails(),
        ),
      );
      return true;
    } catch (error) {
      _lastSuppressionReason = 'display_unavailable';
      AppLogger.instance.event(
        LogEvents.apiServerAlertFailed,
        fields: {
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      return false;
    }
  }
}
