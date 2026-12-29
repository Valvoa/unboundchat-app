// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Fixed native wake reasons; neither payload values nor binding IDs are kept.
const _reasons = {
  'outbox_schedule_failed',
  'outbox_device_locked',
  'outbox_worker_started',
  'outbox_engine_failed',
  'outbox_worker_timed_out',
  'outbox_worker_ok',
  'outbox_worker_retry',
  'outbox_worker_interrupted',
  'payload_invalid',
  'binding_unknown',
  'context_empty',
  'app_foreground',
  'channel_disabled',
  'posted',
  'duplicate',
  'server_alert',
  'notification_failed',
  'direct_boot_received',
  'direct_boot_posted',
  'direct_boot_cancelled',
  'direct_boot_failed',
  'direct_boot_recovery_started',
  'direct_boot_recovery_ok',
  'direct_boot_recovery_failed',
  'direct_boot_recovery_timed_out',
};

/// Copies bounded, durable native counters into the foreground exported log.
void recordHermesNativeWakeCounters(Object? raw) {
  if (raw is! List<Object?>) return;
  // The bounded preview ring and both CE/DE counter stores share this batch.
  for (final item in raw.take(64)) {
    if (item is! Map<Object?, Object?> || item['outcome'] != 'native_wake') {
      continue;
    }
    final reason = item['reason'];
    final count = item['count'];
    final timestamp = item['timestampMs'];
    if (reason is! String ||
        !_reasons.contains(reason) ||
        count is! int ||
        count < 1 ||
        count > 9007199254740991 ||
        timestamp is! int ||
        timestamp < 0 ||
        timestamp > 9007199254740991) {
      continue;
    }
    final successful = const {
      'outbox_worker_ok',
      'posted',
      'direct_boot_received',
      'direct_boot_posted',
      'direct_boot_cancelled',
      'direct_boot_recovery_started',
      'direct_boot_recovery_ok',
    }.contains(reason);
    final rejected =
        !successful &&
        !const {
          'outbox_worker_started',
          'posted',
          'app_foreground',
          'duplicate',
          'server_alert',
        }.contains(reason);
    final timedOut = reason == 'direct_boot_recovery_timed_out';
    AppLogger.instance.event(
      timedOut
          ? LogEvents.apiE2eWakeTimedOut
          : successful
          ? LogEvents.apiE2eNativeWakeOk
          : LogEvents.apiE2eNativeWakeDegraded,
      fields: {
        'reason': LogValue.token(reason),
        'count': LogValue.count(count),
        'timestampMs': LogValue.number(timestamp),
        if (rejected) ...{
          'errorRuntimeType': LogValue.errorType(
            timedOut
                ? TimeoutException('native_wake')
                : StateError('native_wake'),
          ),
          'errorCode': LogValue.errorCode(
            timedOut
                ? AppErrorCode.e2eWakeFailed
                : AppErrorCode.e2eNativeWakeRejected,
          ),
        },
      },
    );
  }
}
