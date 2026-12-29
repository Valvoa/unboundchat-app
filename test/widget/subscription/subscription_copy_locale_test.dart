// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/subscription/data/providers/server_alert_providers.dart';
import 'package:unboundchat/features/subscription/presentation/widgets/upgrade_prompt_sections.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
  });

  tearDown(() => AppConfig.debugApplePureByokOverride = null);

  for (final proOnly in [false, true]) {
    testWidgets('comparison alerts follow Cloud launch: proOnly=$proOnly', (
      tester,
    ) async {
      final l10n = lookupAppLocalizations(const Locale('en'));
      await tester.pumpWidget(
        createTestApp(
          overrides: [cloudPlansLiveProvider.overrideWithValue(false)],
          child: Scaffold(body: PlanComparisonTable(proOnly: proOnly)),
        ),
      );
      final container = ProviderScope.containerOf(
        tester.element(find.byType(PlanComparisonTable)),
      );
      void expectRows({required bool live}) {
        expect(
          find.text(l10n.planRowAlerts),
          live ? findsOneWidget : findsNothing,
        );
        for (final label in [
          l10n.planRowHistory,
          l10n.planRowStorage,
          l10n.planRowDevices,
          l10n.planRowServers,
          PremiumFeature.cloudSync.displayName,
        ]) {
          expect(find.text(label), findsOneWidget);
        }
        expect(
          find.text(l10n.planDays(7)),
          proOnly ? findsNothing : findsOneWidget,
        );
        expect(find.text(l10n.planYears(1)), findsOneWidget);
        expect(find.text(l10n.planGigabytes('50')), findsOneWidget);
        expect(find.text('10'), findsOneWidget);
        expect(find.text('5'), findsOneWidget);
      }

      expectRows(live: false);
      container.updateOverrides([
        cloudPlansLiveProvider.overrideWithValue(true),
      ]);
      await tester.pump();
      expectRows(live: true);
      container.updateOverrides([
        cloudPlansLiveProvider.overrideWithValue(false),
      ]);
      await tester.pump();
      expectRows(live: false);
    });
  }

  testWidgets('subscription top bar controls have localized labels', (
    tester,
  ) async {
    final l10n = lookupAppLocalizations(const Locale('de'));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [
          subscriptionStatusProvider.overrideWith(
            (_) => Stream.value(
              SubscriptionStatus.free(
                verification: EntitlementVerification.serverBilling,
              ),
            ),
          ),
          debugProHonoredProvider.overrideWithValue(false),
          currentUserProvider.overrideWithValue(null),
          monthlyPackageProvider.overrideWith((_) async => null),
          yearlyPackageProvider.overrideWith((_) async => null),
          desktopPlanPricesProvider.overrideWith(
            (_) async => const DesktopPlanPrices.unavailable(),
          ),
        ],
        child: const SubscriptionScreen(),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 50));

    Finder labelled(String label) => find.byWidgetPredicate(
      (w) => w is Interactive && w.semanticLabel == label,
    );
    expect(labelled(l10n.back), findsOneWidget);
    expect(labelled(l10n.close), findsNothing);
    expect(labelled('Back'), findsNothing);
  });
}
