// SPDX-License-Identifier: MIT
/// The desktop paywall must never invent a price.
///
/// When the RevenueCat Web Billing offerings read fails (offline, outage,
/// unconfigured key) the hero shows `l10n.priceUnavailable` and the CTA stays
/// live — checkout shows the authoritative amount. When the read succeeds the
/// hero shows the store's own currency, not a hard-coded dollar sign.
///
/// On mobile, a failed store offerings read must not leave checkout stuck on
/// the store link: the next opening of the sheet loads the packages once more.
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../helpers/deployment_fixtures.dart';
import '../../helpers/fake_billing_port.dart';
import '../../scenarios/_harness/scenario_harness.dart';

class _MockSharedSubscriptionController extends Mock
    implements SharedSubscriptionController {}

const _monthly = BillingPackage(
  r'$rc_monthly',
  BillingPeriod.monthly,
  BillingProduct(
    'pro_subscription:monthly-plan',
    'Monthly Pro',
    'Monthly Pro',
    10,
    r'$10.00',
    'USD',
    subscriptionPeriod: 'P1M',
  ),
);

const _yearly = BillingPackage(
  r'$rc_annual',
  BillingPeriod.annual,
  BillingProduct(
    'pro_subscription:yearly-plan',
    'Yearly Pro',
    'Yearly Pro',
    96,
    r'$96.00',
    'USD',
    subscriptionPeriod: 'P1Y',
  ),
);

void main() {
  final l10n = AppLocalizationsEn();
  late _MockSharedSubscriptionController controller;

  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
    PlatformUI.debugIsDesktopOverride = true;
    controller = _MockSharedSubscriptionController();
    when(() => controller.isSignedIn).thenReturn(true);
  });

  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  List<Override> overrides(DesktopPlanPrices prices) {
    return [
      hasAnyApiKeyProvider.overrideWith((_) async => true),
      sharedSubscriptionControllerProvider.overrideWithValue(controller),
      sharedMonthlyPackageProvider.overrideWith((_) async => null),
      sharedYearlyPackageProvider.overrideWith((_) async => null),
      sharedTrialAvailableProvider.overrideWithValue(false),
      sharedSubscriptionHasUsedTrialProvider.overrideWithValue(true),
      sharedSubscriptionLinkedProvider.overrideWithValue(true),
      desktopPlanPricesProvider.overrideWith((_) async => prices),
    ];
  }

  Future<void> pumpAsyncWork(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  testWidgets('unavailable prices render the neutral copy, not a number', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: overrides(const DesktopPlanPrices.unavailable()),
    );
    await pumpAsyncWork(tester);

    expect(find.text(l10n.priceUnavailable), findsOneWidget);
    // The CTA survives a missing price.
    expect(find.text(l10n.subscribeYearlyDesktop), findsOneWidget);
    expect(find.textContaining(RegExp(r'[$€£]\s?\d')), findsNothing);
    expect(tester.takeException(), isNull);
    await drainAnimations(tester);
  });

  testWidgets('a euro quote renders a euro amount, never a dollar sign', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: overrides(
        const DesktopPlanPrices(
          yearly: DesktopPlanPrice(
            planId: 'pro_yearly',
            amount: 95.88,
            currencyCode: 'EUR',
          ),
        ),
      ),
    );
    await pumpAsyncWork(tester);

    expect(find.text(l10n.priceUnavailable), findsNothing);
    expect(find.textContaining('€'), findsWidgets);
    expect(find.textContaining(r'$'), findsNothing);
    expect(tester.takeException(), isNull);
    await drainAnimations(tester);
  });

  group('mobile packages after an empty offerings read', () {
    late FakeBillingPort port;
    late SupabaseClient client;
    late RevenueCatService service;
    late ValueNotifier<bool> sheetOpen;

    setUp(() {
      PlatformUI.debugIsDesktopOverride = false;
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
      // The empty answer getOfferings() gives after any store failure.
      port = FakeBillingPort()..offering = [];
      client = SupabaseClient('https://example.invalid', 'synthetic');
      service = RevenueCatService(client, billing: port);
      sheetOpen = ValueNotifier(true);
    });

    tearDown(() async {
      sheetOpen.dispose();
      service.dispose();
      await client.dispose();
      BackendBuildProfile.debugSelectedOverride = null;
    });

    int packagesCalls() => port.calls.where((c) => c == 'packages').length;

    // One provider scope for every opening, so the cached result is the
    // app's real cache.
    Future<void> pumpHost(WidgetTester tester) async {
      await pumpScreen(
        tester,
        child: Scaffold(
          body: ValueListenableBuilder<bool>(
            valueListenable: sheetOpen,
            builder: (_, open, _) =>
                open ? const UpgradePromptSheet() : const SizedBox.shrink(),
          ),
        ),
        overrides: [revenueCatServiceProvider.overrideWithValue(service)],
      );
      await pumpAsyncWork(tester);
    }

    Future<void> setSheetOpen(WidgetTester tester, bool open) async {
      sheetOpen.value = open;
      await pumpAsyncWork(tester);
    }

    testWidgets(
      'reopening loads the packages once more and shows the store price',
      (tester) async {
        await pumpHost(tester);
        expect(find.text(l10n.viewPlansOnStore), findsOneWidget);
        // The first opening only makes the initial monthly and yearly loads.
        expect(packagesCalls(), 2);

        await setSheetOpen(tester, false);
        port.offering = [_monthly, _yearly];
        await setSheetOpen(tester, true);

        expect(find.text(l10n.subscribeYearly(r'$96.00')), findsOneWidget);
        expect(find.text(l10n.viewPlansOnStore), findsNothing);
        expect(packagesCalls(), 4);
        await pumpAsyncWork(tester);
        expect(packagesCalls(), 4);

        // Prices present: a further opening loads nothing.
        await setSheetOpen(tester, false);
        await setSheetOpen(tester, true);
        expect(find.text(l10n.subscribeYearly(r'$96.00')), findsOneWidget);
        expect(packagesCalls(), 4);
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );

    testWidgets(
      'a reload that is empty again is not retried in the same opening',
      (tester) async {
        await pumpHost(tester);
        expect(packagesCalls(), 2);

        await setSheetOpen(tester, false);
        await setSheetOpen(tester, true);

        expect(find.text(l10n.viewPlansOnStore), findsOneWidget);
        expect(packagesCalls(), 4);
        await pumpAsyncWork(tester);
        await pumpAsyncWork(tester);
        expect(packagesCalls(), 4);
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
      },
      variant: const TargetPlatformVariant({TargetPlatform.android}),
    );
  });
}
