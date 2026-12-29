// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/set_pin_screen.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';

import '../../helpers/design_golden_harness.dart';

class _GoldenSetPinService extends AppLockService {
  @override
  AppLockState build() => const AppLockState(
    settings: AppLockSettings(mode: AppLockMode.disabled),
    isResolved: true,
  );

  @override
  Future<void> discardUnconfirmedPinSetup() async {}
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  Future<void> enter(WidgetTester tester, String pin) async {
    for (final digit in pin.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
  }

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final state in ['enter', 'confirm', 'mismatch']) {
        testWidgets('set PIN $state $brightness $formFactor', (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            tickerModeEnabled: state == 'mismatch',
            overrides: [
              appLockServiceProvider.overrideWith(_GoldenSetPinService.new),
            ],
            home: Builder(
              builder: (context) => MediaQuery(
                data: MediaQuery.of(
                  context,
                ).copyWith(disableAnimations: state != 'mismatch'),
                child: const SetPinScreen(forSetup: true),
              ),
            ),
          );
          if (state == 'mismatch') {
            await tester.pump(const Duration(seconds: 2));
          }
          if (state != 'enter') {
            await enter(tester, '1234');
          }
          if (state == 'mismatch') {
            await enter(tester, '5678');
            await tester.pump(const Duration(milliseconds: 100));
          }
          await expectLater(
            find.byType(SetPinScreen),
            matchesGoldenFile(
              'goldens/set_pin_${state}_${brightness.name}_${formFactor.name}.png',
            ),
          );
          if (state == 'mismatch') {
            await tester.pump(const Duration(milliseconds: 500));
          }
        });
      }
    }
  }

  testWidgets('set PIN RTL light mobile', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      overrides: [
        appLockServiceProvider.overrideWith(_GoldenSetPinService.new),
      ],
      home: const Directionality(
        textDirection: TextDirection.rtl,
        child: SetPinScreen(forSetup: true),
      ),
    );
    await expectLater(
      find.byType(SetPinScreen),
      matchesGoldenFile('goldens/set_pin_enter_rtl_light_mobile.png'),
    );
  });
}
