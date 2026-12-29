// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/desktop_settings_shell.dart';
import 'package:unboundchat/features/settings/presentation/screens/settings_screen.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);

  for (final brightness in Brightness.values) {
    for (final category in [
      SettingsCategory.account,
      SettingsCategory.danger,
    ]) {
      testWidgets('${brightness.name} desktop ${category.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.desktop);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: DesignGoldenFormFactor.desktop,
          overrides: _baseOverrides(overrides),
          home: DesktopSettingsShell(initialCategory: category),
        );
        await expectLater(
          find.byType(DesktopSettingsShell),
          matchesGoldenFile(
            'goldens/desktop_settings_${category.name}_${brightness.name}.png',
          ),
        );
      });
    }

    testWidgets('${brightness.name} phone RTL settings golden', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: _baseOverrides(overrides),
        home: const Directionality(
          textDirection: TextDirection.rtl,
          child: SettingsScreen(),
        ),
      );
      await expectLater(
        find.byType(SettingsScreen),
        matchesGoldenFile(
          'goldens/settings_hub_rtl_phone_${brightness.name}.png',
        ),
      );
    });

    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('${brightness.name} ${formFactor.name} settings golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides(
          subscriptionStatus: SubscriptionStatus.free(
            verification: EntitlementVerification.serverBilling,
          ),
          effectivePro: false,
        );
        addTearDown(db.close);

        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: _baseOverrides(overrides),
          home: formFactor.isDesktop
              ? const DesktopSettingsShell(
                  initialCategory: SettingsCategory.chat,
                )
              : const SettingsScreen(),
        );

        final root = formFactor.isDesktop
            ? find.byType(DesktopSettingsShell)
            : find.byType(SettingsScreen);
        expect(root, findsOneWidget);
        expect(find.text('Assistant'), findsWidgets);
        await expectLater(
          root,
          matchesGoldenFile(
            'goldens/settings_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}

List<Override> _baseOverrides(List<Override> overrides) {
  return [
    ...overrides,
    ...streamOverrides(settled: true),
    isSyncAuthenticatedProvider.overrideWithValue(true),
    syncUnlockStateProvider.overrideWithValue(
      const SyncUnlockState.setupRequired(),
    ),
    userDevicesProvider.overrideWithValue(
      const AsyncData([
        DeviceInfo(id: '1', deviceId: 'phone', platform: 'android'),
        DeviceInfo(id: '2', deviceId: 'desktop', platform: 'windows'),
        DeviceInfo(id: '3', deviceId: 'laptop', platform: 'linux'),
      ]),
    ),
    userDisplayNameProvider.overrideWithValue(const AsyncData('Marko')),
    appVersionProvider.overrideWith((_) => Future.value('1.5.45+429')),
    autoUpdateCheckProvider.overrideWith((_) => Future.value()),
    debugProHonoredProvider.overrideWithValue(false),
  ];
}
