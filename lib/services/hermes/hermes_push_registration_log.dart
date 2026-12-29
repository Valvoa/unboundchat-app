// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'hermes_relay_client.dart';

/// Updates one private relay target with safe diagnostics. The caller keeps
/// account, device and registration-revision fences before and after this work.
Future<void> updateHermesPushRegistration({
  required HermesRelayTransport relay,
  required String gatewayId,
  required String deviceId,
  required int revision,
  required HermesPushToken? token,
}) async {
  final watch = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.apiHermesPushStarted,
    fields: {
      'operation': LogValue.token(
        token == null ? 'push_revoke' : 'push_register',
      ),
      'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
      'revision': LogValue.count(revision),
    },
  );
  try {
    if (token == null) {
      await relay.deletePushToken(gatewayId: gatewayId, deviceId: deviceId);
    } else {
      await relay.putPushToken(
        gatewayId: gatewayId,
        deviceId: deviceId,
        token: token,
      );
    }
  } on Object catch (error) {
    final timedOut =
        error is TimeoutException ||
        error is HermesRelayTransportException &&
            error.failure == HermesRelayTransportFailure.timedOut;
    AppLogger.instance.event(
      timedOut
          ? LogEvents.apiHermesPushTimedOut
          : LogEvents.apiHermesPushFailed,
      fields: {
        'operation': LogValue.token(
          token == null ? 'push_revoke' : 'push_register',
        ),
        'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
        'revision': LogValue.count(revision),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
        'reason': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.hermesPushUnavailable),
      },
    );
    rethrow;
  }
  AppLogger.instance.event(
    LogEvents.apiHermesPushOk,
    fields: {
      'operation': LogValue.token(
        token == null ? 'push_revoke' : 'push_register',
      ),
      'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
      'revision': LogValue.count(revision),
      'elapsedMs': LogValue.elapsed(watch.elapsed),
    },
  );
}
