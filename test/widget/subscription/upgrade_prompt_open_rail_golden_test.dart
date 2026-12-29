// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart' show AsyncData;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/utils/app_overlays.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';

class _Controller extends Mock implements SharedSubscriptionController {}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async => initTestPreferences());

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      testWidgets(
        'upgrade prompt ${brightness.name} ${formFactor.name} golden',
        (tester) async {
          prepareDesignGoldenViewport(tester, formFactor);
          final controller = _Controller();
          when(() => controller.isSignedIn).thenReturn(true);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              hasAnyApiKeyProvider.overrideWithValue(const AsyncData(true)),
              sharedSubscriptionControllerProvider.overrideWithValue(
                controller,
              ),
              sharedMonthlyPackageProvider.overrideWithValue(
                const AsyncData(null),
              ),
              sharedYearlyPackageProvider.overrideWithValue(
                const AsyncData(null),
              ),
              sharedTrialAvailableProvider.overrideWithValue(false),
              sharedSubscriptionHasUsedTrialProvider.overrideWithValue(true),
              sharedSubscriptionLinkedProvider.overrideWithValue(true),
              desktopPlanPricesProvider.overrideWithValue(
                const AsyncData(
                  DesktopPlanPrices(
                    yearly: DesktopPlanPrice(
                      planId: 'pro_yearly',
                      amount: 39.99,
                      currencyCode: 'EUR',
                    ),
                  ),
                ),
              ),
            ],
            home: const Scaffold(body: SizedBox.expand()),
          );
          unawaited(
            showAppSheet<bool>(
              context: tester.element(find.byType(Scaffold)),
              showGrabHandle: false,
              isScrollControlled: true,
              builder: (_) =>
                  const UpgradePromptSheet(feature: PremiumFeature.cloudSync),
            ),
          );
          await tester.pumpAndSettle();
          expect(find.text(PremiumFeature.cloudSync.displayName), findsWidgets);
          for (final feature in PremiumFeatureList.freeFeatures) {
            expect(find.text(feature.displayName), findsNothing);
          }
          expect(
            find.text('Pro is the cloud service. AI models are not included.'),
            findsOneWidget,
          );
          await expectLater(
            find.byType(Overlay).first,
            matchesGoldenFile(
              'goldens/upgrade_prompt_${brightness.name}_${formFactor.name}.png',
            ),
          );
        },
      );
    }
  }
}
