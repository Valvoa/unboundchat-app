// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../_harness/scenario_harness.dart';

class _MockSharedSubscriptionController extends Mock
    implements SharedSubscriptionController {}

const _monthlyPackage = BillingPackage(
  r'$rc_monthly',
  BillingPeriod.monthly,
  BillingProduct(
    'pro_subscription:monthly-plan',
    'Monthly Pro',
    'Monthly Pro',
    12,
    r'$12.00',
    'USD',
    subscriptionPeriod: 'P1M',
    hasIntroductoryPrice: true,
  ),
);

const _yearlyPackage = BillingPackage(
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
    hasIntroductoryPrice: true,
  ),
);

void main() {
  late _MockSharedSubscriptionController controller;

  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
    PlatformUI.debugIsDesktopOverride = false;
    controller = _MockSharedSubscriptionController();
    when(() => controller.isSignedIn).thenReturn(true);
  });

  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  List<Override> overrides({
    BillingPackage? monthly = _monthlyPackage,
    BillingPackage? yearly = _yearlyPackage,
  }) {
    return [
      hasAnyApiKeyProvider.overrideWith((_) async => true),
      sharedSubscriptionControllerProvider.overrideWithValue(controller),
      sharedMonthlyPackageProvider.overrideWith((_) async => monthly),
      sharedYearlyPackageProvider.overrideWith((_) async => yearly),
      sharedTrialAvailableProvider.overrideWithValue(true),
      sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
      sharedSubscriptionLinkedProvider.overrideWithValue(true),
    ];
  }

  testWidgets('Start Free Trial purchases the selected RevenueCat package', (
    tester,
  ) async {
    when(() => controller.purchase(_yearlyPackage)).thenAnswer(
      (_) async =>
          SharedSubscriptionActionResult.fromService(const PurchaseCancelled()),
    );

    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: overrides(),
    );
    // Let the async package providers resolve so the trial CTA renders
    // (pumpAndSettle would hang on the sheet's looping animations).
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    await tester.ensureVisible(find.text('Start 30-Day Free Trial'));
    await tester.tap(find.text('Start 30-Day Free Trial'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    verify(() => controller.purchase(_yearlyPackage)).called(1);
    expect(tester.takeException(), isNull);
    await drainAnimations(tester);
  });

  testWidgets('Start Free Trial is hidden without the selected package', (
    tester,
  ) async {
    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: overrides(yearly: null),
    );

    expect(find.text('Start 30-Day Free Trial'), findsNothing);
    verifyNever(() => controller.purchase(_monthlyPackage));
    verifyNever(() => controller.purchase(_yearlyPackage));
    expect(tester.takeException(), isNull);
    await drainAnimations(tester);
  });
}
