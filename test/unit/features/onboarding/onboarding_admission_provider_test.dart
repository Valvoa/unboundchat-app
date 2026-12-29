// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/byoc/data/byoc_release_pins.dart';
import 'package:unboundchat/features/byoc/data/byoc_setup_providers.dart';
import 'package:unboundchat/features/onboarding/data/onboarding_admission_provider.dart';
import 'package:unboundchat/services/byoc/boot_admission.dart';
import 'package:unboundchat/services/byoc/boot_admission_providers.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';

import '../../../widget/chat/helpers/hermes_rich_interaction_fixture.dart'
    show TestLocalDataIdentityNotifier;

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final (fault, kind, code) in [
    (
      DeviceKeyReadFailure.readFailed,
      OnboardingAdmissionFailure.temporary,
      AppErrorCode.secureStorageReadFailed,
    ),
    (
      DeviceKeyReadFailure.readTimedOut,
      OnboardingAdmissionFailure.temporary,
      AppErrorCode.secureStorageReadTimedOut,
    ),
    (
      DeviceKeyReadFailure.recordInvalid,
      OnboardingAdmissionFailure.structural,
      AppErrorCode.deviceKeyRecordInvalid,
    ),
    (
      DeviceKeyReadFailure.versionUnsupported,
      OnboardingAdmissionFailure.structural,
      AppErrorCode.deviceKeyVersionUnsupported,
    ),
    (null, OnboardingAdmissionFailure.other, AppErrorCode.bootProofInvalid),
  ]) {
    test('Start projects ${fault?.name ?? 'an unrelated error'}', () async {
      final error = fault == null
          ? StateError('unrelated')
          : DeviceKeyStoreException(fault);
      final container = ProviderContainer.test(
        overrides: [
          onboardingManualAdmissionProvider.overrideWithValue(
            AsyncError<bool>(error, StackTrace.empty),
          ),
        ],
      );
      expect(container.read(onboardingAdmissionProblemProvider), (
        kind: kind,
        errorCode: code,
      ));
      if (kind != OnboardingAdmissionFailure.temporary) {
        await container.read(onboardingAdmissionRetryProvider.notifier).retry();
        expect(container.exists(bootAdmissionKeyAvailableProvider), isFalse);
      }
    });
  }

  test(
    'retry repeats launch admission without writes when both reads fail',
    () async {
      final storage = _AdmissionStorage();
      final origin = Uri.parse('https://relay.example');
      final container = ProviderContainer.test(
        overrides: [
          localDataIdentityProvider.overrideWith(
            () =>
                TestLocalDataIdentityNotifier(const LocalDataIdentity.guest()),
          ),
          guestAdmissionEnabledProvider.overrideWithValue(true),
          hermesRelayBaseUriProvider.overrideWithValue(origin),
          bootAdmissionProvider.overrideWithValue(
            BootAdmission(
              keys: DeviceKeyStore(
                identity: const LocalDataIdentity.guest(),
                storage: storage,
              ),
              origin: origin,
            ),
          ),
        ],
      );
      container.listen(onboardingManualAdmissionProvider, (_, _) {});
      await expectLater(
        container.read(bootAdmissionKeyAvailableProvider.future),
        throwsA(isA<DeviceKeyStoreException>()),
      );
      expect(storage.readCount, 1);
      expect(
        container.read(onboardingAdmissionProblemProvider)?.kind,
        OnboardingAdmissionFailure.temporary,
      );

      final retry = container.read(onboardingAdmissionRetryProvider.notifier);
      final pending = retry.retry();
      expect(container.read(onboardingAdmissionRetryProvider), isTrue);
      await storage.retryReadStarted.future;
      await retry.retry();
      expect(storage.readCount, 2);
      expect(storage.writeCount, 0);

      storage.retryRead.completeError(TimeoutException('fake backend timeout'));
      await pending;
      expect(container.read(onboardingAdmissionRetryProvider), isFalse);
      expect(
        container.read(onboardingAdmissionProblemProvider)?.errorCode,
        AppErrorCode.secureStorageReadTimedOut,
      );
      expect(storage.readCount, 2);
      expect(storage.writeCount, 0);
    },
  );

  for (final platform in [
    TargetPlatform.iOS,
    TargetPlatform.macOS,
    TargetPlatform.android,
    TargetPlatform.linux,
    TargetPlatform.windows,
  ]) {
    test('${platform.name} keeps pairing admission independent of setup', () {
      debugDefaultTargetPlatformOverride = platform;
      final container = ProviderContainer(
        overrides: [
          guestAdmissionEnabledProvider.overrideWithValue(true),
          bootAdmissionKeyAvailableProvider.overrideWithValue(
            const AsyncData(true),
          ),
          byocEntryPinsProvider.overrideWithValue(
            ByocReleasePins(
              connectorVersion: '0.2.8',
              connectorSha256: List.filled(64, 'a').join(),
              hermesCommit: List.filled(40, 'b').join(),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(
        container.read(onboardingManualAdmissionProvider).asData?.value,
        isTrue,
      );
      expect(
        container.read(onboardingCloudAdmissionProvider).asData?.value,
        platform != TargetPlatform.iOS && platform != TargetPlatform.macOS,
      );
    });
  }
}

class _AdmissionStorage extends FlutterSecureStorage {
  final retryReadStarted = Completer<void>();
  final retryRead = Completer<String?>();
  int readCount = 0;
  int writeCount = 0;

  @override
  Future<String?> read({
    required String key,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    if (++readCount == 1) {
      throw PlatformException(
        code: 'fake_read_failure',
        message: 'fake backend failure',
      );
    }
    if (!retryReadStarted.isCompleted) retryReadStarted.complete();
    return retryRead.future;
  }

  @override
  Future<void> write({
    required String key,
    required String? value,
    AppleOptions? iOptions,
    AndroidOptions? aOptions,
    LinuxOptions? lOptions,
    WebOptions? webOptions,
    AppleOptions? mOptions,
    WindowsOptions? wOptions,
  }) async {
    writeCount++;
    throw StateError('Unexpected write');
  }
}
