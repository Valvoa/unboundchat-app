// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;

const _testArgon2idParameters = crypto_isolate.Argon2idParameters(
  memoryKiB: 64,
  iterations: 1,
  parallelism: 1,
);

/// Tests for the AppLockService logic.
///
/// We test the service layer directly rather than the widget because:
/// 1. The lock screen uses platform biometrics (LocalAuthentication)
///    that can't run in test
/// 2. The PIN verification logic is the core testable unit
/// 3. Widget tests for PIN pad would require extensive mocking
///    of secure storage and platform channels
void main() {
  group('AppLockService', () {
    late AppLockService service;
    late ProviderContainer container;
    late Map<String, String> secureStore;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      SharedPreferences.setMockInitialValues({});
      secureStore = <String, String>{};
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args =
                (call.arguments as Map?)?.cast<String, dynamic>() ?? const {};
            switch (call.method) {
              case 'read':
                return secureStore[args['key'] as String?];
              case 'write':
                secureStore[args['key'] as String] = args['value'] as String;
                return null;
              case 'delete':
                secureStore.remove(args['key'] as String);
                return null;
              default:
                return null;
            }
          });
      container = ProviderContainer(
        overrides: [
          appLockServiceProvider.overrideWith(
            () => AppLockService(
              secureStorage: SecureStorageService(
                argon2idParameters: _testArgon2idParameters,
              ),
            ),
          ),
        ],
      );
      service = container.read(appLockServiceProvider.notifier);
    });

    tearDown(() {
      container.dispose();
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('initial state is unresolved and therefore locked', () {
      // Before the persisted configuration is read the service must not claim
      // the app is unlocked: build() returns synchronously while the settings
      // load runs, and callers that trusted an "unlocked" default rendered
      // protected content for the length of that load.
      final state = container.read(appLockServiceProvider);
      expect(state.isResolved, isFalse);
      expect(state.isLocked, isTrue);
      expect(container.read(isAppLockedProvider), isTrue);
      expect(container.read(isAppLockResolvedProvider), isFalse);
    });

    test('an unresolved lock state refuses to unlock', () async {
      // Nothing can unlock a configuration that has not been read yet.
      expect(await service.unlock(pin: '0000'), isFalse);
    });

    test('initial mode is disabled', () {
      expect(service.settings.mode, AppLockMode.disabled);
    });

    test('settings isEnabled reflects mode', () {
      expect(service.settings.isEnabled, isFalse);
    });

    Future<void> waitUntilResolved() async {
      while (!container.read(appLockServiceProvider).isResolved) {
        await Future<void>.delayed(Duration.zero);
      }
    }

    test('setting a PIN keeps its verifier out of preferences', () async {
      await waitUntilResolved();

      expect(await service.setPin('1234'), isTrue);

      final preferences = await SharedPreferences.getInstance();
      expect(preferences.getString('app_lock_pin_hash'), isNull);
      expect(secureStore.keys, contains('app_lock_pin_verifier_v1'));
    });

    test('zero-delay background lock relocks PIN mode after resume', () async {
      await waitUntilResolved();

      await service.setPin('1234');
      await service.setMode(AppLockMode.pin);
      service.lock();
      expect(await service.unlock(pin: '1234'), isTrue);
      expect(service.isLocked, isFalse);

      service.onAppPaused();
      service.onAppResumed();

      expect(service.isLocked, isTrue);
    });

    test('background lifecycle leaves disabled mode unlocked', () async {
      await waitUntilResolved();
      expect(service.settings.mode, AppLockMode.disabled);
      expect(service.isLocked, isFalse);

      service.onAppPaused();
      service.onAppResumed();

      expect(service.isLocked, isFalse);
    });

    test(
      'biometric prompt pause/resume does not re-lock the fresh unlock',
      () async {
        await waitUntilResolved();

        await service.setMode(AppLockMode.biometric);
        // Unlock as the lock screen does after a successful biometric check.
        expect(await service.unlock(biometricAuthenticated: true), isTrue);
        expect(service.isLocked, isFalse);

        // The OS biometric prompt backgrounds and re-foregrounds the app. With
        // zero lock delay this used to re-lock the unlock immediately (the
        // 1.5.77 fingerprint-lockout regression).
        service.beginBiometricPromptForTest();
        service.onAppPaused();
        service.onAppResumed();

        expect(service.isLocked, isFalse);

        // The guard is consumed on resume: a genuine later backgrounding still
        // re-locks, so lock-on-background is not disabled.
        service.onAppPaused();
        service.onAppResumed();
        expect(service.isLocked, isTrue);
      },
    );

    test(
      'resume without a preceding pause never locks (screenshot blip)',
      () async {
        await waitUntilResolved();

        await service.setPin('1234');
        await service.setMode(AppLockMode.pin);
        service.lock();
        expect(await service.unlock(pin: '1234'), isTrue);
        expect(service.isLocked, isFalse);

        // A screenshot overlay, notification shade, or permission dialog only
        // takes window focus (lifecycle `inactive`), so the observer fires a
        // bare resume with no pause. This used to lock because unlock() shared
        // the armed marker (chatapp-6sz8: screenshots relocked the app).
        service.onAppResumed();

        expect(service.isLocked, isFalse);

        // Lock-on-background stays intact: a genuine pause + resume still locks.
        service.onAppPaused();
        service.onAppResumed();
        expect(service.isLocked, isTrue);
      },
    );

    test('a picker we launched does not re-lock on return', () async {
      await waitUntilResolved();

      await service.setPin('1234');
      await service.setMode(AppLockMode.pin);
      expect(await service.unlock(pin: '1234'), isTrue);

      // Android runs the photo/file picker in its own activity, so ours takes
      // a real pause/resume. With zero lock delay that used to demand a
      // fingerprint on the way back, and the lock screen replacing the widget
      // tree meant the picked file was dropped too (chatapp-y9u1).
      final picked = await service.runTrustedPlatformInteraction(() async {
        service.onAppPaused();
        service.onAppResumed();
        return 'file.png';
      });

      expect(picked, 'file.png');
      expect(service.isLocked, isFalse);

      // Only the picker's own window is exempt. Once it closes, a genuine
      // backgrounding locks as before — the guard is not a standing hole.
      expect(service.trustedInteractionActiveForTest, isFalse);
      service.onAppPaused();
      service.onAppResumed();
      expect(service.isLocked, isTrue);
    });

    test('the picker guard survives a throwing picker', () async {
      await waitUntilResolved();

      await service.setPin('1234');
      await service.setMode(AppLockMode.pin);
      expect(await service.unlock(pin: '1234'), isTrue);

      // A picker that throws (image_picker raises PlatformException for a
      // missing camera) must still release the guard, or lock-on-background
      // would stay disabled for the rest of the process lifetime.
      await expectLater(
        service.runTrustedPlatformInteraction(
          () async => throw StateError('picker exploded'),
        ),
        throwsStateError,
      );

      expect(service.trustedInteractionActiveForTest, isFalse);
      service.onAppPaused();
      service.onAppResumed();
      expect(service.isLocked, isTrue);
    });

    test('concurrent pickers hold the guard until the last one ends', () async {
      await waitUntilResolved();

      await service.setPin('1234');
      await service.setMode(AppLockMode.pin);
      expect(await service.unlock(pin: '1234'), isTrue);

      final first = Completer<void>();
      final second = Completer<void>();
      final firstRun = service.runTrustedPlatformInteraction(
        () => first.future,
      );
      final secondRun = service.runTrustedPlatformInteraction(
        () => second.future,
      );

      expect(service.trustedInteractionActiveForTest, isTrue);
      first.complete();
      await firstRun;

      // The nested picker is still open, so the window stays open with it.
      expect(service.trustedInteractionActiveForTest, isTrue);
      service.onAppPaused();
      service.onAppResumed();
      expect(service.isLocked, isFalse);

      second.complete();
      await secondRun;
      expect(service.trustedInteractionActiveForTest, isFalse);
    });
  });

  group('AppLockSettings', () {
    test('disabled mode is not enabled', () {
      const settings = AppLockSettings(
        mode: AppLockMode.disabled,
        lockOnBackground: false,
        lockDelay: Duration.zero,
      );
      expect(settings.isEnabled, isFalse);
      expect(settings.requiresPin, isFalse);
      expect(settings.requiresBiometric, isFalse);
    });

    test('PIN mode requires PIN', () {
      const settings = AppLockSettings(
        mode: AppLockMode.pin,
        lockOnBackground: true,
        lockDelay: Duration.zero,
      );
      expect(settings.isEnabled, isTrue);
      expect(settings.requiresPin, isTrue);
      expect(settings.requiresBiometric, isFalse);
    });

    test('biometric mode requires biometric', () {
      const settings = AppLockSettings(
        mode: AppLockMode.biometric,
        lockOnBackground: true,
        lockDelay: Duration.zero,
      );
      expect(settings.isEnabled, isTrue);
      expect(settings.requiresPin, isFalse);
      expect(settings.requiresBiometric, isTrue);
    });
  });
}
