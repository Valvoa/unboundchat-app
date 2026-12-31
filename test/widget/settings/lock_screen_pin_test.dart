// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/pin_pad.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';

import '../../helpers/mock_secure_storage_service.dart';
import '../../helpers/test_app.dart';

class _LockService extends AppLockService {
  int attempts = 0;

  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.pin),
    isResolved: true,
  );

  @override
  Future<int> getPinLength() async => 6;

  @override
  Future<bool> unlock({
    String? pin,
    bool biometricAuthenticated = false,
  }) async {
    attempts++;
    return attempts > 1 && pin == '123456';
  }
}

class _SuccessLockService extends _LockService {
  @override
  Future<bool> unlock({
    String? pin,
    bool biometricAuthenticated = false,
  }) async {
    attempts++;
    return pin == '123456';
  }
}

/// Secure-store state behind the shared mock, for the real [AppLockService]
/// and its PIN throttle. The PIN is `1234`; its crypto and journal have their
/// own tests.
class _PinStore {
  _PinStore(this.throttle) {
    when(storage.reconcileAppLockPinVerifier).thenAnswer((_) async {});
    when(storage.hasAppLockPinVerifier).thenAnswer((_) async => true);
    when(storage.getAppLockPinLength).thenAnswer((_) async => 4);
    when(() => storage.verifyAppLockPin(any())).thenAnswer((call) async {
      verifications++;
      await verifyGate?.future;
      return call.positionalArguments.single == '1234';
    });
    when(storage.readAppLockPinThrottle).thenAnswer((_) async {
      await throttleGate?.future;
      return throttle;
    });
    when(
      () => storage.writeAppLockPinThrottle(
        failedAttempts: any(named: 'failedAttempts'),
        nextAllowedAt: any(named: 'nextAllowedAt'),
      ),
    ).thenAnswer((call) async {
      throttle = (
        failedAttempts: call.namedArguments[#failedAttempts] as int,
        nextAllowedAt: call.namedArguments[#nextAllowedAt] as DateTime,
      );
    });
    when(storage.deleteAppLockPinThrottle).thenAnswer((_) async {
      throttle = null;
    });
  }

  final storage = MockSecureStorageService();
  ({int failedAttempts, DateTime nextAllowedAt})? throttle;
  int verifications = 0;

  /// When set, the throttle read waits for it: the first check is in flight.
  Completer<void>? throttleGate;

  /// When set, the PIN check waits for it after counting the verification.
  Completer<void>? verifyGate;
}

void main() {
  group('PIN typed during the wrong-PIN delay', () {
    const failure = 'Unable to unlock. Try again.';
    const authChannel = MethodChannel('plugins.flutter.io/local_auth');
    late _PinStore store;
    late ({int failedAttempts, DateTime nextAllowedAt}) runningDelay;

    setUpAll(() => registerFallbackValue(DateTime.utc(2000)));

    setUp(() {
      // Lock on leaving, at once: the case where a late unlock is unsafe.
      SharedPreferences.setMockInitialValues({
        'app_lock_mode': AppLockMode.pin.index,
        'app_lock_on_background': true,
        'app_lock_delay': 0,
      });
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
            authChannel,
            (call) async =>
                call.method == 'getAvailableBiometrics' ? <String>[] : false,
          );
    });

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(authChannel, null);
    });

    /// Real service with three misses behind it: a 4 s delay is running.
    Future<AppLockService> showLock(
      WidgetTester tester,
      VoidCallback onUnlock,
    ) async {
      DateTime now() => tester.binding.clock.now().toUtc();
      runningDelay = (
        failedAttempts: 3,
        nextAllowedAt: now().add(const Duration(seconds: 4)),
      );
      store = _PinStore(runningDelay);
      final service = AppLockService(secureStorage: store.storage, clock: now);
      await tester.pumpWidget(
        createTestApp(
          overrides: [appLockServiceProvider.overrideWith(() => service)],
          child: LockScreen(onUnlock: onUnlock),
        ),
      );
      await tester.pump();
      expect(service.state.isResolved, isTrue);
      expect(service.isLocked, isTrue);
      return service;
    }

    Future<void> enterPin(WidgetTester tester, String pin) async {
      for (final digit in pin.split('')) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }
    }

    Future<void> leave(WidgetTester tester) async {
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
    }

    Future<void> comeBack(WidgetTester tester) async {
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
    }

    PinPad pad(WidgetTester tester) =>
        tester.widget<PinPad>(find.byType(PinPad));

    testWidgets('correct PIN unlocks after the delay without failure', (
      tester,
    ) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      await enterPin(tester, '1234');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(failure), findsNothing);
      expect(pad(tester).wrong, isFalse);
      expect(pad(tester).enabled, isFalse);
      expect(pad(tester).entered, 4);
      await tester.pump(const Duration(seconds: 3));
      expect(store.verifications, 0);

      await tester.pump(const Duration(milliseconds: 600));
      expect(store.verifications, 1);
      await tester.pump(const Duration(milliseconds: 200));
      expect(service.isLocked, isFalse);
      expect(unlocked, 1);
      expect(find.text(failure), findsNothing);
      expect(tester.takeException(), isNull);
    });

    testWidgets('startup keeps the running delay and counts the next miss', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);
      expect(service.settings.mode, AppLockMode.pin);
      await enterPin(tester, '0000');
      await tester.pump(const Duration(seconds: 3));
      expect(store.verifications, 0);
      expect(store.throttle, runningDelay);
      await tester.pump(const Duration(milliseconds: 1100));
      expect(store.verifications, 1);
      expect(store.throttle?.failedAttempts, 4);
      expect(service.isLocked, isTrue);
      expect(unlocked, 0);
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('wrong PIN gets the failure after the delay', (tester) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      await enterPin(tester, '0000');
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text(failure), findsNothing);
      await tester.pump(const Duration(seconds: 3));
      expect(store.verifications, 0);
      await tester.pump(const Duration(milliseconds: 600));
      expect(store.verifications, 1);
      expect(find.text(failure), findsOneWidget);
      expect(pad(tester).wrong, isTrue);
      await tester.pump(const Duration(milliseconds: 500));
      expect(pad(tester).entered, 0);
      expect(service.isLocked, isTrue);
      expect(store.throttle?.failedAttempts, 4);
      expect(unlocked, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaving drops the PIN and the app stays locked on return', (
      tester,
    ) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      await enterPin(tester, '1234');
      await tester.pump(const Duration(seconds: 1));
      await leave(tester);
      expect(pad(tester).entered, 0);
      expect(find.text(failure), findsNothing);

      // The delay ends while the app is away.
      await tester.pump(const Duration(seconds: 5));
      expect(store.verifications, 0);
      expect(service.isLocked, isTrue);

      await comeBack(tester);
      expect(service.isLocked, isTrue);
      expect(unlocked, 0);
      expect(store.verifications, 0);
      expect(store.throttle, runningDelay);
      expect(find.text(failure), findsNothing);
      expect(pad(tester).enabled, isTrue);
      expect(pad(tester).entered, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaving during the first check never arms the wait', (
      tester,
    ) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      // The throttle read is still pending when the user leaves.
      final gate = store.throttleGate = Completer<void>();
      await enterPin(tester, '1234');
      expect(pad(tester).enabled, isFalse);
      await leave(tester);
      gate.complete();
      await tester.pump();

      // The delay ends while the app is away. No frames run while away, so
      // the pad is checked after the return.
      await tester.pump(const Duration(seconds: 5));
      expect(store.verifications, 0);
      expect(service.isLocked, isTrue);
      expect(store.throttle, runningDelay);

      await comeBack(tester);
      expect(service.isLocked, isTrue);
      expect(unlocked, 0);
      expect(store.verifications, 0);
      expect(store.throttle, runningDelay);
      expect(find.text(failure), findsNothing);
      expect(pad(tester).enabled, isTrue);
      expect(pad(tester).entered, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaving and returning during the first check drops the PIN', (
      tester,
    ) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      // The user is back before the throttle read returns: only the departure
      // count can tell that they left.
      final gate = store.throttleGate = Completer<void>();
      await enterPin(tester, '1234');
      await leave(tester);
      await comeBack(tester);
      gate.complete();
      await tester.pump();
      expect(pad(tester).enabled, isTrue);
      expect(pad(tester).entered, 0);
      expect(find.text(failure), findsNothing);

      // The old wait would have ended here.
      await tester.pump(const Duration(seconds: 5));
      expect(store.verifications, 0);
      expect(store.throttle, runningDelay);
      expect(service.isLocked, isTrue);
      expect(unlocked, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('leaving during the delayed check keeps the app locked', (
      tester,
    ) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      await enterPin(tester, '1234');
      await tester.pump(const Duration(milliseconds: 500));
      // The delayed check of the correct PIN is in flight when the user leaves.
      final gate = store.verifyGate = Completer<void>();
      await tester.pump(const Duration(milliseconds: 3600));
      expect(store.verifications, 1);
      expect(service.isLocked, isTrue);
      await leave(tester);
      gate.complete();
      await tester.pump();
      expect(service.isLocked, isTrue);

      await tester.pump(const Duration(seconds: 1));
      await comeBack(tester);
      expect(service.isLocked, isTrue);
      expect(unlocked, 0);
      expect(store.verifications, 1);
      expect(find.text(failure), findsNothing);
      expect(pad(tester).enabled, isTrue);
      expect(pad(tester).entered, 0);
      expect(tester.takeException(), isNull);
    });

    testWidgets('returning before the delay ends needs a new entry', (
      tester,
    ) async {
      var unlocked = 0;
      final service = await showLock(tester, () => unlocked++);

      await enterPin(tester, '1234');
      await tester.pump(const Duration(seconds: 1));
      await leave(tester);
      await tester.pump(const Duration(seconds: 1));
      await comeBack(tester);
      expect(pad(tester).enabled, isTrue);
      expect(pad(tester).entered, 0);

      // The old wait would have ended here.
      await tester.pump(const Duration(seconds: 3));
      expect(store.verifications, 0);
      expect(store.throttle, runningDelay);
      expect(service.isLocked, isTrue);
      expect(unlocked, 0);
      expect(find.text(failure), findsNothing);

      await enterPin(tester, '1234');
      await tester.pump(const Duration(milliseconds: 200));
      expect(store.verifications, 1);
      expect(service.isLocked, isFalse);
      expect(unlocked, 1);
      expect(tester.takeException(), isNull);
    });
  });

  testWidgets('six digits unlock once after wrong PIN clears', (tester) async {
    final service = _LockService();
    var unlocked = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [appLockServiceProvider.overrideWith(() => service)],
        child: LockScreen(onUnlock: () => unlocked++),
      ),
    );
    await tester.pump();

    Future<void> enterPin() async {
      for (final digit in '123456'.split('')) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }
    }

    await enterPin();
    expect(service.attempts, 1);
    expect(find.text('Unable to unlock. Try again.'), findsOneWidget);
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 6);
    await tester.pump(const Duration(milliseconds: 499));
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 6);
    await tester.pump(const Duration(milliseconds: 1));
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 0);

    await enterPin();
    expect(service.attempts, 2);
    await tester.pump(const Duration(milliseconds: 119));
    expect(unlocked, 0);
    await tester.pump(const Duration(milliseconds: 1));
    expect(unlocked, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('reduced motion unlocks without the exit timer', (tester) async {
    final service = _SuccessLockService();
    var unlocked = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [appLockServiceProvider.overrideWith(() => service)],
        child: MediaQuery(
          data: const MediaQueryData(disableAnimations: true),
          child: LockScreen(onUnlock: () => unlocked++),
        ),
      ),
    );
    await tester.pump();

    Future<void> enterPin() async {
      for (final digit in '123456'.split('')) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }
    }

    await enterPin();
    await tester.pump();
    expect(unlocked, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('RTL lock accepts hardware digits and mirrors backspace', (
    tester,
  ) async {
    final service = _SuccessLockService();
    await tester.pumpWidget(
      createTestApp(
        overrides: [appLockServiceProvider.overrideWith(() => service)],
        child: Directionality(
          textDirection: TextDirection.rtl,
          child: LockScreen(onUnlock: () {}),
        ),
      ),
    );
    await tester.pump();
    final mirror = tester.widget<Transform>(
      find
          .ancestor(
            of: find.byIcon(AppIcons.backspaceOutlined),
            matching: find.byType(Transform),
          )
          .first,
    );
    expect(mirror.transform.storage[0], -1);
    for (final digit in '12345'.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.pump();
    expect(tester.widget<PinPad>(find.byType(PinPad)).entered, 4);
    for (final digit in '56'.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    expect(service.attempts, 1);
    await tester.pump(const Duration(seconds: 2));
  });
}
