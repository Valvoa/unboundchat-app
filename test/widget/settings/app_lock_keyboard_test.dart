// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/set_pin_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';

import '../../helpers/test_app.dart';

class _PinService extends AppLockService {
  _PinService(SecureStorageService storage) : super(secureStorage: storage);
  Future<AppLockPinChangeProof?>? verification;
  @override
  Future<AppLockPinChangeProof?> authorizePinChange(
    String pin, {
    bool Function()? requestIsCurrent,
  }) => verification = super.authorizePinChange(
    pin,
    requestIsCurrent: requestIsCurrent,
  );
  String? savedPin;

  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.pin),
    isResolved: true,
  );

  @override
  Future<bool> setPin(
    String pin, {
    bool forSetup = false,
    AppLockPinChangeProof? changeProof,
    bool Function()? requestIsCurrent,
  }) async {
    savedPin = pin;
    return true;
  }
}

void main() {
  testWidgets('PIN confirm and save fit a small screen at large text', (
    tester,
  ) async {
    await initTestPreferences();
    final l10n = AppLocalizationsEn();
    final secure = <String, String>{};
    const channel = MethodChannel(
      'plugins.it_nomads.com/flutter_secure_storage',
    );
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          final args = call.arguments as Map;
          final key = args['key'] as String?;
          if (call.method == 'read') return secure[key];
          if (call.method == 'write') secure[key!] = args['value'] as String;
          if (call.method == 'delete') secure.remove(key);
          return null;
        });
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null),
    );
    final storage = SecureStorageService(
      argon2idParameters: const crypto_isolate.Argon2idParameters(
        memoryKiB: 64,
        iterations: 1,
        parallelism: 1,
      ),
    );
    await tester.runAsync(() => storage.saveAppLockPinVerifier('1234'));
    final service = _PinService(storage);
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1;
    tester.platformDispatcher.textScaleFactorTestValue = 1.2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(
      createTestApp(
        overrides: [appLockServiceProvider.overrideWith(() => service)],
        child: const AppLockSettingsScreen(),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(find.text(l10n.changePin), 100);
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.changePin));
    await tester.pumpAndSettle();
    // Current PIN verification precedes choosing and confirming the new PIN.
    for (final digit in '1234'.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    await tester.runAsync(() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await service.verification;
    });
    await tester.pumpAndSettle();
    for (final digit in '1234'.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(find.text(l10n.confirmPinTitle), findsWidgets);
    expect(tester.takeException(), isNull);

    for (final digit in '1234'.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(service.savedPin, '1234');
    expect(find.byType(SetPinScreen), findsNothing);
  });
}
