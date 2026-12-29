// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../../helpers/service_failure_logs.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    SharedPreferences.setMockInitialValues({});
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (_) async => null,
    );
  });
  tearDown(() {
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      null,
    );
  });

  Future<AppLockService> ready({
    Future<bool> Function()? authenticate,
    SharedPreferences? preferences,
  }) async {
    final container = ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(
          () => AppLockService(
            biometricAuthenticator: authenticate,
            settingsPreferences: preferences,
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    final service = container.read(appLockServiceProvider.notifier);
    while (!container.read(appLockServiceProvider).isResolved) {
      await Future<void>.delayed(Duration.zero);
    }
    await service.setMode(AppLockMode.biometric);
    await service.unlock(biometricAuthenticated: true);
    return service;
  }

  test('desktop hidden locks on restoration without paused', () async {
    final service = await ready();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(service.isLocked, isTrue);
  });

  test('desktop hide retains the trusted picker return exemption', () async {
    final service = await ready();
    await service.runTrustedPlatformInteraction(() async {
      binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    });
    expect(service.isLocked, isFalse);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    expect(service.isLocked, isTrue);
  });

  test(
    'completed prompt without lifecycle cannot exempt a real departure',
    () async {
      final service = await ready(authenticate: () async => true);
      expect(await service.authenticateWithBiometrics(), isTrue);
      await service.unlock(biometricAuthenticated: true);
      service.onAppPaused();
      service.onAppResumed();
      expect(service.isLocked, isTrue);
    },
  );

  test(
    'prompt pause completed before restore preserves the fresh unlock',
    () async {
      final prompt = Completer<bool>();
      final service = await ready(authenticate: () => prompt.future);
      final authentication = service.authenticateWithBiometrics();
      await Future<void>.delayed(Duration.zero);
      service.onAppPaused();
      prompt.complete(true);
      expect(await authentication, isTrue);
      await service.unlock(biometricAuthenticated: true);
      service.onAppResumed();
      expect(service.isLocked, isFalse);
      service.onAppPaused();
      service.onAppResumed();
      expect(service.isLocked, isTrue);
    },
  );

  test(
    'overlapping setting edits preserve both acknowledged choices',
    () async {
      final store = _HeldPreferences();
      final service = await ready(preferences: store);
      await service.setLockOnBackground(false);
      final enabled = service.setLockOnBackground(true);
      await store.entered.future;
      final delay = service.setLockDelay(const Duration(seconds: 30));
      await Future<void>.delayed(Duration.zero);
      store.release.complete();
      await Future.wait([enabled, delay]);
      expect(service.settings.lockOnBackground, isTrue);
      expect(service.settings.lockDelay, const Duration(seconds: 30));
      expect(store.values['app_lock_on_background'], isTrue);
      expect(store.values['app_lock_delay'], 30);
    },
  );

  test('refused setting save preserves state and reports failure', () async {
    final service = await ready(preferences: _HeldPreferences(refuse: true));
    final logs = captureServiceFailureLogs();
    await expectLater(service.setLockOnBackground(false), throwsStateError);
    expect(service.settings.lockOnBackground, isTrue);
    expectServiceFailureLog(
      logs,
      event: 'storage.policy_mutation.degraded',
      source: 'app_lock_service',
    );
  });
}

class _HeldPreferences implements SharedPreferences {
  _HeldPreferences({this.refuse = false});
  final bool refuse;
  final entered = Completer<void>();
  final release = Completer<void>();
  final values = <String, Object>{};

  @override
  Future<bool> setBool(String key, bool value) async {
    if (refuse) return false;
    if (value) {
      entered.complete();
      await release.future;
    }
    values[key] = value;
    return true;
  }

  @override
  Future<bool> setInt(String key, int value) async {
    if (refuse) return false;
    values[key] = value;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
