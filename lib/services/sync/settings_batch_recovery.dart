// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../logging/log_events.dart';
import '../storage/secure_storage_provider.dart';
import 'sync_providers.dart';
import 'sync_scheduler_consent.dart';

/// Retains consent observation for a blocked batch without owning its queue.
class SettingsBatchRecovery {
  SettingsBatchRecovery({
    required Ref ref,
    required bool Function() isDisposed,
    required bool Function() hasPending,
    required void Function() schedulePush,
  }) : _ref = ref,
       _isDisposed = isDisposed,
       _hasPending = hasPending,
       _schedulePush = schedulePush;

  final Ref _ref;
  final bool Function() _isDisposed;
  final bool Function() _hasPending;
  final void Function() _schedulePush;
  ProviderSubscription<AsyncValue<bool>>? _consentSubscription;

  Future<bool> explicitlyDisabled() async {
    final disabled = await isDeviceSyncDisabledForRef(
      _ref,
      'settings_debounced_push',
    );
    if (disabled && !_isDisposed() && _consentSubscription == null) {
      // Observe recovery only after a blocked drain. The stored value, rather
      // than provider readiness, remains the admission rule for every retry.
      _consentSubscription = _ref.listen<AsyncValue<bool>>(syncEnabledProvider, (
        previous,
        next,
      ) {
        if (next.hasError) {
          // Provider failure may mean the flag has become unreadable since
          // this batch was blocked. Recheck through the shared admission rule.
          runDetachedAction(
            event: LogEvents.settingsDebouncedPushFailed,
            action: () async {
              await isDeviceSyncExplicitlyDisabled(
                () async => throw next.error!,
                'settings_debounced_push',
                diagnosticScope: _ref.read(secureStorageProvider),
              );
              if (!_isDisposed() && _hasPending()) _schedulePush();
            },
          );
          return;
        }
        if (next.asData?.value == true) {
          _schedulePush();
        }
      });
      // Consent may have recovered while the original storage read was pending,
      // before this listener existed. The caller may still hold the batch
      // locally until this method returns, so pending-queue emptiness cannot
      // decide whether recovery is needed. Scheduling is safely debounced.
      if (_ref.read(syncEnabledProvider).asData?.value == true) {
        _schedulePush();
      }
    }
    return disabled;
  }

  void dispose() => _consentSubscription?.close();
}
