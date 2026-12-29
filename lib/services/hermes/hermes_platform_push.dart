// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unbound_platform/unbound_platform.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_relay_client.dart';
import 'hermes_relay_session.dart';

/// Platform-owned credentials enter the existing account/revision-fenced session.
final class HermesPlatformPushTokenSource implements HermesPushTokenSource {
  const HermesPlatformPushTokenSource(this.port);
  final PushPort port;

  @override
  Future<HermesPushToken?> currentToken() async {
    AppLogger.instance.event(
      LogEvents.apiHermesPushStarted,
      fields: {'distribution': LogValue.token(platformDistribution)},
    );
    final result = await bounded(
      port.current(),
      within: const Duration(seconds: 15),
      onTimeout: LogEvents.apiHermesPushTimedOut,
      fields: {
        'errorCode': LogValue.errorCode(AppErrorCode.hermesPushUnavailable),
      },
    );
    return _token(result);
  }

  @override
  Stream<HermesPushToken?> get tokenChanges =>
      port.changes.map(_token).handleError((Object error, StackTrace stack) {
        AppLogger.instance.event(
          LogEvents.apiHermesPushFailed,
          fields: {
            'reason': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.hermesPushUnavailable),
          },
        );
        Error.throwWithStackTrace(error, stack);
      });

  HermesPushToken? _token(PlatformResult<PushRegistration> result) {
    final value = result.value;
    if (result.status != PlatformStatus.ok || value == null) {
      AppLogger.instance.event(
        LogEvents.apiHermesPushDegraded,
        fields: {
          'outcome': LogValue.token(result.status.name),
          'reason': LogValue.errorType(const _PushUnavailable()),
          'errorCode': LogValue.errorCode(AppErrorCode.hermesPushUnavailable),
        },
      );
      return null;
    }
    final token = HermesPushToken(switch (value.provider) {
      PushProvider.firebaseInstallation => HermesPushProvider.fcm,
      PushProvider.apns => HermesPushProvider.apns,
      PushProvider.unifiedPush => HermesPushProvider.unifiedPush,
    }, value.credential);
    try {
      token.validate();
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.apiHermesPushFailed,
        fields: {
          'reason': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.hermesPushInvalid),
        },
      );
      rethrow;
    }
    AppLogger.instance.event(
      LogEvents.apiHermesPushOk,
      fields: {'provider': LogValue.token(value.provider.name)},
    );
    return token;
  }
}

final class _PushUnavailable implements Exception {
  const _PushUnavailable();
}

/// Called after local reception has been fenced and before account departure ends.
Future<void> disconnectHermesPlatformPush() async {
  final port = platformPush;
  if (port is! PushLifecyclePort) return;
  AppLogger.instance.event(LogEvents.apiHermesPushStarted);
  await bounded(
    port.disconnect(),
    within: const Duration(seconds: 15),
    onTimeout: LogEvents.apiHermesPushTimedOut,
    fields: {
      'errorCode': LogValue.errorCode(AppErrorCode.hermesPushUnavailable),
    },
  );
  AppLogger.instance.event(LogEvents.apiHermesPushOk);
}
