// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
  });
  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets('granted Pro ${brightness.name} ${formFactor.name} golden', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          home: const SubscriptionScreen(),
          overrides: [
            currentUserProvider.overrideWithValue(
              const User(
                id: 'grant-user',
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                createdAt: '2026-10-12T00:00:00Z',
              ),
            ),

            subscriptionStatusProvider.overrideWithValue(
              AsyncData(
                SubscriptionStatus(
                  isPro: true,
                  planId: 'promo',
                  status: SubscriptionPlanStatus.active,
                  hasPromoAccess: true,
                  promoAccessReason: 'manual_grant',
                  promoAccessExpiresAt: DateTime.utc(2030, 10, 12),
                ),
              ),
            ),
            entitlementAccessProvider.overrideWithValue(
              const EntitlementAccessState(
                pro: EntitlementDecision.granted,
                sync: EntitlementDecision.granted,
              ),
            ),
            subscriptionLinkedProvider.overrideWithValue(true),
          ],
        );
        expect(find.text('Granted by UnboundChat'), findsOneWidget);
        expect(find.text('Expires'), findsOneWidget);
        expect(find.text('Renews'), findsNothing);
        expect(tester.takeException(), isNull);
        await expectLater(
          find.byType(SubscriptionScreen),
          matchesGoldenFile(
            'goldens/subscription_grant_${brightness.name}_${formFactor.name}.png',
          ),
        );
        await tester.scrollUntilVisible(find.text('Manage Subscription'), 300);
        await tester.tap(find.text('Manage Subscription'));
        await tester.pump(const Duration(milliseconds: 300));
        await expectLater(
          find.byType(MaterialApp),
          matchesGoldenFile(
            'goldens/subscription_grant_actions_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
