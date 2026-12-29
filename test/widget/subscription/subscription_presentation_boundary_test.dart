// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/layout_class.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/account_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_grace_period_banner.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/entitlement_clock.dart';
import 'package:unboundchat/services/subscription/revenuecat_product_catalog.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/test_app.dart';
import 'account_gate_fixture.dart';
import 'package:unboundchat/shared/widgets/account_gate_sheet.dart';

const _linkedUser = User(
  id: 'linked-user',
  appMetadata: {},
  userMetadata: {},
  aud: 'authenticated',
  email: 'linked@example.com',
  createdAt: '2030-01-01T00:00:00Z',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
  });

  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
    AppLayoutClass.debugOverride = null;
  });

  testWidgets(
    'immutable trial status produces one granted-to-denied transition',
    (tester) async {
      final boundary = DateTime.utc(2030, 8, 1, 12);
      await _expectSinglePresentationTransition(
        tester,
        boundary: boundary,
        status: SubscriptionStatus(
          isPro: true,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialStartedAt: boundary.subtract(const Duration(days: 30)),
          trialExpiresAt: boundary,
          verification: EntitlementVerification.serverBilling,
        ),
      );
    },
  );

  testWidgets(
    'immutable paid status produces one transition at final Pro grace cutoff',
    (tester) async {
      final boundary = DateTime.utc(2030, 8, 4, 12);
      await _expectSinglePresentationTransition(
        tester,
        boundary: boundary,
        status: SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: boundary.subtract(
            const Duration(days: SubscriptionStatus.generalGracePeriodDays),
          ),
          verification: EntitlementVerification.serverBilling,
        ),
      );
    },
  );

  testWidgets('signed-out unknown exposes catalog before the account gate', (
    tester,
  ) async {
    final fixture = AccountGateFixture()..authResult = false;
    await pumpGateFixture(tester, fixture);
    expect(find.text('Monthly'), findsOneWidget);
    expect(find.text('Yearly'), findsOneWidget);
    expect(find.text('Sign in to subscribe'), findsNothing);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await tapPageBuy(tester);
    expect(find.byType(AccountGateSheet), findsOneWidget);
    await tester.tap(find.text('Sign In'));
    await tester.pumpAndSettle();
    expect(fixture.authCalls, 1);
    expect(fixture.preparations, 0);
    expect(find.byType(AccountGateSheet), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('actual subscription loading retains progress', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        child: const SubscriptionScreen(),
        overrides: [
          subscriptionStatusProvider.overrideWithValue(const AsyncLoading()),
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.unknown,
              sync: EntitlementDecision.unknown,
            ),
          ),
        ],
      ),
    );
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('Sign in to subscribe'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('settled authenticated unknown provides an actual retry', (
    tester,
  ) async {
    var refreshes = 0;
    await tester.pumpWidget(
      createTestApp(
        child: const SubscriptionScreen(),
        overrides: [
          currentUserProvider.overrideWithValue(_linkedUser),
          subscriptionStatusProvider.overrideWith((_) {
            refreshes++;
            return Stream.value(
              SubscriptionStatus.free(userId: _linkedUser.id),
            );
          }),
          entitlementAccessProvider.overrideWithValue(
            const EntitlementAccessState(
              pro: EntitlementDecision.unknown,
              sync: EntitlementDecision.unknown,
            ),
          ),
        ],
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(
      find.text(
        'Subscription details are not available yet. Connect to the internet and try again.',
      ),
      findsOneWidget,
    );
    expect(refreshes, 1);
    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    expect(refreshes, 2);
    expect(find.text('Upgrade to Pro'), findsNothing);
    expect(find.text('Pro Plan'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final scenario in [
    (
      size: const Size(320, 400),
      layout: AppLayoutClass.phone,
      locale: const Locale('hu'),
      seed: AccentPresets.all[5].color,
    ),
    (
      size: const Size(884, 740),
      layout: AppLayoutClass.splitTouch,
      locale: const Locale('ar'),
      seed: AccentPresets.all[6].color,
    ),
    (
      size: const Size(720, 400),
      layout: AppLayoutClass.desktop,
      locale: const Locale('en'),
      seed: AccentPresets.defaultSeed,
    ),
  ]) {
    for (final brightness in Brightness.values) {
      for (final authenticated in [true]) {
        testWidgets(
          'unknown subscription ${scenario.layout} $brightness authenticated=$authenticated at 200% text',
          (tester) async {
            tester.view.physicalSize = scenario.size;
            tester.view.devicePixelRatio = 1;
            addTearDown(tester.view.reset);
            PlatformUI.debugIsDesktopOverride =
                scenario.layout == AppLayoutClass.desktop;
            AppLayoutClass.debugOverride = scenario.layout;
            var refreshes = 0;
            var signInLaunches = 0;
            await tester.pumpWidget(
              createTestApp(
                locale: scenario.locale,
                theme: AppTheme.fromSeed(scenario.seed, brightness),
                overrides: [
                  currentUserProvider.overrideWithValue(
                    authenticated ? _linkedUser : null,
                  ),
                  entitlementAccessProvider.overrideWithValue(
                    const EntitlementAccessState(
                      pro: EntitlementDecision.unknown,
                      sync: EntitlementDecision.unknown,
                    ),
                  ),
                  subscriptionStatusProvider.overrideWith((_) {
                    refreshes++;
                    return Stream.value(
                      SubscriptionStatus.free(
                        userId: authenticated ? _linkedUser.id : null,
                      ),
                    );
                  }),
                  identityDialogLauncherProvider.overrideWithValue((_) async {
                    signInLaunches++;
                    return false;
                  }),
                ],
                child: Builder(
                  builder: (context) => MediaQuery(
                    data: MediaQuery.of(context).copyWith(
                      textScaler: const TextScaler.linear(2),
                      disableAnimations: brightness == Brightness.light,
                    ),
                    child: const SubscriptionScreen(),
                  ),
                ),
              ),
            );
            await tester.pumpAndSettle();
            final action = find.byType(CtaButton);
            final l10n = AppLocalizations.of(tester.element(action))!;
            final label = authenticated ? l10n.retry : l10n.signIn;
            expect(find.byType(CircularProgressIndicator), findsNothing);
            expect(
              find.text(
                authenticated
                    ? l10n.subscriptionBillingUnknown
                    : l10n.signInToSubscribe,
              ),
              findsOneWidget,
            );
            expect(tester.getSize(action).height, greaterThanOrEqualTo(44));
            expect(tester.takeException(), isNull);
            await tester.ensureVisible(action);
            for (
              var i = 0;
              i < 8 && !Focus.of(tester.element(find.text(label))).hasFocus;
              i++
            ) {
              await tester.sendKeyEvent(LogicalKeyboardKey.tab);
              await tester.pump();
            }
            expect(Focus.of(tester.element(find.text(label))).hasFocus, true);
            await tester.sendKeyEvent(LogicalKeyboardKey.enter);
            await tester.pumpAndSettle();
            expect(refreshes, authenticated ? 2 : 1);
            expect(signInLaunches, authenticated ? 0 : 1);
            expect(tester.takeException(), isNull);
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }
    }
  }

  testWidgets('pending sign-in cannot launch a duplicate identity operation', (
    tester,
  ) async {
    final completed = Completer<bool?>();
    final fixture = AccountGateFixture()
      ..authenticate = (_) => completed.future;
    await pumpGateFixture(tester, fixture);
    await tapPageBuy(tester);
    await tester.tap(find.text('Sign In'));
    await tester.pump();
    // The account route is the only active interaction while the person waits.
    expect(fixture.authCalls, 1);
    completed.complete(false);
    await tester.pumpAndSettle();
    expect(fixture.container.read(pendingIdentityActionProvider), isNull);
    expect(fixture.preparations, 0);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets(
    'SubscriptionScreen and desktop footer refresh at the access boundary',
    (tester) async {
      PlatformUI.debugIsDesktopOverride = true;
      final bindingStart = tester.binding.clock.now();
      final wallStart = DateTime.utc(2030, 8, 4, 11, 59, 50);
      final boundary = wallStart.add(const Duration(seconds: 10));
      DateTime wallNow() {
        return wallStart.add(
          tester.binding.clock.now().difference(bindingStart),
        );
      }

      Duration monotonicNow() {
        return tester.binding.clock.now().difference(bindingStart);
      }

      final status = SubscriptionStatus(
        userId: _linkedUser.id,
        isPro: true,
        planId: 'pro_monthly',
        status: SubscriptionPlanStatus.expired,
        expiresAt: boundary.subtract(
          const Duration(days: SubscriptionStatus.generalGracePeriodDays),
        ),
        verification: EntitlementVerification.serverBilling,
      );
      var sourceEmissions = 0;
      final statusStream = Stream.value(status).map((value) {
        sourceEmissions++;
        return value;
      });

      await tester.pumpWidget(
        createTestApp(
          child: const SubscriptionScreen(),
          overrides: [
            entitlementNowProvider.overrideWithValue(wallNow),
            monotonicEntitlementClockProvider.overrideWithValue(
              MonotonicEntitlementClock(
                wallNow: wallNow,
                monotonicNow: monotonicNow,
              ),
            ),
            subscriptionStatusProvider.overrideWith((_) => statusStream),
            debugProHonoredProvider.overrideWithValue(false),
            currentUserProvider.overrideWithValue(_linkedUser),
            monthlyPackageProvider.overrideWith((_) async => null),
            yearlyPackageProvider.overrideWith((_) async => null),
            // The desktop paywall now reads live RevenueCat prices; pin the
            // read so this clock test never reaches the network.
            desktopPlanPricesProvider.overrideWith(
              (_) async => const DesktopPlanPrices.unavailable(),
            ),
          ],
        ),
      );
      await tester.pump();

      expect(find.text('Pro Plan'), findsOneWidget);
      await tester.scrollUntilVisible(
        find.text('Subscription Linked'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Subscription Linked'), findsOneWidget);

      final beforeBoundary =
          boundary.difference(wallNow()) - const Duration(milliseconds: 1);
      await tester.pump(beforeBoundary);
      expect(find.text('CHOOSE YOUR PLAN'), findsNothing);
      expect(find.bySemanticsLabel('Close'), findsNothing);

      await tester.pump(const Duration(milliseconds: 12));

      await tester.scrollUntilVisible(
        find.text('CHOOSE YOUR PLAN'),
        -300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('CHOOSE YOUR PLAN'), findsOneWidget);
      expect(find.text('Pro Plan'), findsNothing);
      expect(find.bySemanticsLabel('Close'), findsNothing);
      await tester.scrollUntilVisible(
        find.text('Subscription Linked'),
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(find.text('Subscription Linked'), findsOneWidget);
      expect(sourceEmissions, 1);

      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('settings warns during grace while raw isPro remains true', (
    tester,
  ) async {
    final now = DateTime.utc(2030, 8, 2, 12);
    final status = SubscriptionStatus(
      isPro: true,
      planId: 'pro_monthly',
      status: SubscriptionPlanStatus.gracePeriod,
      expiresAt: now.subtract(const Duration(days: 1)),
      verification: EntitlementVerification.serverBilling,
    );
    expect(status.isPro, isTrue);

    await tester.pumpWidget(
      createTestApp(
        child: const Scaffold(body: AccountSection()),
        overrides: [
          entitlementClockProvider.overrideWithValue(now),
          subscriptionStatusProvider.overrideWithValue(AsyncData(status)),
          debugProHonoredProvider.overrideWithValue(false),
          isAnonymousSyncAccountProvider.overrideWithValue(false),
          isSyncAuthenticatedProvider.overrideWithValue(false),
        ],
      ),
    );
    await tester.pump();

    expect(find.text('Renew to keep Pro features'), findsOneWidget);
    expect(find.text('Try 30 days free'), findsNothing);
    expect(find.text('Sync your chats across devices'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('settings shows an open-ended grant after its store term ended', (
    tester,
  ) async {
    // A beta-tester grant with no end, read back fresh by the server after the
    // Play term ended two days earlier.
    PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
    addTearDown(() => PaywallCopy.debugShowPaidFeatureRemindersOverride = null);
    final now = DateTime.utc(2026, 11, 15, 12);
    final status = SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: SubscriptionStatus.fromJsonAt({
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'free',
        'status': 'expired',
        'subscription_expires_at': '2026-11-13T12:00:00Z',
        'original_purchase_platform': 'play_store',
        'billing_source': 'revenuecat',
        'billing_verified_at': now.toIso8601String(),
        'revenuecat_environment': 'production',
        'revenuecat_product_id':
            RevenueCatProductCatalog.androidYearlyProductId,
        'revenuecat_entitlement_id': RevenueCatProductCatalog.entitlementId,
        'revenuecat_observed_at_ms': now.millisecondsSinceEpoch,
        'has_promo_access': true,
        'promo_access_reason': 'beta_tester',
        'promo_access_expires_at': null,
      }, now),
      storeStatus: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.store,
        verifiedAt: now,
      ),
      expectedUserId: 'user-1',
      now: now,
    );

    await tester.pumpWidget(
      createTestApp(
        child: Scaffold(
          body: Column(
            children: [
              const AccountSection(),
              SyncGracePeriodBanner(onUpgrade: () {}),
            ],
          ),
        ),
        overrides: [
          entitlementClockProvider.overrideWithValue(now),
          subscriptionStatusProvider.overrideWithValue(AsyncData(status)),
          debugProHonoredProvider.overrideWithValue(false),
          isAnonymousSyncAccountProvider.overrideWithValue(false),
          isSyncAuthenticatedProvider.overrideWithValue(false),
        ],
      ),
    );
    await tester.pump();

    expect(find.text('Pro (Beta Tester)'), findsOneWidget);
    expect(find.text('Renew to keep Pro features'), findsNothing);
    expect(
      find.descendant(
        of: find.byType(SyncGracePeriodBanner),
        matching: find.byType(Text),
      ),
      findsNothing,
    );
    expect(find.textContaining('Sync will be disabled'), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('desktop linkage follows account association, not raw Pro access', () {
    PlatformUI.debugIsDesktopOverride = true;
    final container = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(_linkedUser),
        isProProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);

    expect(container.read(subscriptionLinkedProvider), isTrue);
  });
}

Future<void> _expectSinglePresentationTransition(
  WidgetTester tester, {
  required DateTime boundary,
  required SubscriptionStatus status,
}) async {
  final bindingStart = tester.binding.clock.now();
  final wallStart = boundary.subtract(const Duration(seconds: 1));
  DateTime wallNow() {
    return wallStart.add(tester.binding.clock.now().difference(bindingStart));
  }

  Duration monotonicNow() {
    return tester.binding.clock.now().difference(bindingStart);
  }

  var sourceEmissions = 0;
  final statusStream = Stream.value(status).map((value) {
    sourceEmissions++;
    return value;
  });
  final container = ProviderContainer(
    overrides: [
      entitlementNowProvider.overrideWithValue(wallNow),
      monotonicEntitlementClockProvider.overrideWithValue(
        MonotonicEntitlementClock(wallNow: wallNow, monotonicNow: monotonicNow),
      ),
      subscriptionStatusProvider.overrideWith((_) => statusStream),
      debugProHonoredProvider.overrideWithValue(false),
    ],
  );
  final observed = <EntitlementDecision>[];
  final subscription = container.listen(subscriptionPresentationProvider, (
    previous,
    current,
  ) {
    if (current case AsyncData(:final value)) {
      observed.add(value.access);
    }
  }, fireImmediately: true);

  await tester.pump();
  expect(
    container.read(subscriptionPresentationProvider).requireValue.access,
    EntitlementDecision.granted,
  );
  observed
    ..clear()
    ..add(EntitlementDecision.granted);

  await tester.pump(const Duration(milliseconds: 999));
  expect(
    container.read(subscriptionPresentationProvider).requireValue.access,
    EntitlementDecision.granted,
  );

  await tester.pump(const Duration(milliseconds: 12));
  expect(
    container.read(subscriptionPresentationProvider).requireValue.access,
    EntitlementDecision.denied,
  );
  expect(observed, const [
    EntitlementDecision.granted,
    EntitlementDecision.denied,
  ]);
  expect(sourceEmissions, 1);

  subscription.close();
  container.dispose();
}
