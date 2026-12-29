// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/config/guest_admission_config.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../../core/errors/exceptions.dart';
import '../e2e/device_key_store.dart';
import '../hermes/hermes_relay_providers.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'boot_admission.dart';
import 'boot_pairing_diagnostics.dart';
import '../../features/e2e/data/e2e_relay_clock_provider.dart';
import 'boot_pairing_coordinator.dart';

/// Tests override rollout exposure without replacing the proof implementation.
final guestAdmissionEnabledProvider = Provider<bool>((ref) {
  AppLogger.instance.event(
    LogEvents.apiHermesPathObserved,
    fields: {
      'operation': LogValue.token('guest_admission_config'),
      'enabled': LogValue.flag(kGuestAdmissionEnabled),
    },
  );
  return kGuestAdmissionEnabled;
});

/// Captures both readiness and identity generation; stale signers cannot resume.
final bootAdmissionProvider = Provider<BootAdmission>((ref) {
  final identity = ref.watch(localDataIdentityProvider);
  final access = ref.watch(localDataPartitionAccessProvider);
  final origin = ref.watch(hermesRelayBaseUriProvider);
  final relayClock = ref.watch(e2eRelayClockProvider);
  var active = true;
  ref.onDispose(() => active = false);
  void current() {
    if (!active ||
        !ref.mounted ||
        access != LocalDataPartitionAccess.ready ||
        ref.read(localDataIdentityProvider) != identity ||
        ref.read(localDataPartitionAccessProvider) != access) {
      throw const LocalDataWorkAdmissionException();
    }
  }

  try {
    current();
    if (origin == null) {
      throw const BootAdmissionException(
        BootAdmissionFailure.invalid,
        reason: BootAdmissionReason.invalidDestination,
      );
    }
    return BootAdmission(
      keys: DeviceKeyStore(identity: identity, requireCurrent: current),
      origin: origin,
      requireCurrent: current,
      relayNow: relayClock.now,
    );
  } on Object catch (error) {
    BootPairingDiagnostics.current?.retain(
      error,
      error is BootAdmissionException
          ? error.reason.token
          : BootAdmissionReason.identityUnavailable.token,
    );
    // The enclosing key-availability/mailbox/manual boundary owns this failure.
    if (BootPairingDiagnostics.current == null) {
      AppLogger.instance.event(
        LogEvents.apiBootAdmissionFailed,
        fields: {
          'reason': LogValue.token(
            error is BootAdmissionException
                ? error.reason.token
                : BootAdmissionReason.identityUnavailable.token,
          ),
          'causeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(
            error is LoggableError
                ? error.errorCode
                : AppErrorCode.bootProofInvalid,
          ),
        },
      );
    }
    rethrow;
  }
});

/// Entry visibility requires rollout opt-in and a protected admission identity.
final bootAdmissionKeyAvailableProvider = FutureProvider<bool>((ref) async {
  if (!ref.watch(guestAdmissionEnabledProvider) ||
      ref.watch(localDataPartitionAccessProvider) !=
          LocalDataPartitionAccess.ready ||
      ref.watch(hermesRelayBaseUriProvider) == null) {
    return false;
  }
  return BootPairingDiagnostics.run('key_availability', () async {
    final diagnostics = BootPairingDiagnostics.current!;
    AppLogger.instance.event(
      LogEvents.apiBootAdmissionStarted,
      fields: diagnostics.fields,
    );
    try {
      final admission = ref.watch(bootAdmissionProvider);
      await admission.keys.loadOrCreate();
      admission.requireCurrent?.call();
      AppLogger.instance.event(
        LogEvents.apiBootAdmissionOk,
        fields: diagnostics.fields,
      );
      return true;
    } on Object catch (error) {
      diagnostics.retain(
        error,
        diagnostics.reasonFor(error) ?? BootAdmissionReason.keyLoad.token,
      );
      // An enclosing manual/mailbox attempt reports the terminal outcome.
      if (diagnostics.owner == 'key_availability') {
        AppLogger.instance.event(
          LogEvents.apiBootAdmissionFailed,
          fields: {
            ...diagnostics.fields,
            'reason': LogValue.token(diagnostics.reasonFor(error)!),
            'causeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : AppErrorCode.bootProofInvalid,
            ),
          },
        );
      }
      rethrow;
    }
  });
});

/// Keep the TLS mailbox boundary replaceable without replacing admission keys.
typedef BootMailboxFactory =
    ByocBootMailbox Function(
      Future<String?> Function() accountToken,
      BootAdmission? admission,
    );
final bootMailboxFactoryProvider = Provider<BootMailboxFactory>(
  (ref) =>
      (accountToken, admission) =>
          ByocBootMailbox(accountToken, admission: admission),
);
