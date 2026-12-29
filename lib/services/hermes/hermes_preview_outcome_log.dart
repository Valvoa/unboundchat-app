// SPDX-License-Identifier: MIT
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

const _reasons = <String>{
  'native_json_invalid',
  'native_crypto_unavailable',
  'native_permission_refused',
  'native_state_unavailable',
  'native_push_unavailable',
  'recipient_acked',
  'recipient_missing',
  'event_missing',
  'event_expired',
  'event_mismatch',
  'event_ineligible',
  'dispatch_missing',
  'dispatch_expired',
  'channel_missing',
  'content_silent',
  'credential_missing',
  'credential_invalid',
  'credential_expired',
  'signature_invalid',
  'keys_unavailable',
  'device_inactive',
  'generation_changed',
  'push_revision_changed',
  'account_inactive',
  'rate_limited',
  'invalid_request',
  'method_not_allowed',
  'operation_unavailable',
  'internal_error',
};
const _degraded = <String>{
  'http_204',
  'http_401',
  'http_429',
  'http_other',
  'not_scheduled_no_credential',
  'not_scheduled_expired_credential',
  'not_scheduled_disabled',
  'stale_work',
  'dismissed',
  'app_foreground',
  'publication_pending',
};
const _failed = <String>{
  'http_503',
  'http_5xx',
  'network_error',
  'malformed_body',
  'schedule_failed',
};

/// Copies bounded native preview outcomes into the app diagnostics log.
final class HermesPreviewOutcomeLog {
  const HermesPreviewOutcomeLog();

  /// Accepts only fixed diagnostic values from the native method channel.
  void record(Object? raw) {
    if (raw is! List<Object?>) return;
    for (final item in raw.take(20)) {
      if (item is! Map<Object?, Object?>) continue;
      final outcome = item['outcome'];
      final rawReason = item['reason'];
      final timestamp = item['timestampMs'];
      if (outcome is! String ||
          timestamp is! int ||
          timestamp < 0 ||
          timestamp > 9007199254740991) {
        continue;
      }
      final reason = rawReason is String && _reasons.contains(rawReason)
          ? rawReason
          : 'unknown';
      final event = switch (outcome) {
        'push_register_started' ||
        'push_unregister_started' => LogEvents.apiHermesPushStarted,
        'push_rotate_ok' ||
        'push_unregister_ok' ||
        'push_receive_ok' => LogEvents.apiHermesPushOk,
        'push_register_failed' ||
        'push_rotate_failed' ||
        'push_receive_failed' ||
        'push_unregister_failed' ||
        'push_failed' => LogEvents.apiHermesPushFailed,
        'push_degraded' => LogEvents.apiHermesPushDegraded,
        'shown' => LogEvents.apiHermesPreviewOutcomeOk,
        'timeout' => LogEvents.apiHermesPreviewOutcomeTimedOut,
        _ when _degraded.contains(outcome) =>
          LogEvents.apiHermesPreviewOutcomeDegraded,
        _ when _failed.contains(outcome) =>
          LogEvents.apiHermesPreviewOutcomeFailed,
        _ => null,
      };
      if (event == null) continue;
      AppLogger.instance.event(
        event,
        fields: {
          if (outcome.startsWith('push_') &&
              (outcome.endsWith('_failed') || outcome == 'push_degraded')) ...{
            'reasonType': LogValue.errorType(
              const HermesPushUnavailableException(),
            ),
            'errorCode': LogValue.errorCode(AppErrorCode.hermesPushUnavailable),
          },
          'outcome': LogValue.token(outcome),
          'reason': LogValue.token(reason),
          'timestampMs': LogValue.number(timestamp),
        },
      );
    }
  }
}
