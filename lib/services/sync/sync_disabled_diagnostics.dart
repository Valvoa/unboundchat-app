// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_providers.dart';

final _diagnosticsProvider = Provider<_DisabledSyncDiagnostics>((ref) {
  final diagnostics = _DisabledSyncDiagnostics();
  ref.listen(localDataIdentityProvider, (previous, next) {
    diagnostics.generation++;
    diagnostics.warned = false;
    diagnostics.accountChanged = true;
  });
  return diagnostics;
});

class _DisabledSyncDiagnostics {
  int generation = 0;
  bool warned = false;
  bool accountChanged = false;
}

/// Reports unexpected device consent without changing scheduler admission.
/// The retained provider deduplicates across scheduler recreation, while its
/// generation fences reads that finish after an account transition.
Future<void> diagnoseDisabledDeviceSync(Ref ref) async {
  final diagnostics = ref.read(_diagnosticsProvider);
  if (diagnostics.warned || !ref.read(isSyncReadyProvider)) {
    return;
  }
  final generation = diagnostics.generation;
  final String? value;
  try {
    // Match sync_scheduler_consent.dart's account-scoped, exact-string read.
    value = await ref.read(syncAuthProvider).readSyncEnabledRaw();
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.syncCycleFailed,
      fields: {
        ...failureReasonFields(
          error,
          fallbackCode: AppErrorCode.syncSchedulerStateInvalid,
        ),
        'trigger': LogValue.token('disabled_diagnostic'),
      },
    );
    return;
  }
  if (!ref.mounted ||
      diagnostics.generation != generation ||
      diagnostics.warned ||
      !ref.read(isSyncReadyProvider) ||
      value == 'true' ||
      value == 'false') {
    return;
  }
  diagnostics.warned = true;
  AppLogger.instance.event(
    LogEvents.syncDeviceSyncDegraded,
    fields: {
      'reason': LogValue.token(
        value == null ? 'flag_missing' : 'flag_unrecognized',
      ),
      'trigger': LogValue.token(
        diagnostics.accountChanged ? 'sign_in' : 'startup',
      ),
    },
  );
}
