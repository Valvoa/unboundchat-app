// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/pin_pad.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';

import '../../helpers/app_lock_startup_cases.dart';
import '../../helpers/design_golden_harness.dart';

// These screen tests keep the real AppLockService and PIN throttling. The
// secure-store boundary is a fixture; its crypto/journal has its own tests.
class _PinStore extends SecureStorageService {
  _PinStore(this.values, this.unavailable, {super.localDataIdentity});

  final Map<String, String> values;
  final bool Function() unavailable;
  int verifications = 0;
  int throttleWrites = 0;
  Future<void> Function()? onDeleteVerifier;
  ({int failedAttempts, DateTime nextAllowedAt})? _throttle;

  void _check() {
    if (unavailable()) throw PlatformException(code: 'unavailable');
  }

  @override
  Future<void> reconcileAppLockPinVerifier() async => _check();

  @override
  Future<bool> hasAppLockPinVerifier() async {
    _check();
    return values.containsKey('app_lock_pin_verifier_v1');
  }

  @override
  Future<int?> getAppLockPinLength() async =>
      values.containsKey('app_lock_pin_verifier_v1') ? 4 : null;

  @override
  Future<void> saveAppLockPinVerifier(
    String pin, {
    bool Function()? mutationIsCurrent,
  }) async {
    _check();
    values['app_lock_pin_verifier_v1'] = 'fixture';
  }

  @override
  Future<bool?> verifyAppLockPin(String pin) async {
    _check();
    verifications++;
    return values.containsKey('app_lock_pin_verifier_v1')
        ? pin == '1234'
        : null;
  }

  @override
  Future<({int failedAttempts, DateTime nextAllowedAt})?>
  readAppLockPinThrottle() async => _throttle;

  @override
  Future<void> writeAppLockPinThrottle({
    required int failedAttempts,
    required DateTime nextAllowedAt,
  }) async {
    _check();
    throttleWrites++;
    _throttle = (failedAttempts: failedAttempts, nextAllowedAt: nextAllowedAt);
  }

  @override
  Future<void> deleteAppLockPinThrottle() async => _throttle = null;

  @override
  Future<void> deleteAppLockPinVerifier() async {
    _check();
    await onDeleteVerifier?.call();
    values.remove('app_lock_pin_verifier_v1');
  }
}

class _FallbackGoldenService extends AppLockService {
  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.biometric),
    isResolved: true,
    authenticationAvailabilityKnown: true,
    platformAuthenticationAvailable: true,
    appPinAvailable: true,
  );

  @override
  Future<int> getPinLength() async => 4;

  @override
  Future<bool> authenticateWithBiometrics() async => false;
}

class _PinFallbackGoldenService extends _FallbackGoldenService {
  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.biometric),
    isResolved: true,
    authenticationAvailabilityKnown: true,
    platformAuthenticationAvailable: false,
    appPinAvailable: true,
  );
}

class _NoticeGoldenService extends _FallbackGoldenService {
  @override
  Future<bool> recoverUnprotectedBiometricLock() async {
    state = state.copyWith(
      settings: const AppLockSettings(mode: AppLockMode.disabled),
      isLocked: false,
    );
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  var deviceSupported = true;
  var enrolled = <String>[];
  var authResult = false;
  LocalAuthExceptionCode? authError;
  var authAttempts = 0;
  late _PinStore pinStore;
  var capabilityError = false;
  var storageError = false;
  var pinClock = DateTime.utc(2026, 9, 29);
  final authCalls = <Map<dynamic, dynamic>>[];
  final secureStore = <String, String>{};
  const authChannel = MethodChannel('plugins.flutter.io/local_auth');
  const storageChannel = MethodChannel(
    'plugins.it_nomads.com/flutter_secure_storage',
  );

  const pinVerifier = 'fixture';
  setUpAll(loadDesignGoldenFonts);

  setUp(() {
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.biometric.index,
    });
    deviceSupported = true;
    enrolled = [];
    authResult = false;
    authError = null;
    authAttempts = 0;
    capabilityError = false;
    storageError = false;
    pinClock = DateTime.utc(2026, 9, 29);
    authCalls.clear();
    secureStore.clear();
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(authChannel, (call) async {
      switch (call.method) {
        case 'isDeviceSupported':
          if (capabilityError) throw PlatformException(code: 'unavailable');
          return deviceSupported;
        case 'getAvailableBiometrics':
          return enrolled;
        case 'authenticate':
          authCalls.add(call.arguments as Map);
          return authResult;
      }
      return null;
    });
    messenger.setMockMethodCallHandler(storageChannel, (call) async {
      if (storageError) throw PlatformException(code: 'unavailable');
      final args = call.arguments as Map;
      final key = args['key'] as String;
      switch (call.method) {
        case 'read':
          return secureStore[key];
        case 'write':
          secureStore[key] = args['value'] as String;
        case 'delete':
          secureStore.remove(key);
      }
      return null;
    });
  });

  tearDown(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(authChannel, null);
    messenger.setMockMethodCallHandler(storageChannel, null);
  });

  Future<ProviderContainer> containerFor(
    WidgetTester tester, {
    LocalDataIdentity identity = const LocalDataIdentity.guest(),
  }) async {
    pinStore = _PinStore(
      secureStore,
      () => storageError,
      localDataIdentity: identity,
    );
    final container = ProviderContainer(
      overrides: [
        appLockServiceProvider.overrideWith(
          () => AppLockService(
            clock: () => pinClock,
            secureStorage: pinStore,
            biometricAuthenticator: () async {
              authAttempts++;
              if (authError != null) {
                throw LocalAuthException(code: authError!);
              }
              return LocalAuthentication().authenticate(
                localizedReason: 'Test device authentication',
              );
            },
          ),
        ),
      ],
    );
    addTearDown(container.dispose);
    for (
      var i = 0;
      i < 100 && !container.read(appLockServiceProvider).isResolved;
      i++
    ) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    expect(container.read(appLockServiceProvider).isResolved, isTrue);
    return container;
  }

  Future<void> showLock(
    WidgetTester tester,
    ProviderContainer container, {
    Brightness brightness = Brightness.light,
    Color seed = AccentPresets.defaultSeed,
    Locale locale = const Locale('en'),
    double textScale = 1,
    TargetPlatform? platform,
  }) async {
    final router = GoRouter(
      routes: [
        GoRoute(
          path: '/',
          builder: (_, _) => const Center(child: Text('private chat')),
        ),
      ],
    );
    addTearDown(router.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp.router(
          routerConfig: router,
          theme: AppTheme.fromSeed(
            seed,
            brightness,
          ).copyWith(platform: platform),
          locale: locale,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              disableAnimations: true,
              textScaler: TextScaler.linear(textScale),
            ),
            child: Consumer(
              builder: (context, ref, _) => LockOverlay(
                locked: ref.watch(isAppLockedProvider),
                lock: (_) => LockScreen(onUnlock: () {}),
                child: child!,
              ),
            ),
          ),
        ),
      ),
    );
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 30)),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
  }

  Future<void> waitForUnlock(
    WidgetTester tester,
    ProviderContainer container,
  ) async {
    // Platform replies use real time while widget callbacks use the test clock.
    for (var i = 0; i < 100 && container.read(isAppLockedProvider); i++) {
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
    }
    await tester.pump();
  }

  for (final (language, reason) in [
    ('en', 'Authenticate to unlock UnboundChat'),
    ('de', 'Authentifizieren, um UnboundChat zu entsperren'),
    ('zh', '验证身份以解锁 UnboundChat'),
  ]) {
    testWidgets('OS prompt uses the saved $language language and app name', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({'app_locale': language});
      final container = ProviderContainer(
        overrides: [
          appLockServiceProvider.overrideWith(
            () => AppLockService(
              secureStorage: _PinStore(secureStore, () => false),
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await tester.runAsync(() async {
        final service = container.read(appLockServiceProvider.notifier);
        while (!container.read(appLockServiceProvider).isResolved) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        await service.authenticateWithBiometrics();
      });
      expect(authCalls.single['localizedReason'], reason);
      await tester.pump(const Duration(seconds: 3));
    });
  }

  for (final scenario in lockStartupCases()) {
    testWidgets('startup cover after ${scenario.name}', (tester) async {
      SharedPreferences.setMockInitialValues({...scenario.preferences});
      if (scenario.verifier) {
        secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
      }
      final container = await containerFor(tester, identity: scenario.identity);
      await showLock(tester, container);
      expect(
        find.byType(LockScreen),
        scenario.expected == AppLockMode.disabled
            ? findsNothing
            : findsOneWidget,
      );
      expect(
        find.byType(PinPad),
        scenario.expected == AppLockMode.pin ? findsOneWidget : findsNothing,
      );
      expect(authAttempts, scenario.expected == AppLockMode.biometric ? 1 : 0);
      await tester.pump(const Duration(seconds: 3));
    });
  }

  testWidgets(
    'first setup stopped before activation does not show a PIN prompt',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'app_lock_pin_requires_fresh_setup': true,
      });
      secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(find.byType(LockScreen), findsNothing);
      expect(authAttempts, 0);
    },
  );

  testWidgets('the keypad accepts all six digits of a legacy PIN', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'app_lock_pin_hash': sha256.convert(utf8.encode('123456')).toString(),
      'app_lock_pin_length': 6,
    });
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(find.byType(PinPad), findsOneWidget);
    for (final digit in '123456'.split('')) {
      expect(pinStore.verifications, 0);
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    await waitForUnlock(tester, container);
    expect(pinStore.verifications, 1);
    expect(container.read(isAppLockedProvider), isFalse);
    expect(secureStore.containsKey('app_lock_pin_verifier_v1'), isTrue);
    expect(authAttempts, 0);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('an incomplete legacy PIN leaves startup unconfigured', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'app_lock_pin_hash': sha256.convert(utf8.encode('123456')).toString(),
    });
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(find.byType(LockScreen), findsNothing);
    expect(authAttempts, 0);
    expect(container.read(isAppLockedProvider), isFalse);
  });

  testWidgets('an explicit PIN mode stays covered without a verifier', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'app_lock_mode': AppLockMode.pin.index,
    });
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(find.byType(PinPad), findsOneWidget);
    expect(container.read(isAppLockedProvider), isTrue);
    expect(authAttempts, 0);
  });

  testWidgets('missing biometrics offers device credential and unlocks', (
    tester,
  ) async {
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(container.read(isAppLockedProvider), isTrue);
    expect(
      find.text('Unlock with device PIN, pattern or password'),
      findsWidgets,
    );
    authResult = true;
    await tester.tap(
      find.text('Unlock with device PIN, pattern or password').last,
    );
    await tester.pump();
    expect(authCalls.last['biometricOnly'], isFalse);
    expect(container.read(isAppLockedProvider), isFalse);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('missing biometrics offers app PIN without platform auth', (
    tester,
  ) async {
    deviceSupported = false;
    secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(tester.takeException(), isNull);
    expect(find.text('Enter your PIN'), findsOneWidget);
    expect(container.read(isAppLockedProvider), isTrue);
    for (final digit in '1234'.split('')) {
      await tester.tap(find.text(digit));
      await tester.pump();
    }
    await waitForUnlock(tester, container);
    expect(authCalls, isEmpty);
    expect(container.read(isAppLockedProvider), isFalse);
    await tester.pump(const Duration(seconds: 3));
  });

  for (final biometrics in [
    <String>['fingerprint'],
    <String>[],
  ]) {
    testWidgets('platform auth never offers or accepts app PIN: $biometrics', (
      tester,
    ) async {
      enrolled = biometrics;
      secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(find.byType(PinPad), findsNothing);
      expect(find.text('Enter your PIN'), findsNothing);
      final unlocked = await tester.runAsync(
        () =>
            container.read(appLockServiceProvider.notifier).unlock(pin: '1234'),
      );
      expect(unlocked, isFalse);
      expect(pinStore.verifications, 0);
      expect(pinStore.throttleWrites, 0);
      expect(container.read(isAppLockedProvider), isTrue);
      await tester.pump(const Duration(seconds: 3));
    });
  }

  for (final biometrics in [
    <String>['fingerprint'],
    <String>[],
  ]) {
    testWidgets(
      'service rejects app PIN without throttle writes: $biometrics',
      (tester) async {
        enrolled = biometrics;
        secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
        final container = await containerFor(tester);
        final unlocked = await tester.runAsync(
          () => container
              .read(appLockServiceProvider.notifier)
              .unlock(pin: '1234'),
        );
        expect(unlocked, isFalse);
        expect(pinStore.verifications, 0);
        expect(pinStore.throttleWrites, 0);
        expect(authAttempts, 0);
        expect(container.read(isAppLockedProvider), isTrue);
      },
    );
  }

  testWidgets('PIN unlock rechecks a platform credential added since startup', (
    tester,
  ) async {
    deviceSupported = false;
    secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
    final container = await containerFor(tester);
    deviceSupported = true;
    final unlocked = await tester.runAsync(
      () => container.read(appLockServiceProvider.notifier).unlock(pin: '1234'),
    );
    expect(unlocked, isFalse);
    expect(pinStore.verifications, 0);
    expect(pinStore.throttleWrites, 0);
    expect(
      container.read(appLockServiceProvider).platformAuthenticationAvailable,
      isTrue,
    );
  });

  for (final outcome in {
    'DeviceBusy':
        LocalAuthExceptionCode.biometricHardwareTemporarilyUnavailable,
    'DisabledByPolicy': LocalAuthExceptionCode.unknownError,
    'DeviceNotPresent': LocalAuthExceptionCode.noBiometricHardware,
    'missing UI': LocalAuthExceptionCode.uiUnavailable,
  }.entries) {
    testWidgets('Windows ${outcome.key} keeps lock and offers Retry', (
      tester,
    ) async {
      deviceSupported = false;
      authError = outcome.value;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(
        container.read(appLockSettingsProvider).mode,
        AppLockMode.biometric,
      );
      expect(container.read(isAppLockedProvider), isTrue);
      expect(find.text('App lock turned off'), findsNothing);
      expect(find.text('Retry'), findsOneWidget);
      expect(authAttempts, 1);
      authError = null;
      deviceSupported = true;
      authResult = true;
      await tester.tap(find.text('Retry'));
      await waitForUnlock(tester, container);
      expect(container.read(isAppLockedProvider), isFalse);
      expect(
        container.read(appLockSettingsProvider).mode,
        AppLockMode.biometric,
      );
      await tester.pump(const Duration(seconds: 3));
    });
  }

  for (final code in [
    LocalAuthExceptionCode.userCanceled,
    LocalAuthExceptionCode.temporaryLockout,
    LocalAuthExceptionCode.biometricLockout,
  ]) {
    testWidgets(
      '${code.name} with no reported biometrics never enables app PIN',
      (tester) async {
        secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
        authError = code;
        final container = await containerFor(tester);
        await showLock(tester, container);
        expect(find.byType(PinPad), findsNothing);
        expect(find.text('Enter your PIN'), findsNothing);
        expect(
          find.text('Unlock with device PIN, pattern or password'),
          findsOneWidget,
        );
        expect(container.read(isAppLockedProvider), isTrue);
        expect(
          container.read(appLockSettingsProvider).mode,
          AppLockMode.biometric,
        );
        final unlocked = await tester.runAsync(
          () => container
              .read(appLockServiceProvider.notifier)
              .unlock(pin: '1234'),
        );
        expect(unlocked, isFalse);
        expect(pinStore.verifications, 0);
        expect(pinStore.throttleWrites, 0);
        await tester.pump(const Duration(seconds: 3));
      },
    );
  }

  testWidgets(
    'unsupported capability with successful auth unlocks without disabling',
    (tester) async {
      deviceSupported = false;
      authResult = true;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(authAttempts, 1);
      expect(container.read(isAppLockedProvider), isFalse);
      expect(
        container.read(appLockSettingsProvider).mode,
        AppLockMode.biometric,
      );
      expect(find.text('App lock turned off'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    },
  );

  for (final code in [
    LocalAuthExceptionCode.noCredentialsSet,
    LocalAuthExceptionCode.noBiometricsEnrolled,
  ]) {
    testWidgets('${code.name} is explicit proof of no platform credential', (
      tester,
    ) async {
      deviceSupported = false;
      authError = code;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(tester.takeException(), isNull);
      expect(authAttempts, 1);
      expect(
        container.read(appLockSettingsProvider).mode,
        AppLockMode.disabled,
      );
      expect(find.text('App lock turned off'), findsOneWidget);
      expect(find.text('private chat').hitTestable(), findsNothing);
      await tester.tap(find.text('OK'));
      await tester.pump(const Duration(seconds: 3));
      expect(find.byType(LockScreen), findsNothing);
    });
  }

  testWidgets('false platform reply cannot prove absence of credentials', (
    tester,
  ) async {
    deviceSupported = false;
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(authAttempts, 1);
    expect(container.read(isAppLockedProvider), isTrue);
    expect(container.read(appLockSettingsProvider).mode, AppLockMode.biometric);
    expect(find.text('Retry'), findsOneWidget);
    expect(find.text('App lock turned off'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets(
    'Retry resolves a secure-store failure at startup without dropping cover',
    (tester) async {
      deviceSupported = false;
      secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
      storageError = true;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('private chat').hitTestable(), findsNothing);
      storageError = false;
      await tester.tap(find.text('Retry'));
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 30)),
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(find.byType(PinPad), findsOneWidget);
      expect(container.read(isAppLockedProvider), isTrue);
      expect(authAttempts, 0);
      for (final digit in '1234'.split('')) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }
      await waitForUnlock(tester, container);
      expect(container.read(isAppLockedProvider), isFalse);
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets(
    'no platform credential: wrong app PIN stays locked through backoff',
    (tester) async {
      deviceSupported = false;
      secureStore['app_lock_pin_verifier_v1'] = pinVerifier;
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(find.text('Enter your PIN'), findsOneWidget);
      final callsBeforePin = authCalls.length;
      await tester.pump();
      for (final digit in '4321'.split('')) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }
      expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 4);
      expect(tester.widget<PinPad>(find.byType(PinPad)).enabled, isFalse);
      for (
        var i = 0;
        i < 100 && find.text('Unable to unlock. Try again.').evaluate().isEmpty;
        i++
      ) {
        await tester.pump();
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
      }
      expect(find.text('Unable to unlock. Try again.'), findsOneWidget);
      expect(container.read(isAppLockedProvider), isTrue);
      expect(authCalls.length, callsBeforePin);
      // The same saved PIN remains valid after the rejected attempt's backoff.
      pinClock = pinClock.add(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 500));
      expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);
      expect(tester.widget<PinPad>(find.byType(PinPad)).enabled, isTrue);
      for (final digit in '1234'.split('')) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }
      await waitForUnlock(tester, container);
      expect(authCalls.length, callsBeforePin);
      expect(container.read(isAppLockedProvider), isFalse);
      await tester.pump(const Duration(seconds: 3));
    },
  );

  testWidgets('secure-store failure during recovery keeps lock enabled', (
    tester,
  ) async {
    deviceSupported = false;
    final container = await containerFor(tester);
    storageError = true;
    await showLock(tester, container);
    expect(container.read(isAppLockedProvider), isTrue);
    expect(container.read(appLockSettingsProvider).mode, AppLockMode.biometric);
    expect(find.text('App lock turned off'), findsNothing);
  });

  testWidgets('no credential disables lock and shows notice only once', (
    tester,
  ) async {
    deviceSupported = false;
    authError = LocalAuthExceptionCode.noCredentialsSet;
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(tester.takeException(), isNull);
    expect(find.text('private chat').hitTestable(), findsNothing);
    expect(container.read(isAppLockedProvider), isTrue);
    expect(container.read(appLockServiceProvider).isLocked, isFalse);
    expect(container.read(appLockSettingsProvider).mode, AppLockMode.disabled);
    expect(find.text('App lock turned off'), findsOneWidget);
    expect(authAttempts, 1);
    await tester.tap(find.text('OK'));
    await waitForUnlock(tester, container);
    expect(find.byType(LockScreen), findsNothing);
    expect(find.text('private chat').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    final restarted = await containerFor(tester);
    await showLock(tester, restarted);
    expect(find.text('App lock turned off'), findsNothing);
    expect(restarted.read(appLockSettingsProvider).mode, AppLockMode.disabled);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('Windows recovery notice explains missing Windows Hello', (
    tester,
  ) async {
    deviceSupported = false;
    authError = LocalAuthExceptionCode.noBiometricsEnrolled;
    final container = await containerFor(tester);
    await showLock(tester, container, platform: TargetPlatform.windows);
    expect(
      find.text(
        'App lock was turned off because Windows Hello is not set up and no '
        'app PIN is set. Set up Windows Hello or an app PIN to protect your chats.',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('no secure screen lock'), findsNothing);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('recovery stores the notice before disabled-mode cleanup', (
    tester,
  ) async {
    deviceSupported = false;
    authError = LocalAuthExceptionCode.noCredentialsSet;
    final container = await containerFor(tester);
    var pendingAtCleanup = false;
    pinStore.onDeleteVerifier = () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.reload();
      pendingAtCleanup =
          prefs.getBool('app_lock_no_credential_notice_pending') ?? false;
    };
    await showLock(tester, container);
    expect(pendingAtCleanup, isTrue);
    expect(container.read(appLockSettingsProvider).mode, AppLockMode.disabled);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('notice survives a restart before OK and clears after OK', (
    tester,
  ) async {
    deviceSupported = false;
    authError = LocalAuthExceptionCode.noCredentialsSet;
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(find.text('App lock turned off'), findsOneWidget);
    final attempts = authAttempts;
    await tester.pumpWidget(const SizedBox.shrink());

    final restarted = await containerFor(tester);
    await showLock(tester, restarted);
    expect(find.text('App lock turned off'), findsOneWidget);
    expect(find.text('private chat').hitTestable(), findsNothing);
    expect(restarted.read(appLockSettingsProvider).mode, AppLockMode.disabled);
    expect(authAttempts, attempts);
    await tester.tap(find.text('OK'));
    await waitForUnlock(tester, restarted);
    expect(find.text('private chat').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());

    final acknowledged = await containerFor(tester);
    await showLock(tester, acknowledged);
    expect(find.text('App lock turned off'), findsNothing);
    expect(authAttempts, attempts);
    await tester.pump(const Duration(seconds: 3));
  });

  testWidgets('enrolled biometrics keeps its normal unlock path', (
    tester,
  ) async {
    enrolled = ['fingerprint'];
    final container = await containerFor(tester);
    await showLock(tester, container);
    expect(find.text('Unlock with Biometrics'), findsOneWidget);
    expect(container.read(isAppLockedProvider), isTrue);
    authResult = true;
    await tester.tap(find.text('Unlock with Biometrics'));
    await tester.pump();
    expect(container.read(isAppLockedProvider), isFalse);
    await tester.pump(const Duration(seconds: 3));
  });

  for (final brokenCheck in ['platform', 'secure storage']) {
    testWidgets('$brokenCheck error never disables or unlocks the lock', (
      tester,
    ) async {
      deviceSupported = false;
      capabilityError = brokenCheck == 'platform';
      storageError = brokenCheck == 'secure storage';
      final container = await containerFor(tester);
      await showLock(tester, container);
      expect(container.read(isAppLockedProvider), isTrue);
      expect(
        container.read(appLockSettingsProvider).mode,
        AppLockMode.biometric,
      );
      expect(find.text('App lock turned off'), findsNothing);
      await tester.pump(const Duration(seconds: 3));
    });
  }
  final viewports = [
    const Size(344, 882),
    const Size(412, 892),
    const Size(884, 1104),
    const Size(1180, 820),
    const Size(820, 1180),
    const Size(1280, 800),
    const Size(720, 900),
  ];
  for (final (index, viewport) in viewports.indexed) {
    for (final brightness in Brightness.values) {
      testWidgets(
        'inline notice ${viewport.width}x${viewport.height} ${brightness.name}: scale, accent, focus',
        (tester) async {
          tester.view.physicalSize = viewport;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.resetPhysicalSize);
          addTearDown(tester.view.resetDevicePixelRatio);
          deviceSupported = false;
          authError = LocalAuthExceptionCode.noCredentialsSet;
          final container = await containerFor(tester);
          await showLock(
            tester,
            container,
            brightness: brightness,
            seed: AccentPresets.all[[0, 5, 6][index % 3]].color,
            locale: Locale(['en', 'ar', 'hu'][index % 3]),
            textScale: 1.3,
          );
          expect(tester.takeException(), isNull);
          expect(find.byType(PinPad), findsNothing);
          final context = tester.element(find.byType(LockScreen));
          final ok = MaterialLocalizations.of(context).okButtonLabel;
          expect(find.text(ok).hitTestable(), findsOneWidget);
          expect(
            tester.getSemantics(find.text(ok)),
            matchesSemantics(
              label: ok,
              isButton: true,
              hasTapAction: true,
              hasFocusAction: true,
              hasEnabledState: true,
              isEnabled: true,
              isFocusable: true,
            ),
          );
          expect(find.text('private chat').hitTestable(), findsNothing);
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          expect(
            Focus.of(tester.element(find.text(ok))).hasFocus,
            isTrue,
            reason:
                'Tab must reach the notice OK button; ${FocusManager.instance.primaryFocus}',
          );
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await waitForUnlock(tester, container);
          expect(find.byType(LockScreen), findsNothing);
          expect(find.text('private chat').hitTestable(), findsOneWidget);
          await tester.pump(const Duration(seconds: 3));
        },
      );
    }
  }

  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      for (final surface in ['windows_notice', 'pin_settings']) {
        testWidgets('polish $surface ${brightness.name} ${form.name} golden', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, form);
          final windows = surface == 'windows_notice';
          await pumpDesignGolden(
            tester,
            home: Builder(
              builder: (context) => Theme(
                data: Theme.of(context).copyWith(
                  platform: windows
                      ? TargetPlatform.windows
                      : TargetPlatform.android,
                ),
                child: windows
                    ? LockScreen(onUnlock: () {})
                    : const AppLockSettingsScreen(),
              ),
            ),
            brightness: brightness,
            formFactor: form,
            overrides: [
              appLockServiceProvider.overrideWith(
                windows
                    ? _NoticeGoldenService.new
                    : _PinFallbackGoldenService.new,
              ),
            ],
          );
          await expectLater(
            find.byType(windows ? LockScreen : AppLockSettingsScreen),
            matchesGoldenFile(
              'goldens/lock_polish_${surface}_${brightness.name}_${form.name}.png',
            ),
          );
        });
      }
    }
  }

  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      for (final surface in ['lock', 'notice', 'settings']) {
        testWidgets('fallback $surface ${brightness.name} ${form.name} golden', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, form);
          await pumpDesignGolden(
            tester,
            home: surface != 'settings'
                ? LockScreen(onUnlock: () {})
                : const AppLockSettingsScreen(),
            brightness: brightness,
            formFactor: form,
            overrides: [
              appLockServiceProvider.overrideWith(
                surface == 'notice'
                    ? _NoticeGoldenService.new
                    : _FallbackGoldenService.new,
              ),
            ],
          );
          await expectLater(
            find.byType(
              surface != 'settings' ? LockScreen : AppLockSettingsScreen,
            ),
            matchesGoldenFile(
              'goldens/lock_fallback_${surface}_${brightness.name}_${form.name}.png',
            ),
          );
        });
      }
    }
  }
}
