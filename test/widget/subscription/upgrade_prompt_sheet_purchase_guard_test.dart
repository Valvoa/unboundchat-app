// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/subscription/presentation/widgets/subscription_api_key_required_sheet.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/account_checkout_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/upgrade_gate.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../../scenarios/_harness/scenario_harness.dart';
import 'account_gate_fixture.dart' show overrideGateResumingAction;

class _MockController extends Mock implements SharedSubscriptionController {}

const _package = BillingPackage(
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

const _yearlyWithoutIntroOffer = BillingPackage(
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
    hasIntroductoryPrice: false,
  ),
);

const _monthlyWithIntroOffer = BillingPackage(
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
    hasIntroductoryPrice: true,
  ),
);

Future<void> _pumpWork(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

void main() {
  final l10n = AppLocalizationsEn();

  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
  });

  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PaywallCopy.debugShowPaidFeatureRemindersOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
    AppLogger.instance.clearSessionSink();
  });

  testWidgets('mobile trial CTA follows the selected plan introductory offer', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(430, 932));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    PlatformUI.debugIsDesktopOverride = false;
    final controller = _MockController();
    when(() => controller.isSignedIn).thenReturn(true);

    await pumpScreen(
      tester,
      child: const Scaffold(body: UpgradePromptSheet()),
      overrides: [
        hasAnyApiKeyProvider.overrideWith((_) async => true),
        sharedSubscriptionControllerProvider.overrideWithValue(controller),
        sharedMonthlyPackageProvider.overrideWith(
          (_) async => _monthlyWithIntroOffer,
        ),
        sharedYearlyPackageProvider.overrideWith(
          (_) async => _yearlyWithoutIntroOffer,
        ),
        sharedTrialAvailableProvider.overrideWithValue(true),
        sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
        sharedSubscriptionLinkedProvider.overrideWithValue(true),
      ],
    );
    await _pumpWork(tester);

    final trial = find.text(l10n.startFreeTrial);
    final subscribeYearly = find.text(
      l10n.subscribeYearly(_yearlyWithoutIntroOffer.storeProduct.priceString),
    );
    expect(trial, findsNothing);
    expect(subscribeYearly, findsOneWidget);

    await tester.tap(find.text(l10n.monthly));
    await tester.pump();
    expect(trial, findsOneWidget);
    expect(subscribeYearly, findsNothing);

    await tester.tap(find.text(l10n.yearly));
    await tester.pump();
    expect(trial, findsNothing);
    expect(subscribeYearly, findsOneWidget);
    await drainAnimations(tester);
  });

  for (final mode in ['trial', 'direct', 'desktop']) {
    testWidgets('$mode reaches billing without a model API key', (
      tester,
    ) async {
      final desktop = mode == 'desktop';
      final trial = mode == 'trial';
      PlatformUI.debugIsDesktopOverride = desktop;
      final controller = _MockController();
      when(() => controller.isSignedIn).thenReturn(true);
      when(() => controller.currentUserId).thenReturn('test-account');
      when(() => controller.currentUserEmail).thenReturn(null);
      when(() => controller.purchase(_package)).thenAnswer(
        (_) async => SharedSubscriptionActionResult.fromService(
          const PurchaseCancelled(),
        ),
      );
      when(
        () => controller.openDesktopCheckout('test-account', email: null),
      ).thenAnswer((_) async => true);
      when(
        () => controller.pollForDesktopPurchase('test-account'),
      ).thenAnswer((_) async => false);

      await pumpScreen(
        tester,
        child: const Scaffold(body: UpgradePromptSheet()),
        overrides: [
          hasAnyApiKeyProvider.overrideWith((_) async => false),
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) async => _package),
          sharedTrialAvailableProvider.overrideWithValue(trial),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(!trial),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
          desktopPlanPricesProvider.overrideWith(
            (_) async => const DesktopPlanPrices.unavailable(),
          ),
        ],
      );
      await _pumpWork(tester);

      await tester.tap(
        find.text(
          desktop
              ? l10n.subscribeYearlyDesktop
              : trial
              ? l10n.startFreeTrial
              : l10n.subscribeYearly(_package.storeProduct.priceString),
        ),
      );
      await _pumpWork(tester);

      expect(find.byType(SubscriptionApiKeyRequiredSheet), findsNothing);
      if (desktop) {
        verify(
          () => controller.openDesktopCheckout('test-account', email: null),
        ).called(1);
      } else {
        verify(() => controller.purchase(_package)).called(1);
      }
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    });
  }

  for (final mode in ['trial', 'direct', 'desktop']) {
    testWidgets('$mode admits one checkout until cancellation, then retries', (
      tester,
    ) async {
      final desktop = mode == 'desktop';
      final trial = mode == 'trial';
      PlatformUI.debugIsDesktopOverride = desktop;
      final controller = _MockController();
      final purchase = Completer<SharedSubscriptionActionResult>();
      final poll = Completer<bool>();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      when(() => controller.isSignedIn).thenReturn(true);
      when(() => controller.currentUserId).thenReturn('test-account');
      when(() => controller.currentUserEmail).thenReturn(null);
      when(
        () => controller.purchase(_package),
      ).thenAnswer((_) => purchase.future);
      when(
        () => controller.openDesktopCheckout('test-account', email: null),
      ).thenAnswer((_) async => true);
      when(
        () => controller.pollForDesktopPurchase('test-account'),
      ).thenAnswer((_) => poll.future);

      await pumpScreen(
        tester,
        child: const Scaffold(body: UpgradePromptSheet()),
        overrides: [
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) async => _package),
          sharedTrialAvailableProvider.overrideWithValue(trial),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(!trial),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
          desktopPlanPricesProvider.overrideWith(
            (_) async => const DesktopPlanPrices.unavailable(),
          ),
        ],
      );
      await _pumpWork(tester);
      final label = desktop
          ? l10n.subscribeYearlyDesktop
          : trial
          ? l10n.startFreeTrial
          : l10n.subscribeYearly(_package.storeProduct.priceString);
      final action = find.text(label);

      await tester.tap(action);
      await tester.tap(action);
      if (trial) {
        // Both mobile purchase entry points must share the same reservation.
        await tester.tap(
          find.text(l10n.subscribeYearly(_package.storeProduct.priceString)),
        );
      }
      await _pumpWork(tester);
      if (desktop) {
        verify(
          () => controller.openDesktopCheckout('test-account', email: null),
        ).called(1);
        verify(
          () => controller.pollForDesktopPurchase('test-account'),
        ).called(1);
      } else {
        verify(() => controller.purchase(_package)).called(1);
        // A store confirmation may remain open longer than network budgets.
        await tester.pump(const Duration(minutes: 2));
        expect(
          tester.widget<CtaButton>(find.byType(CtaButton).first).busy,
          isTrue,
        );
      }
      expect(
        lines.where(
          (line) =>
              line.contains(
                'event=${LogEvents.subscriptionPurchaseCancelled.id}',
              ) &&
              line.contains('reason=action_in_progress'),
        ),
        hasLength(trial ? 2 : 1),
      );

      purchase.complete(
        SharedSubscriptionActionResult.fromService(const PurchaseCancelled()),
      );
      poll.complete(false);
      await _pumpWork(tester);
      await tester.tap(action);
      await _pumpWork(tester);
      if (desktop) {
        verify(
          () => controller.openDesktopCheckout('test-account', email: null),
        ).called(1);
        verify(
          () => controller.pollForDesktopPurchase('test-account'),
        ).called(1);
      } else {
        verify(() => controller.purchase(_package)).called(1);
      }
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    });
  }

  // Trial and desktop resumes dispatch in the turn that claims them, so only
  // the account gate still waits (on the package lookup) between the two.
  testWidgets(
    'a claimed gate resume starts no billing when the owner changes during '
    'the wait before dispatch',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      final controller = _MockController();
      final packageLookup = Completer<BillingPackage?>();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      registerFallbackValue(_package);
      when(() => controller.isSignedIn).thenReturn(true);
      when(() => controller.currentUserId).thenReturn('test-account');
      when(() => controller.currentUserEmail).thenReturn(null);
      when(() => controller.purchase(any())).thenAnswer(
        (_) async => SharedSubscriptionActionResult.fromService(
          const PurchaseCancelled(),
        ),
      );
      when(
        () => controller.openDesktopCheckout(any(), email: any(named: 'email')),
      ).thenAnswer((_) async => false);
      final action = PendingIdentityAction(
        kind: PendingIdentityActionKind.purchase,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: DateTime.utc(2026),
        packageIdentifier: 'yearly',
        accountGate: true,
        accountGateFromUpgrade: true,
      );

      await pumpScreen(
        tester,
        child: Scaffold(body: UpgradePromptSheet(resumeAction: action)),
        overrides: [
          accountCheckoutPreparationProvider.overrideWithValue(
            () async => false,
          ),
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          sharedSubscriptionPackagesProvider.overrideWith(
            (_) async => [_package],
          ),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) => packageLookup.future),
          sharedTrialAvailableProvider.overrideWithValue(true),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
          desktopPlanPricesProvider.overrideWith(
            (_) async => const DesktopPlanPrices.unavailable(),
          ),
          overrideGateResumingAction(action: action),
        ],
      );
      await _pumpWork(tester);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(Scaffold)),
      );
      // Claimed: the gate (past its post-preparation owner check) now waits
      // on the package lookup.
      expect(container.read(resumingIdentityActionProvider), isNull);
      expect(lines, contains(contains('result=continued_to_checkout')));

      when(() => controller.currentUserId).thenReturn('other-account');
      packageLookup.complete(_package);
      await _pumpWork(tester);

      verifyNever(() => controller.purchase(any()));
      verifyNever(
        () => controller.openDesktopCheckout(any(), email: any(named: 'email')),
      );
      expect(
        lines.where(
          (line) =>
              line.contains(
                'event=${LogEvents.subscriptionAccountGateObserved.id}',
              ) &&
              line.contains('result=identity_mismatch'),
        ),
        hasLength(1),
      );
      expect(tester.takeException(), isNull);
      await drainAnimations(tester);
    },
  );

  for (final (name, kind, replace) in [
    ('trial replacement', PendingIdentityActionKind.startTrial, true),
    ('trial clear', PendingIdentityActionKind.startTrial, false),
    (
      'desktop purchase clear',
      PendingIdentityActionKind.desktopPurchase,
      false,
    ),
  ]) {
    testWidgets(
      '$name reports one superseded drop and starts no billing work',
      (tester) async {
        final trial = kind == PendingIdentityActionKind.startTrial;
        PlatformUI.debugIsDesktopOverride = !trial;
        final controller = _MockController();
        final billingCalls = <String>[];
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        registerFallbackValue(_package);
        when(() => controller.isSignedIn).thenReturn(true);
        when(() => controller.currentUserId).thenReturn('test-account');
        when(() => controller.currentUserEmail).thenReturn(null);
        when(() => controller.purchase(any())).thenAnswer((invocation) async {
          final package =
              invocation.positionalArguments.single as BillingPackage;
          billingCalls.add('purchase or trial: ${package.identifier}');
          return SharedSubscriptionActionResult.fromService(
            const PurchaseCancelled(),
          );
        });
        when(() => controller.restorePurchases()).thenAnswer((_) async {
          billingCalls.add('store restore');
          return SharedSubscriptionActionResult.fromService(
            const PurchaseFailure.nothingToRestore(),
          );
        });
        when(() => controller.checkDesktopEntitlement(any())).thenAnswer((
          _,
        ) async {
          billingCalls.add('desktop restore');
          return SharedDesktopRestoreResult.empty;
        });
        when(() => controller.linkCurrentRevenueCatAccount()).thenAnswer((
          _,
        ) async {
          billingCalls.add('link');
          return false;
        });
        when(
          () =>
              controller.openDesktopCheckout(any(), email: any(named: 'email')),
        ).thenAnswer((_) async {
          billingCalls.add('desktop checkout');
          return false;
        });
        when(() => controller.pollForDesktopPurchase(any())).thenAnswer((
          _,
        ) async {
          billingCalls.add('desktop checkout poll');
          return false;
        });

        final packages = Completer<List<BillingPackage>>();
        var lookups = 0;
        final showSheet = ValueNotifier(false);
        addTearDown(showSheet.dispose);
        final now = DateTime.utc(2026);
        final first = PendingIdentityAction(
          kind: kind,
          requestedFromIdentity: const LocalDataIdentity.guest(),
          requestedAt: now.subtract(const Duration(seconds: 1)),
          packageIdentifier: _package.identifier,
        );
        await pumpScreen(
          tester,
          child: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: showSheet,
              builder: (_, visible, _) => visible
                  ? UpgradePromptSheet(resumeAction: first)
                  : const SizedBox.shrink(),
            ),
          ),
          overrides: [
            hasAnyApiKeyProvider.overrideWith((_) async => true),
            sharedSubscriptionControllerProvider.overrideWithValue(controller),
            sharedSubscriptionPackagesProvider.overrideWith((_) {
              lookups++;
              return packages.future;
            }),
            sharedMonthlyPackageProvider.overrideWith((_) async => null),
            sharedYearlyPackageProvider.overrideWith((_) async => _package),
            sharedTrialAvailableProvider.overrideWithValue(true),
            sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
            sharedSubscriptionLinkedProvider.overrideWithValue(true),
            desktopPlanPricesProvider.overrideWith(
              (_) async => const DesktopPlanPrices.unavailable(),
            ),
            if (!trial)
              // Desktop resume takes synchronously. Clear on entry to the
              // notifier and let the real exact take evaluate the new state.
              overrideGateResumingAction(clearBeforeTake: true),
          ],
        );
        final container = ProviderScope.containerOf(
          tester.element(find.byType(Scaffold)),
        );
        final staging = container.read(resumingIdentityActionProvider.notifier);
        final pending = container.read(pendingIdentityActionProvider.notifier);
        final identity = LocalDataIdentity.authenticated('test-account');
        final replacement = PendingIdentityAction(
          kind: PendingIdentityActionKind.startTrial,
          requestedFromIdentity: identity,
          requestedAt: now,
          packageIdentifier: r'$rc_monthly',
        );
        void claimAndStage(PendingIdentityAction action) {
          pending.record(action);
          final claimed = pending.takeForResume(
            action: action,
            currentIdentity: identity,
            authenticatedUserId: identity.userId,
            now: now,
          );
          expect(claimed, same(action));
          staging.stage(claimed!);
        }

        claimAndStage(first);
        showSheet.value = true;
        await _pumpWork(tester);
        if (trial) {
          expect(lookups, 1);
          expect(container.read(resumingIdentityActionProvider), same(first));
          if (replace) {
            claimAndStage(replacement);
          } else {
            staging.clear(first);
          }
          packages.complete([_package]);
          await _pumpWork(tester);
        }
        expect(tester.takeException(), isNull);
        expect(
          billingCalls,
          isEmpty,
          reason: 'stale resume must start zero billing calls',
        );
        expect(
          container.read(resumingIdentityActionProvider),
          replace ? same(replacement) : isNull,
        );
        final operation = trial ? 'start_trial' : 'desktop_purchase';
        final terminalEvents = lines.where(
          (line) =>
              line.contains('operation=$operation') &&
              (line.contains(
                    'event=${LogEvents.uiPendingIdentityActionDropped.id}',
                  ) ||
                  line.contains('event=${LogEvents.uiActionFailed.id}')),
        );
        expect(
          terminalEvents,
          orderedEquals([
            allOf(
              contains('event=${LogEvents.uiPendingIdentityActionDropped.id}'),
              contains(
                'errorCode=${AppErrorCode.pendingIdentityActionSuperseded}',
              ),
            ),
          ]),
          reason: 'the stale $name handoff must emit one superseded drop',
        );
        await drainAnimations(tester);
      },
    );
  }

  for (final (desktop, visible) in [
    (false, true),
    (false, false),
    (true, true),
  ]) {
    final platform = desktop ? 'desktop' : 'mobile';
    final reminderState = visible ? 'visible' : 'opening';
    testWidgets('manual upgrade replaces the $reminderState $platform reminder', (
      tester,
    ) async {
      PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
      PlatformUI.debugIsDesktopOverride = desktop;
      final controller = _MockController();
      when(() => controller.isSignedIn).thenReturn(true);
      await pumpScreen(
        tester,
        child: const Scaffold(),
        overrides: [
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          desktopPlanPricesProvider.overrideWith(
            (_) async => const DesktopPlanPrices.unavailable(),
          ),
        ],
      );
      final shell = tester.element(find.byType(Scaffold));
      final container = ProviderScope.containerOf(shell);
      final navigator = Navigator.of(shell);
      final sheet = find.byType(UpgradePromptSheet, skipOffstage: false);

      final reminder = UpgradeGate.showUnlessOpen(shell)!;
      expect(container.read(upgradeSheetPresenceProvider), 1);
      if (visible) {
        await _pumpWork(tester);
        expect(sheet, findsOneWidget);
      }
      // On desktop, leave another route above the reminder to verify that
      // replacement targets the reminder itself.
      const otherDialog = Text('Other dialog');
      if (desktop) {
        unawaited(
          showDialog<void>(context: shell, builder: (_) => otherDialog),
        );
        await _pumpWork(tester);
      }
      final requested = UpgradeGate.show(
        shell,
        feature: PremiumFeature.cloudSync,
        selectedPlanId: 'monthly',
      );
      await _pumpWork(tester);

      expect(sheet, findsOneWidget);
      expect(await reminder, isFalse);
      expect(
        tester.widget<UpgradePromptSheet>(sheet).feature,
        PremiumFeature.cloudSync,
      );
      expect(
        tester.widget<UpgradePromptSheet>(sheet).selectedPlanId,
        'monthly',
      );
      expect(container.read(upgradeSheetPresenceProvider), 1);
      // An automatic reminder still stands down while a requested sheet is open.
      expect(UpgradeGate.showUnlessOpen(shell), isNull);

      final second = UpgradeGate.show(shell);
      await _pumpWork(tester);
      expect(sheet, findsNWidgets(2));
      navigator.pop();
      await _pumpWork(tester);
      expect(await second, isFalse);
      expect(container.read(upgradeSheetPresenceProvider), 1);
      navigator.pop();
      await _pumpWork(tester);
      expect(await requested, isFalse);
      expect(sheet, findsNothing);
      expect(container.read(upgradeSheetPresenceProvider), 0);
      if (desktop) {
        expect(find.byWidget(otherDialog), findsOneWidget);
        navigator.pop();
      }
      await drainAnimations(tester);
    });
  }

  testWidgets(
    'resumed trial replaces the reminder and claims its staged action',
    (tester) async {
      PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
      PlatformUI.debugIsDesktopOverride = false;
      final controller = _MockController();
      when(() => controller.isSignedIn).thenReturn(true);
      when(() => controller.currentUserId).thenReturn('test-account');
      registerFallbackValue(_package);
      when(() => controller.purchase(any())).thenAnswer(
        (_) async => SharedSubscriptionActionResult.fromService(
          const PurchaseCancelled(),
        ),
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      final packages = Completer<List<BillingPackage>>();
      var lookups = 0;
      final action = PendingIdentityAction(
        kind: PendingIdentityActionKind.startTrial,
        requestedFromIdentity: const LocalDataIdentity.guest(),
        requestedAt: DateTime.utc(2026),
        packageIdentifier: _package.identifier,
      );

      await pumpScreen(
        tester,
        child: const Scaffold(),
        overrides: [
          hasAnyApiKeyProvider.overrideWith((_) async => true),
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          sharedSubscriptionPackagesProvider.overrideWith((_) {
            lookups++;
            return packages.future;
          }),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) async => _package),
          sharedTrialAvailableProvider.overrideWithValue(true),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
        ],
      );
      final shell = tester.element(find.byType(Scaffold));
      final container = ProviderScope.containerOf(shell);
      final sheet = find.byType(UpgradePromptSheet, skipOffstage: false);
      container.read(resumingIdentityActionProvider.notifier).stage(action);

      final reminder = UpgradeGate.showUnlessOpen(shell)!;
      await _pumpWork(tester);
      expect(tester.widget<UpgradePromptSheet>(sheet).resumeAction, isNull);
      expect(lookups, 0);
      expect(container.read(resumingIdentityActionProvider), same(action));

      final resumed = UpgradeGate.show(shell, resumeAction: action);
      await _pumpWork(tester);
      expect(sheet, findsOneWidget);
      expect(await reminder, isFalse);
      expect(
        tester.widget<UpgradePromptSheet>(sheet).resumeAction,
        same(action),
      );
      expect(container.read(upgradeSheetPresenceProvider), 1);
      expect(lookups, 1);
      expect(container.read(resumingIdentityActionProvider), same(action));
      verifyNever(() => controller.purchase(any()));

      packages.complete([_package]);
      await _pumpWork(tester);
      verify(() => controller.purchase(_package)).called(1);
      verifyNever(() => controller.purchase(any()));
      expect(container.read(resumingIdentityActionProvider), isNull);
      expect(
        lines.where(
          (line) => line.contains(
            'event=${LogEvents.uiPendingIdentityActionDropped.id}',
          ),
        ),
        isEmpty,
      );

      Navigator.of(shell).pop();
      await _pumpWork(tester);
      expect(await resumed, isFalse);
      expect(sheet, findsNothing);
      expect(container.read(upgradeSheetPresenceProvider), 0);
      await drainAnimations(tester);
    },
  );

  testWidgets(
    'two open sheets leave billing untouched; a second open sheet may report '
    'the same action again, a known limit rather than desired behavior',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = false;
      for (final replace in [true, false]) {
        final controller = _MockController();
        when(() => controller.isSignedIn).thenReturn(true);
        when(() => controller.currentUserId).thenReturn('test-account');
        when(() => controller.currentUserEmail).thenReturn(null);
        registerFallbackValue(_package);

        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        final showSheets = ValueNotifier(false);
        addTearDown(showSheets.dispose);
        final packageLookups = List.generate(
          2,
          (_) => Completer<List<BillingPackage>>(),
        );
        final startedLookups = <int>[];
        final first = PendingIdentityAction(
          kind: PendingIdentityActionKind.startTrial,
          requestedFromIdentity: const LocalDataIdentity.guest(),
          requestedAt: DateTime.utc(2026),
          packageIdentifier: _package.identifier,
        );
        await pumpScreen(
          tester,
          child: Scaffold(
            body: ValueListenableBuilder(
              valueListenable: showSheets,
              builder: (_, visible, _) => visible
                  ? Stack(
                      fit: StackFit.expand,
                      children: [
                        for (final (index, packages) in packageLookups.indexed)
                          ProviderScope(
                            overrides: [
                              sharedSubscriptionPackagesProvider.overrideWith((
                                _,
                              ) {
                                startedLookups.add(index);
                                return packages.future;
                              }),
                            ],
                            child: UpgradePromptSheet(resumeAction: first),
                          ),
                      ],
                    )
                  : const SizedBox.shrink(),
            ),
          ),
          overrides: [
            hasAnyApiKeyProvider.overrideWith((_) async => true),
            sharedSubscriptionControllerProvider.overrideWithValue(controller),
            sharedMonthlyPackageProvider.overrideWith((_) async => null),
            sharedYearlyPackageProvider.overrideWith((_) async => _package),
            sharedTrialAvailableProvider.overrideWithValue(true),
            sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
            sharedSubscriptionLinkedProvider.overrideWithValue(true),
          ],
        );

        final container = ProviderScope.containerOf(
          tester.element(find.byType(Scaffold)),
        );
        final staging = container.read(resumingIdentityActionProvider.notifier);
        final replacement = PendingIdentityAction(
          kind: first.kind,
          requestedFromIdentity: LocalDataIdentity.authenticated(
            'test-account',
          ),
          requestedAt: first.requestedAt.add(const Duration(seconds: 1)),
          packageIdentifier: r'$rc_monthly',
        );
        staging.stage(first);
        showSheets.value = true;
        await _pumpWork(tester);
        expect(find.byType(UpgradePromptSheet), findsNWidgets(2));
        expect(startedLookups, unorderedEquals([0, 1]));
        expect(container.read(resumingIdentityActionProvider), same(first));

        if (replace) {
          staging.stage(replacement);
        } else {
          staging.clear(first);
        }

        // Release each lookup separately so one sheet's event cannot satisfy
        // the assertion for the other sheet.
        for (final (index, packages) in packageLookups.indexed) {
          final firstNewLine = lines.length;
          packages.complete([_package]);
          await _pumpWork(tester);
          expect(
            lines.skip(firstNewLine),
            contains(
              allOf(
                contains(
                  'event=${LogEvents.uiPendingIdentityActionDropped.id}',
                ),
                contains(
                  'errorCode=${AppErrorCode.pendingIdentityActionSuperseded}',
                ),
                contains('operation=start_trial'),
              ),
            ),
            reason:
                'sheet ${index + 1} must report its failed take '
                'after the staged action was ${replace ? 'replaced' : 'cleared'}',
          );
          expect(
            container.read(resumingIdentityActionProvider),
            replace ? same(replacement) : isNull,
          );
        }

        verifyNever(() => controller.purchase(any()));
        verifyNever(() => controller.restorePurchases());
        verifyNever(() => controller.checkDesktopEntitlement(any()));
        verifyNever(() => controller.linkCurrentRevenueCatAccount());
        verifyNever(
          () =>
              controller.openDesktopCheckout(any(), email: any(named: 'email')),
        );
        verifyNever(() => controller.pollForDesktopPurchase(any()));
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );
}
