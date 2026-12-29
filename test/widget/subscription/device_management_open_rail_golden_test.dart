// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

// Representative devices, not a claim about live sessions.
final _devices = [
  DeviceInfo(
    id: 'one',
    deviceId: 'phone',
    deviceName: 'Samsung Galaxy S24 Ultra',
    platform: 'android',
    isCurrentDevice: true,
    lastActiveAt: DateTime(2026, 9, 29, 14, 0),
  ),
  DeviceInfo(
    id: 'two',
    deviceId: 'desktop',
    deviceName: 'Studio desktop',
    platform: 'windows',
    lastActiveAt: DateTime(2026, 9, 29, 13, 58),
  ),
  DeviceInfo(
    id: 'three',
    deviceId: 'laptop',
    deviceName: 'ThinkPad X1 Carbon — work and travel',
    platform: 'linux',
    lastActiveAt: DateTime(2026, 9, 28, 18, 30),
  ),
];

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final viewport in [
    (name: 'phone', size: const Size(360, 780), desktop: false),
    (name: 'tablet', size: const Size(820, 1180), desktop: false),
    (name: 'desktop', size: const Size(1280, 800), desktop: true),
  ]) {
    for (final brightness in Brightness.values) {
      for (final accent in [AccentPresets.all[5], AccentPresets.all[6]]) {
        testWidgets(
          'device QA ${viewport.name} ${brightness.name} ${accent.name}',
          (tester) async {
            tester.view.physicalSize = viewport.size;
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            PlatformUI.debugIsDesktopOverride = viewport.desktop;
            addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
            await tester.pumpWidget(
              createTestApp(
                theme: AppTheme.fromSeed(accent.color, brightness),
                overrides: [
                  userDevicesProvider.overrideWithValue(AsyncData(_devices)),
                ],
                child: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(
                      context,
                    ).copyWith(disableAnimations: true),
                    child: const DeviceManagementScreen(),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            expect(tester.takeException(), isNull);
            await expectLater(
              find.byType(DeviceManagementScreen),
              matchesGoldenFile(
                'goldens/devices_${viewport.name}_${brightness.name}_${accent.name.toLowerCase()}.png',
              ),
            );
          },
        );
      }
    }
  }
  for (final brightness in Brightness.values) {
    for (final form in DesignGoldenFormFactor.values) {
      testWidgets('devices ${brightness.name} ${form.name}', (tester) async {
        prepareDesignGoldenViewport(tester, form);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: form,
          home: const DeviceManagementScreen(),
          overrides: [
            userDevicesProvider.overrideWithValue(AsyncData(_devices)),
          ],
        );
        await expectLater(
          find.byType(Scaffold).first,
          matchesGoldenFile(
            'goldens/devices_${brightness.name}_${form.name}.png',
          ),
        );
      });
    }
  }
}
