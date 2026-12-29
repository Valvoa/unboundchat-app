// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../scenarios/_harness/scenario_harness.dart';

class _MockSharedSubscriptionController extends Mock
    implements SharedSubscriptionController {}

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
  ),
);

void main() {
  final l10n = AppLocalizationsEn();
  late _MockSharedSubscriptionController controller;

  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
    controller = _MockSharedSubscriptionController();
    when(() => controller.isSignedIn).thenReturn(true);
  });

  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });

  List<Override> overrides({required bool trialAvailable}) {
    return [
      hasAnyApiKeyProvider.overrideWith((_) async => true),
      sharedSubscriptionControllerProvider.overrideWithValue(controller),
      sharedMonthlyPackageProvider.overrideWith((_) async => null),
      sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
      sharedTrialAvailableProvider.overrideWithValue(trialAvailable),
      sharedSubscriptionHasUsedTrialProvider.overrideWithValue(!trialAvailable),
      sharedSubscriptionLinkedProvider.overrideWithValue(true),
    ];
  }

  Future<void> pumpAsyncWork(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  for (final empty in [false, true]) {
    testWidgets('store restore shows honest feedback (empty: $empty)', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      when(() => controller.restorePurchases()).thenAnswer(
        (_) async => SharedSubscriptionActionResult.fromService(
          empty
              ? const PurchaseFailure.nothingToRestore()
              : const PurchaseFailure('store unavailable'),
        ),
      );
      await pumpScreen(
        tester,
        child: const Scaffold(body: UpgradePromptSheet()),
        overrides: overrides(trialAvailable: false),
      );
      await pumpAsyncWork(tester);
      await tester.tap(find.text(l10n.restorePurchases));
      await pumpAsyncWork(tester);
      expect(
        find.text(l10n.noPurchasesToRestore),
        empty ? findsOneWidget : findsNothing,
      );
      expect(
        find.text(l10n.failedToLoadSubscription),
        empty ? findsNothing : findsOneWidget,
      );
      expect(find.text(l10n.purchasesRestored), findsNothing);
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    });
  }

  testWidgets(
    'purchase exception clears the CTA spinner and shows localized failure',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      final purchase = Completer<SharedSubscriptionActionResult>();
      when(
        () => controller.purchase(_yearlyPackage),
      ).thenAnswer((_) => purchase.future);

      await pumpScreen(
        tester,
        child: const Scaffold(body: UpgradePromptSheet()),
        overrides: overrides(trialAvailable: false),
      );
      await pumpAsyncWork(tester);

      final ctaText = l10n.subscribeYearly(
        _yearlyPackage.storeProduct.priceString,
      );
      await tester.tap(find.text(ctaText));
      await tester.pump();
      expect(
        tester.widget<CtaButton>(find.byType(CtaButton).first).busy,
        isTrue,
      );

      purchase.completeError(
        StateError('store billing unavailable'),
        StackTrace.current,
      );
      await pumpAsyncWork(tester);

      expect(find.text(l10n.unknownError), findsOneWidget);
      expect(
        tester.widget<CtaButton>(find.byType(CtaButton).first).busy,
        isFalse,
      );
      expect(find.text(ctaText), findsOneWidget);
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    },
  );

  testWidgets('desktop restore with no purchases shows the empty message', (
    tester,
  ) async {
    final emittedLines = <String>[];
    AppLogger.instance.installSessionSink(emittedLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    PlatformUI.debugIsDesktopOverride = true;
    when(() => controller.currentUserId).thenReturn('user-1');
    when(
      () => controller.checkDesktopEntitlement('user-1'),
    ).thenAnswer((_) async => SharedDesktopRestoreResult.empty);
    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: overrides(trialAvailable: false),
    );
    await pumpAsyncWork(tester);
    await tester.tap(find.text(l10n.restorePurchases));
    await pumpAsyncWork(tester);
    expect(find.text(l10n.noPurchasesToRestore), findsOneWidget);
    expect(find.text(l10n.failedToLoadPricing), findsNothing);
    expect(find.text(l10n.purchasesRestored), findsNothing);
    expect(
      emittedLines.where(
        (line) =>
            line.contains('event=${LogEvents.subscriptionRestoreFailed.id}'),
      ),
      isEmpty,
    );
    expect(tester.takeException(), isNull);
    await drainAnimations(tester);
  });

  for (final throws in [false, true]) {
    testWidgets(
      'desktop restore keeps lookup failure unknown (throws: $throws)',
      (tester) async {
        final emittedLines = <String>[];
        AppLogger.instance.installSessionSink(emittedLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        PlatformUI.debugIsDesktopOverride = true;
        when(() => controller.currentUserId).thenReturn('user-1');
        when(() => controller.checkDesktopEntitlement('user-1')).thenAnswer((
          _,
        ) async {
          if (throws) throw StateError('lookup unavailable');
          return SharedDesktopRestoreResult.unavailable;
        });
        await pumpScreen(
          tester,
          child: const Scaffold(body: UpgradePromptSheet()),
          overrides: overrides(trialAvailable: false),
        );
        await pumpAsyncWork(tester);
        await tester.tap(find.text(l10n.restorePurchases));
        await pumpAsyncWork(tester);
        expect(find.text(l10n.failedToLoadSubscription), findsOneWidget);
        expect(find.text(l10n.noPurchasesToRestore), findsNothing);
        expect(find.text(l10n.purchasesRestored), findsNothing);
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(
          emittedLines.where(
            (line) => line.contains(
              'event=${LogEvents.subscriptionRestoreFailed.id}',
            ),
          ),
          hasLength(1),
        );
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
      },
    );
  }

  testWidgets('desktop poll miss shows purchase-not-detected guidance', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    when(() => controller.currentUserId).thenReturn('user-1');
    when(() => controller.currentUserEmail).thenReturn(null);
    when(
      () => controller.openDesktopCheckout('user-1', email: null),
    ).thenAnswer((_) async => true);
    when(
      () => controller.pollForDesktopPurchase('user-1'),
    ).thenAnswer((_) async => false);

    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: overrides(trialAvailable: false),
    );
    await pumpAsyncWork(tester);

    await tester.tap(find.text(l10n.subscribeYearlyDesktop));
    await pumpAsyncWork(tester);

    expect(find.text(l10n.purchaseNotDetectedYet), findsOneWidget);
    expect(find.text(l10n.waitingForPurchase), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(tester.takeException(), isNull);
    await drainAnimations(tester);
  });
}
