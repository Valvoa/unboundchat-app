// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/upgrade_nudge_banner.dart';

import '../../helpers/test_app.dart';

void main() {
  const czech = Locale('cs');

  setUp(() async {
    await initTestPreferences();
    PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
  });
  tearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);

  Future<void> pumpBanner(WidgetTester tester, PremiumFeature feature) async {
    await tester.pumpWidget(
      createTestApp(
        locale: czech,
        overrides: [
          sharedTrialAvailableProvider.overrideWithValue(false),
          sharedShowNudgeBannerProvider.overrideWithValue(
            const AsyncData(true),
          ),
          sharedHighlightFeatureProvider.overrideWithValue(AsyncData(feature)),
        ],
        child: const Scaffold(body: UpgradeNudgeBanner()),
      ),
    );
    await pumpFrames(tester);
  }

  testWidgets('the banner names the feature in the app language', (
    tester,
  ) async {
    await pumpBanner(tester, PremiumFeature.serverAlerts);

    final translated = lookupAppLocalizations(czech).serverAlertSettingTitle;
    expect(translated, isNot(PremiumFeature.serverAlerts.displayName));
    expect(find.text(translated), findsOneWidget);
    expect(
      find.byWidgetPredicate(
        (widget) =>
            widget is Semantics && widget.properties.label == translated,
      ),
      findsOneWidget,
    );
    expect(find.text(PremiumFeature.serverAlerts.displayName), findsNothing);
  });

  testWidgets('the banner reads the cloud sync name from the translations', (
    tester,
  ) async {
    await pumpBanner(tester, PremiumFeature.cloudSync);

    expect(
      find.text(lookupAppLocalizations(czech).premiumFeatureCloudSync),
      findsOneWidget,
    );
  });
}
