// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_segmented.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../helpers/test_app.dart';

class _UnavailableBiometrics extends AppLockService {
  AppLockMode? selectedMode;

  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.biometric),
    isResolved: true,
    biometricsAvailable: false,
    authenticationAvailabilityKnown: true,
    platformAuthenticationAvailable: true,
  );

  @override
  Future<bool> hasPin() async => true;

  @override
  Future<void> setMode(AppLockMode mode) async => selectedMode = mode;
}

class _PinFallback extends _UnavailableBiometrics {
  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.biometric),
    isResolved: true,
    authenticationAvailabilityKnown: true,
    platformAuthenticationAvailable: false,
    appPinAvailable: true,
  );
}

void main() {
  testWidgets('free user can choose PIN while biometric mode is unavailable', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          appLockServiceProvider.overrideWith(_UnavailableBiometrics.new),
          effectiveProProvider.overrideWithValue(false),
        ],
        child: const AppLockSettingsScreen(),
      ),
    );
    await tester.pump();
    final control = tester.widget<PillSegmented<AppLockMode>>(
      find.byType(PillSegmented<AppLockMode>),
    );
    expect(control.value, AppLockMode.biometric);
    expect(find.text('Device screen lock'), findsOneWidget);
    expect(
      find.text('Unlock with device PIN, pattern or password'),
      findsOneWidget,
    );
    expect(control.segments.map((segment) => segment.value), [
      AppLockMode.pin,
      AppLockMode.biometric,
    ]);
    expect(find.byType(PillSegmented<Duration>), findsNothing);
    expect(find.byType(PillChip), findsNWidgets(5));
    expect(
      tester
          .widgetList<PillChip>(find.byType(PillChip))
          .where((chip) => chip.on),
      hasLength(1),
    );
    await tester.tap(find.text('PIN').first);
    await tester.pump();
    final element = tester.element(find.byType(AppLockSettingsScreen));
    final container = ProviderScope.containerOf(element);
    expect(
      (container.read(appLockServiceProvider.notifier)
              as _UnavailableBiometrics)
          .selectedMode,
      AppLockMode.pin,
    );
  });
  testWidgets('saved biometric mode explains the app PIN fallback', (
    tester,
  ) async {
    final service = _PinFallback();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          appLockServiceProvider.overrideWith(() => service),
          effectiveProProvider.overrideWithValue(false),
        ],
        child: const AppLockSettingsScreen(),
      ),
    );
    await tester.pump();
    expect(find.text('Use a 4-6 digit PIN'), findsOneWidget);
    expect(find.text('Enter your PIN'), findsNothing);
    expect(
      tester
          .widget<PillSegmented<AppLockMode>>(
            find.byType(PillSegmented<AppLockMode>),
          )
          .value,
      AppLockMode.biometric,
    );
    await tester.tap(find.text('PIN').first);
    await tester.pump();
    expect(service.selectedMode, AppLockMode.pin);
  });
}
