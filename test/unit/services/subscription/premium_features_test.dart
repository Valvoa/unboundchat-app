// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../../../helpers/deployment_fixtures.dart';

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  const nowFree = [
    PremiumFeature.webSearch,
    PremiumFeature.googleDriveBackup,
    PremiumFeature.localBackup,
    PremiumFeature.appLock,
    PremiumFeature.zeroDataRetention,
    PremiumFeature.customSystemPrompts,
  ];

  for (final decision in EntitlementDecision.values) {
    for (final feature in nowFree) {
      test('${feature.name} is free with ${decision.name} Pro access', () {
        final container = ProviderContainer(
          overrides: [
            entitlementAccessProvider.overrideWithValue(
              EntitlementAccessState(pro: decision, sync: decision),
            ),
          ],
        );
        addTearDown(container.dispose);
        expect(feature.isFree, isTrue);
        expect(container.read(featureUnlockedProvider(feature)), isTrue);
      });
    }
    test('cloud sync follows ${decision.name} paid access', () {
      final container = ProviderContainer(
        overrides: [
          entitlementAccessProvider.overrideWithValue(
            EntitlementAccessState(pro: decision, sync: decision),
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(PremiumFeature.cloudSync.isPaid, isTrue);
      expect(
        container.read(featureUnlockedProvider(PremiumFeature.cloudSync)),
        decision == EntitlementDecision.granted,
      );
    });
  }

  for (final paid in [false, true]) {
    test(
      '${paid ? 'existing Pro' : 'free'} account gets the correct features',
      () {
        AppConfig.debugApplePureByokOverride = false;
        addTearDown(() => AppConfig.debugApplePureByokOverride = null);
        final container = ProviderContainer(
          overrides: [
            subscriptionStatusProvider.overrideWithValue(
              AsyncData(
                paid
                    ? SubscriptionStatus(
                        isPro: true,
                        planId: 'pro_yearly',
                        status: SubscriptionPlanStatus.active,
                        expiresAt: DateTime.utc(2027),
                        verification: EntitlementVerification.serverBilling,
                      )
                    : SubscriptionStatus.free(
                        verification: EntitlementVerification.serverBilling,
                      ),
              ),
            ),
            entitlementClockProvider.overrideWithValue(
              DateTime.utc(2026, 10, 23),
            ),
            debugProHonoredProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);
        expect(container.read(effectiveProProvider), paid);
        for (final feature in nowFree) {
          expect(container.read(featureUnlockedProvider(feature)), isTrue);
        }
        expect(
          container.read(featureUnlockedProvider(PremiumFeature.cloudSync)),
          paid,
        );
      },
    );
  }

  test('Pro benefit lists contain cloud sync and server alerts', () {
    expect(PremiumFeatureList.paidFeatures, [
      PremiumFeature.cloudSync,
      PremiumFeature.serverAlerts,
    ]);
  });
}
