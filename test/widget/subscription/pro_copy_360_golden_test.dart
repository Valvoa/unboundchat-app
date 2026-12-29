// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/account_section.dart';
import 'package:unboundchat/features/subscription/data/providers/device_management_provider.dart';
import 'package:unboundchat/features/subscription/presentation/screens/device_management_screen.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/upgrade_nudge_banner.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

enum _Surface { account, nudge, upsell, devices }

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  for (final locale in [const Locale('en'), const Locale('ru')]) {
    for (final brightness in Brightness.values) {
      for (final surface in _Surface.values) {
        testWidgets(
          'Pro copy 360 ${locale.languageCode} ${brightness.name} ${surface.name}',
          (tester) async {
            tester.view.physicalSize = const Size(360, 780);
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            final (:overrides, :db) = createTestOverrides(
              effectivePro: false,
              subscriptionStatus: SubscriptionStatus.free(
                verification: EntitlementVerification.serverBilling,
              ),
            );
            addTearDown(db.close);
            final home = switch (surface) {
              _Surface.account => const Scaffold(
                body: SingleChildScrollView(child: AccountSection()),
              ),
              _Surface.nudge => const Scaffold(body: UpgradeNudgeBanner()),
              _Surface.upsell => const SubscriptionScreen(),
              _Surface.devices => const DeviceManagementScreen(),
            };
            await pumpDesignGolden(
              tester,
              brightness: brightness,
              formFactor: DesignGoldenFormFactor.mobile,
              locale: locale,
              home: home,
              overrides: [
                ...overrides,
                isSyncAuthenticatedProvider.overrideWithValue(true),
                userDevicesProvider.overrideWithValue(
                  const AsyncData([
                    DeviceInfo(
                      id: 'one',
                      deviceId: 'phone',
                      deviceName: 'Pixel 9 Pro',
                      platform: 'android',
                      isCurrentDevice: true,
                    ),
                  ]),
                ),
                trialAvailableProvider.overrideWithValue(false),
                debugProHonoredProvider.overrideWithValue(false),
                monthlyPackageProvider.overrideWithValue(const AsyncData(null)),
                yearlyPackageProvider.overrideWithValue(const AsyncData(null)),
                desktopPlanPricesProvider.overrideWithValue(
                  const AsyncData(DesktopPlanPrices.unavailable()),
                ),
                sharedTrialAvailableProvider.overrideWithValue(false),
                sharedShowNudgeBannerProvider.overrideWithValue(
                  const AsyncData(true),
                ),
                sharedHighlightFeatureProvider.overrideWithValue(
                  const AsyncData(PremiumFeature.cloudSync),
                ),
              ],
            );
            final l10n = lookupAppLocalizations(locale);
            final expected = switch (surface) {
              _Surface.account || _Surface.nudge => l10n.unlockAllFeatures,
              _Surface.upsell => l10n.proHeroSubtitle,
              _Surface.devices => l10n.proDeviceLimitDescription,
            };
            expect(find.text(expected), findsOneWidget);
            expect(tester.takeException(), isNull);
            await expectLater(
              find.byType(Scaffold).first,
              matchesGoldenFile(
                'goldens/pro_copy_360_${locale.languageCode}_${brightness.name}_${surface.name}.png',
              ),
            );
          },
        );
      }
    }
  }
}
