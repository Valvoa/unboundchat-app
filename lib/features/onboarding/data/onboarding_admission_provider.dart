// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/errors/exceptions.dart';
import '../../../core/local_data/local_data_identity.dart';
import '../../../services/byoc/boot_admission_providers.dart';
import '../../../services/e2e/device_key_store.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../byoc/data/agent_setup_policy.dart';
import '../../byoc/data/byoc_setup_providers.dart';

/// Both agent choices require the same admission, including on Apple where
/// pairing is available without the cloud/model-key setup policy.
final onboardingManualAdmissionProvider = Provider<AsyncValue<bool>>((ref) {
  if (ref.watch(localDataIdentityProvider).isAuthenticated) {
    return const AsyncData(true);
  }
  if (!ref.watch(guestAdmissionEnabledProvider)) {
    return const AsyncData(false);
  }
  return ref.watch(bootAdmissionKeyAvailableProvider);
});

enum OnboardingAdmissionFailure { temporary, structural, other }

typedef OnboardingAdmissionProblem = ({
  OnboardingAdmissionFailure kind,
  String errorCode,
});

OnboardingAdmissionProblem _admissionProblem(Object error) {
  final readFailure = error is DeviceKeyStoreException
      ? error.readFailure
      : null;
  final kind = switch (readFailure) {
    DeviceKeyReadFailure.readFailed ||
    DeviceKeyReadFailure.readTimedOut => OnboardingAdmissionFailure.temporary,
    DeviceKeyReadFailure.recordInvalid ||
    DeviceKeyReadFailure.versionUnsupported =>
      OnboardingAdmissionFailure.structural,
    null => OnboardingAdmissionFailure.other,
  };
  return (
    kind: kind,
    errorCode: readFailure?.code ?? AppErrorCode.bootProofInvalid,
  );
}

/// Only settled admission problems are eligible for a Start notice.
final onboardingAdmissionProblemProvider =
    Provider<OnboardingAdmissionProblem?>((ref) {
      final admission = ref.watch(onboardingManualAdmissionProvider);
      final error = admission.error;
      return admission.isLoading || error == null
          ? null
          : _admissionProblem(error);
    });

final onboardingAdmissionRetryProvider =
    NotifierProvider<OnboardingAdmissionRetry, bool>(
      OnboardingAdmissionRetry.new,
    );

class OnboardingAdmissionRetry extends Notifier<bool> {
  static int _nextOperationId = 0;

  @override
  bool build() => false;

  /// Runs the same availability check as launch, including its identity fence.
  Future<void> retry() async {
    if (state ||
        ref.read(onboardingAdmissionProblemProvider)?.kind !=
            OnboardingAdmissionFailure.temporary) {
      return;
    }

    state = true;
    final operation = {'operationId': LogValue.count(++_nextOperationId)};
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.uiOnboardingAdmissionRetryStarted,
      fields: operation,
    );
    try {
      final available = await ref.refresh(
        bootAdmissionKeyAvailableProvider.future,
      );
      AppLogger.instance.event(
        available
            ? LogEvents.uiOnboardingAdmissionRetryOk
            : LogEvents.uiOnboardingAdmissionRetryFailed,
        fields: {
          ...operation,
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          if (!available) 'reason': LogValue.token('admission_unavailable'),
        },
      );
    } on Object catch (error) {
      AppLogger.instance.event(
        LogEvents.uiOnboardingAdmissionRetryFailed,
        fields: {
          ...operation,
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'causeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(_admissionProblem(error).errorCode),
        },
      );
    } finally {
      if (ref.mounted) state = false;
    }
  }
}

/// Value-free reason for the settled first-run offering diagnostic.
final onboardingAdmissionReasonProvider = Provider<String>((ref) {
  final admission = ref.watch(onboardingManualAdmissionProvider);
  if (admission.isLoading) return 'guest_key_loading';
  if (admission.hasError) return 'guest_key_failed';
  if (ref.watch(localDataIdentityProvider).isAuthenticated) return 'signed_in';
  if (!ref.watch(guestAdmissionEnabledProvider)) return 'guest_disabled';
  return admission.asData?.value == true
      ? 'guest_ready'
      : 'guest_key_unavailable';
});

/// A ready admission alone cannot offer cloud setup without its release pins.
final onboardingCloudAdmissionProvider = Provider<AsyncValue<bool>>((ref) {
  final admission = ref.watch(onboardingManualAdmissionProvider);
  final setupOffered = ref.watch(agentSetupOfferedProvider);
  final pins = setupOffered ? ref.watch(byocEntryPinsProvider) : null;
  return admission.whenData((ready) => ready && pins != null);
});
