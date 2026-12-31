// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/errors/exceptions.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_provider.dart';
import 'sync_providers.dart';

/// Observes consent while the caller owns the subscription and its lifetime.
ProviderSubscription<AsyncValue<bool>> observeDeviceSyncConsent(
  Ref ref, {
  required bool Function() isActive,
  required void Function() onSwitchedOn,
}) => ref.listen<AsyncValue<bool>>(syncEnabledProvider, (previous, next) {
  if (!isActive() || !ref.mounted) return;
  if (next.hasError) {
    runDetachedAction(
      event: LogEvents.syncCycleFailed,
      action: () async {
        await readDeviceSyncConsent(
          () async => throw next.error!,
          'consent_changed',
          diagnosticScope: ref.read(secureStorageProvider),
        );
        if (!isActive() || !ref.mounted) return;
        final service = ref.read(syncServiceProvider);
        service.reportDeviceConsentReadFailure();
        await service.unsubscribeFromRealtime();
      },
    );
    return;
  }
  if (previous?.value == false && next.asData?.value == true) onSwitchedOn();
  if (next.asData?.value != false) return;
  runDetachedAction(
    event: LogEvents.syncCycleFailed,
    action: () async {
      if (await isDeviceSyncExplicitlyDisabled(
            () => ref.read(secureStorageProvider).read('sync_enabled'),
            'consent_changed',
            diagnosticScope: ref.read(secureStorageProvider),
          ) &&
          isActive() &&
          ref.mounted) {
        await ref.read(syncServiceProvider).unsubscribeFromRealtime();
      }
    },
  );
});

// Weak storage ownership keeps deduplication shared across entry points without
// retaining disposed account storage. Causes use stable codes, never messages.
final _consentReadFailures = Expando<Set<String>>();
final _disabledReceipts = Expando<bool>();

/// Distinguishes an absent preference from a read failure so restoration never
/// mistakes unreadable consent for permission to delete an existing opt-out.
Future<({bool readable, String? value})> readDeviceSyncConsent(
  Future<String?> Function() readConsent,
  String trigger, {
  required Object diagnosticScope,
  bool retryOnce = false,
}) async {
  for (var attempt = 0; attempt < (retryOnce ? 2 : 1); attempt++) {
    try {
      return (readable: true, value: await readConsent());
    } catch (error) {
      // One diagnostic owns both reads; a retry cannot duplicate the initial
      // storage failure or turn its unreadable outcome into absence.
      final code = diagnoseFailure(
        error,
        fallbackCode: AppErrorCode.syncSchedulerStateInvalid,
      ).code;
      final reported = _consentReadFailures[diagnosticScope] ??= <String>{};
      if (attempt == 0 && reported.add(code)) {
        AppLogger.instance.event(
          LogEvents.syncCycleFailed,
          fields: {
            ...failureReasonFields(
              error,
              fallbackCode: AppErrorCode.syncSchedulerStateInvalid,
            ),
            'trigger': LogValue.token(trigger),
          },
        );
      }
    }
  }
  return (readable: false, value: null);
}

/// Exact off and unreadable storage block transfers. Readable absence preserves
/// each caller's legacy admission policy.
Future<bool> isDeviceSyncExplicitlyDisabled(
  Future<String?> Function() readConsent,
  String trigger, {
  required Object diagnosticScope,
  void Function()? onUnreadable,
}) async {
  final value = await readDeviceSyncConsent(
    readConsent,
    trigger,
    diagnosticScope: diagnosticScope,
  );
  if (!value.readable) {
    onUnreadable?.call();
    return true;
  }
  if (value.value != 'false') return false;
  if (_disabledReceipts[diagnosticScope] == true) return true;
  _disabledReceipts[diagnosticScope] = true;
  AppLogger.instance.event(
    LogEvents.syncScheduleDecisionTrace,
    fields: {
      'reason': LogValue.token('device_sync_disabled'),
      'trigger': LogValue.token(trigger),
    },
  );
  return true;
}

/// Shared provider admission preserves storage-scoped failure deduplication.
Future<bool> isDeviceSyncDisabledForRef(Ref ref, String trigger) {
  final storage = ref.read(secureStorageProvider);
  return isDeviceSyncExplicitlyDisabled(
    () => storage.read('sync_enabled'),
    trigger,
    diagnosticScope: storage,
    onUnreadable: () {
      if (ref.mounted) {
        ref.read(syncServiceProvider).reportDeviceConsentReadFailure();
      }
    },
  );
}
