// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/dialog_primitives.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/test_app.dart';

const _grantMessage =
    'Pro was granted to your account by UnboundChat. There is no store '
    'subscription to manage or restore. For help, use Contact developer '
    'in Settings.';

class _StoreActions extends SubscriptionNotifier {
  int restores = 0;
  AppPurchaseResult restoreResult = const PurchaseFailure.nothingToRestore();

  @override
  Future<SubscriptionStatus> build() async => SubscriptionStatus.free();

  @override
  Future<AppPurchaseResult> restorePurchases() async {
    restores++;
    return restoreResult;
  }
}

class _WebActions extends Mock implements DesktopSubscriptionService {}

List<Override> _sourceActionOverrides(
  SubscriptionStatus status,
  _StoreActions actions, {
  VoidCallback? onManagement,
  String? managementUrl,
  EntitlementDecision access = EntitlementDecision.granted,
  bool authenticated = false,
}) => [
  if (authenticated)
    currentUserProvider.overrideWithValue(
      const User(
        id: 'source-user',
        appMetadata: {},
        userMetadata: {},
        aud: 'authenticated',
        createdAt: '2030-01-01T00:00:00Z',
      ),
    ),
  subscriptionStatusProvider.overrideWithValue(AsyncData(status)),
  entitlementAccessProvider.overrideWithValue(
    EntitlementAccessState(pro: access, sync: access),
  ),
  subscriptionLinkedProvider.overrideWithValue(true),
  subscriptionNotifierProvider.overrideWith(() => actions),
  monthlyPackageProvider.overrideWith((_) async => null),
  yearlyPackageProvider.overrideWith((_) async => null),
  desktopPlanPricesProvider.overrideWith(
    (_) async => const DesktopPlanPrices.unavailable(),
  ),
  subscriptionManagementUrlProvider.overrideWith((_) async {
    onManagement?.call();
    return managementUrl;
  }),
];

void main() {
  setUp(() async {
    await initTestPreferences();
    AppConfig.debugApplePureByokOverride = false;
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
    debugDefaultTargetPlatformOverride = null;
  });

  for (final platform in TargetPlatform.values) {
    testWidgets('$platform empty free restore shows no purchases', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = platform;
      final desktop =
          platform == TargetPlatform.windows ||
          platform == TargetPlatform.linux;
      PlatformUI.debugIsDesktopOverride =
          desktop || platform == TargetPlatform.macOS;
      final status = SubscriptionStatus.free(
        verification: EntitlementVerification.store,
      );
      final store = _StoreActions();
      final web = _WebActions();
      when(
        () => web.checkEntitlement('free-user'),
      ).thenAnswer((_) async => status);
      await tester.pumpWidget(
        createTestApp(
          child: const SubscriptionScreen(),
          overrides: [
            ..._sourceActionOverrides(
              status,
              store,
              access: EntitlementDecision.denied,
            ),
            currentUserProvider.overrideWithValue(
              const User(
                id: 'free-user',
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                createdAt: '2030-01-01T00:00:00Z',
              ),
            ),
            desktopSubscriptionServiceProvider.overrideWithValue(web),
          ],
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(find.text('Restore Purchases'), 300);
      await tester.ensureVisible(find.text('Restore Purchases'));
      await tester.pump();
      await tester.tap(find.text('Restore Purchases'));
      await tester.pump();
      expect(find.text('No purchases to restore'), findsOneWidget);
      expect(
        find.text("The purchase couldn't be completed. Try again."),
        findsNothing,
      );
      expect(store.restores, desktop ? 0 : 1);
      if (desktop) verify(() => web.checkEntitlement('free-user')).called(1);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    });
  }

  for (final plan in ['promo', 'trial']) {
    for (final result in ['empty', 'paid', 'error', 'cancelled']) {
      for (final desktop in [false, true]) {
        if (desktop && result == 'cancelled') continue;
        testWidgets(
          '$plan $result restore checks billing (desktop: $desktop)',
          (tester) async {
            PlatformUI.debugIsDesktopOverride = desktop;
            final l10n = lookupAppLocalizations(const Locale('en'));
            final status = SubscriptionStatus(
              isPro: true,
              planId: plan,
              status: SubscriptionPlanStatus.active,
            );
            const paid = SubscriptionStatus(
              isPro: true,
              planId: 'pro_yearly',
              status: SubscriptionPlanStatus.active,
              originalPlatform: 'play_store',
              verification: EntitlementVerification.store,
            );
            final store = _StoreActions()
              ..restoreResult = switch (result) {
                'paid' => const PurchaseSuccess(paid),
                'error' => const PurchaseFailure('store unavailable'),
                'cancelled' => const PurchaseCancelled(),
                _ => const PurchaseFailure.nothingToRestore(),
              };
            final web = _WebActions();
            when(() => web.checkEntitlement('grant-user')).thenAnswer((
              _,
            ) async {
              if (result == 'error') throw StateError('billing unavailable');
              return result == 'paid'
                  ? paid
                  : SubscriptionStatus.free(
                      verification: EntitlementVerification.store,
                    );
            });
            await tester.pumpWidget(
              createTestApp(
                child: const SubscriptionScreen(),
                overrides: [
                  ..._sourceActionOverrides(status, store),
                  currentUserProvider.overrideWithValue(
                    const User(
                      id: 'grant-user',
                      appMetadata: {},
                      userMetadata: {},
                      aud: 'authenticated',
                      createdAt: '2030-01-01T00:00:00Z',
                    ),
                  ),
                  desktopSubscriptionServiceProvider.overrideWithValue(web),
                ],
              ),
            );
            await tester.pump();
            await tester.scrollUntilVisible(
              find.text('Restore Purchases'),
              300,
            );
            await tester.tap(find.text('Restore Purchases'));
            await tester.pump();
            expect(store.restores, desktop ? 0 : 1);
            if (desktop) {
              verify(() => web.checkEntitlement('grant-user')).called(1);
            }
            final explanation = plan == 'promo'
                ? l10n.subscriptionGrantActions
                : l10n.subscriptionTrialActions;
            expect(
              find.text(explanation),
              result == 'empty' ? findsOneWidget : findsNothing,
            );
            expect(
              find.text(l10n.purchasesRestored),
              result == 'paid' ? findsOneWidget : findsNothing,
            );
            final error = desktop
                ? l10n.failedToLoadSubscription
                : l10n.purchaseFailed;
            expect(
              find.text(error),
              result == 'error' ? findsOneWidget : findsNothing,
            );
            await tester.pumpWidget(const SizedBox.shrink());
          },
        );
      }
    }
  }

  for (final verification in [
    EntitlementVerification.cached,
    EntitlementVerification.server,
    EntitlementVerification.store,
  ]) {
    for (final cancelled in [false, true]) {
      testWidgets(
        '$verification paid date keeps known state (cancelled: $cancelled)',
        (tester) async {
          final now = DateTime.utc(2030, 1, 1);
          final status = verification == EntitlementVerification.cached
              ? SubscriptionStatus.fromCacheAt(
                  SubscriptionCacheData(
                    id: 1,
                    userId: 'cached-user',
                    isPro: true,
                    planId: 'pro_monthly',
                    status: cancelled
                        ? SubscriptionPlanStatus.cancelled
                        : SubscriptionPlanStatus.active,
                    expiresAt: DateTime.utc(2030, 10, 12),
                    cachedAt: now,
                  ),
                  now,
                )
              : verification == EntitlementVerification.server
              ? SubscriptionStatus.fromJsonAt({
                  'is_pro': true,
                  'plan_id': 'pro_monthly',
                  'status': cancelled ? 'cancelled' : 'active',
                  'subscription_expires_at': '2030-10-12T00:00:00Z',
                  'auto_renew_enabled': null,
                }, now)
              : SubscriptionStatus(
                  isPro: true,
                  planId: 'pro_monthly',
                  status: cancelled
                      ? SubscriptionPlanStatus.cancelled
                      : SubscriptionPlanStatus.active,
                  expiresAt: DateTime.utc(2030, 10, 12),
                  verification: verification,
                );
          await tester.pumpWidget(
            createTestApp(
              child: const SubscriptionScreen(),
              overrides: _sourceActionOverrides(status, _StoreActions()),
            ),
          );
          await tester.pump();
          final expires =
              cancelled || verification == EntitlementVerification.store;
          expect(find.text('Expires'), expires ? findsOneWidget : findsNothing);
          expect(find.text('Renews'), expires ? findsNothing : findsOneWidget);
          await tester.pumpWidget(const SizedBox.shrink());
        },
      );
    }
  }

  for (final action in ['Manage Subscription', 'Restore Purchases']) {
    testWidgets('manual grant explains $action after checking when needed', (
      tester,
    ) async {
      final actions = _StoreActions();
      var managementCalls = 0;
      await tester.pumpWidget(
        createTestApp(
          child: const SubscriptionScreen(),
          overrides: _sourceActionOverrides(
            const SubscriptionStatus(
              isPro: true,
              planId: 'promo',
              status: SubscriptionPlanStatus.active,
              hasPromoAccess: true,
              promoAccessReason: 'manual_grant',
            ),
            actions,
            onManagement: () => managementCalls++,
            authenticated: true,
          ),
        ),
      );
      await tester.pump();
      await tester.scrollUntilVisible(find.text(action), 300);
      await tester.ensureVisible(find.text(action));
      await tester.pump();
      await tester.tap(find.text(action));
      await tester.pump();
      expect(find.text(_grantMessage), findsOneWidget);
      expect(find.text('Could not open subscription management'), findsNothing);
      expect(find.text('Purchases restored'), findsNothing);
      expect(actions.restores, action == 'Restore Purchases' ? 1 : 0);
      expect(managementCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    });
  }

  for (final source in [
    'lifetime',
    'trial',
    'trial_play_store',
    'app_store',
    'rc_billing',
    'play_store',
  ]) {
    for (final action in ['Manage Subscription', 'Restore Purchases']) {
      testWidgets('$source explains $action away from its store', (
        tester,
      ) async {
        final actions = _StoreActions();
        PlatformUI.debugIsDesktopOverride = source == 'play_store';
        var managementCalls = 0;
        final l10n = lookupAppLocalizations(const Locale('en'));
        final status = SubscriptionStatus(
          isPro: true,
          planId: source == 'lifetime'
              ? 'promo'
              : source.startsWith('trial')
              ? 'trial'
              : 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          originalPlatform: source,
          promoAccessReason: source == 'lifetime' ? 'lifetime' : null,
          trialPlatform: source == 'trial'
              ? 'supabase'
              : source == 'trial_play_store'
              ? 'play_store'
              : null,
        );
        final message = switch (source) {
          'lifetime' => l10n.subscriptionGrantActions,
          'trial' || 'trial_play_store' => l10n.subscriptionTrialActions,
          'app_store' => l10n.subscriptionOtherStoreActions('App Store'),
          'play_store' => l10n.subscriptionOtherStoreActions('Google Play'),
          _ => l10n.subscriptionWebActions,
        };
        await tester.pumpWidget(
          createTestApp(
            child: const SubscriptionScreen(),
            overrides: _sourceActionOverrides(
              status,
              actions,
              onManagement: () => managementCalls++,
              authenticated: true,
            ),
          ),
        );
        await tester.pump();
        await tester.scrollUntilVisible(find.text(action), 300);
        await tester.ensureVisible(find.text(action));
        await tester.pump();
        await tester.tap(find.text(action));
        await tester.pump();
        expect(find.text(message), findsOneWidget);
        final accountAccess =
            source == 'lifetime' || source.startsWith('trial');
        expect(
          actions.restores,
          accountAccess && action == 'Restore Purchases' ? 1 : 0,
        );
        expect(managementCalls, 0);
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      });
    }
  }

  for (final platform in [
    TargetPlatform.android,
    TargetPlatform.iOS,
    TargetPlatform.macOS,
  ]) {
    for (final trial in [false, true]) {
      testWidgets('$platform store restore still works (trial: $trial)', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        PlatformUI.debugIsDesktopOverride = platform == TargetPlatform.macOS;
        final actions = _StoreActions();
        final store = platform == TargetPlatform.android
            ? 'playStore'
            : 'appStore';
        await tester.pumpWidget(
          createTestApp(
            child: const SubscriptionScreen(),
            overrides: _sourceActionOverrides(
              SubscriptionStatus(
                isPro: true,
                planId: 'pro_monthly',
                status: SubscriptionPlanStatus.active,
                originalPlatform: store,
                trialPlatform: trial ? store : null,
                trialStartedAt: trial ? DateTime.utc(2030, 1, 1) : null,
                // Promo history must not prevent managing a paid plan.
                hasPromoAccess: !trial,
                promoAccessReason: !trial ? 'manual_grant' : null,
              ),
              actions,
            ),
          ),
        );
        await tester.pump();
        await tester.scrollUntilVisible(find.text('Restore Purchases'), 300);
        await tester.tap(find.text('Restore Purchases'));
        await tester.pump();
        expect(actions.restores, 1);
        expect(find.text(_grantMessage), findsNothing);
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      });
    }
  }

  testWidgets('Google Play management still opens the store URL', (
    tester,
  ) async {
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final calls = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (
      call,
    ) async {
      calls.add(call);
      return true;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        launcher,
        null,
      ),
    );
    const url = 'https://play.google.com/store/account/subscriptions';
    await tester.pumpWidget(
      createTestApp(
        child: const SubscriptionScreen(),
        overrides: _sourceActionOverrides(
          const SubscriptionStatus(
            isPro: true,
            planId: 'pro_yearly',
            status: SubscriptionPlanStatus.active,
            originalPlatform: 'play_store',
          ),
          _StoreActions(),
          managementUrl: url,
        ),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(find.text('Manage Subscription'), 300);
    await tester.tap(find.text('Manage Subscription'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    expect(calls.map((call) => call.method), contains('launch'));
    expect(calls.last.arguments['url'], url);
    expect(find.text('Could not open subscription management'), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('web billing keeps desktop management and account restore', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = true;
    final web = _WebActions();
    const status = SubscriptionStatus(
      userId: 'web-user',
      isPro: true,
      planId: 'pro_yearly',
      status: SubscriptionPlanStatus.active,
      originalPlatform: 'rc_billing',
    );
    const url = 'https://billing.example.test/manage';
    when(() => web.getManagementUrl('web-user')).thenAnswer((_) async => url);
    when(
      () => web.checkEntitlement('web-user'),
    ).thenAnswer((_) async => status);
    const launcher = MethodChannel('plugins.flutter.io/url_launcher');
    final launches = <MethodCall>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(launcher, (
      call,
    ) async {
      launches.add(call);
      return true;
    });
    addTearDown(
      () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        launcher,
        null,
      ),
    );
    final store = _StoreActions();
    await tester.pumpWidget(
      createTestApp(
        child: const SubscriptionScreen(),
        overrides: [
          ..._sourceActionOverrides(status, store),
          currentUserProvider.overrideWithValue(
            const User(
              id: 'web-user',
              appMetadata: {},
              userMetadata: {},
              aud: 'authenticated',
              createdAt: '2030-01-01T00:00:00Z',
            ),
          ),
          desktopSubscriptionServiceProvider.overrideWithValue(web),
        ],
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(find.text('Manage Subscription'), 300);
    await tester.tap(find.text('Manage Subscription'));
    for (var i = 0; i < 4; i++) {
      await tester.pump();
    }
    verify(() => web.getManagementUrl('web-user')).called(1);
    expect(launches.last.arguments['url'], url);
    await tester.scrollUntilVisible(find.text('Restore Purchases'), 300);
    await tester.tap(find.text('Restore Purchases'));
    await tester.pump();
    verify(() => web.checkEntitlement('web-user')).called(1);
    expect(store.restores, 0);
    expect(find.text('Purchases restored'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('missing paid billing details do not claim a manual grant', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        child: const SubscriptionScreen(),
        overrides: _sourceActionOverrides(
          const SubscriptionStatus(
            isPro: true,
            planId: 'pro_yearly',
            status: SubscriptionPlanStatus.active,
            verification: EntitlementVerification.cached,
          ),
          _StoreActions(),
        ),
      ),
    );
    await tester.pump();
    await tester.scrollUntilVisible(find.text('Manage Subscription'), 300);
    await tester.tap(find.text('Manage Subscription'));
    await tester.pump();
    expect(
      find.text(
        'Subscription details are not available yet. '
        'Connect to the internet and try again.',
      ),
      findsOneWidget,
    );
    expect(find.text(_grantMessage), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final size in [
    const Size(344, 882),
    const Size(412, 892),
    const Size(884, 1104),
    const Size(1180, 820),
    const Size(1280, 800),
    const Size(720, 900),
  ]) {
    for (final brightness in Brightness.values) {
      for (final variant in [
        (locale: const Locale('en'), accent: AccentPresets.all[0]),
        (locale: const Locale('ar'), accent: AccentPresets.all[5]),
        (locale: const Locale('hu'), accent: AccentPresets.all[6]),
      ]) {
        testWidgets('grant copy fits $size $brightness ${variant.locale}', (
          tester,
        ) async {
          tester.view.physicalSize = size;
          tester.view.devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          PlatformUI.debugIsDesktopOverride = size.width >= 720;
          final l10n = lookupAppLocalizations(variant.locale);
          final semantics = tester.ensureSemantics();
          await tester.pumpWidget(
            createTestApp(
              locale: variant.locale,
              theme: AppTheme.fromSeed(variant.accent.color, brightness),
              child: Builder(
                builder: (context) => MediaQuery(
                  data: MediaQuery.of(context).copyWith(
                    textScaler: const TextScaler.linear(2),
                    disableAnimations: true,
                  ),
                  child: const SubscriptionScreen(),
                ),
              ),
              overrides: _sourceActionOverrides(
                const SubscriptionStatus(
                  isPro: true,
                  planId: 'promo',
                  status: SubscriptionPlanStatus.active,
                  promoAccessReason: 'manual_grant',
                ),
                _StoreActions(),
              ),
            ),
          );
          await tester.pump();
          expect(find.text(l10n.proGrantedByUnboundChat), findsWidgets);
          expect(tester.takeException(), isNull);
          await tester.scrollUntilVisible(
            find.text(l10n.manageSubscription),
            300,
          );
          expect(
            find.bySemanticsLabel(l10n.manageSubscription),
            findsOneWidget,
          );
          Focus.of(
            tester.element(find.text(l10n.manageSubscription)),
          ).requestFocus();
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
          await tester.pump();
          expect(find.text(l10n.subscriptionGrantActions), findsOneWidget);
          await tester.pump(const Duration(seconds: 3));
          // The message stays open so people have time to read all of it.
          expect(find.text(l10n.subscriptionGrantActions), findsOneWidget);
          expect(tester.takeException(), isNull);
          await tester.ensureVisible(find.text(l10n.ok));
          await tester.tap(find.text(l10n.ok));
          await tester.pump();
          expect(find.byType(AppDialog), findsNothing);
          semantics.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
        });
      }
    }
  }
}
