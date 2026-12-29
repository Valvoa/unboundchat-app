// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/features/subscription/presentation/screens/subscription_screen.dart';
import 'package:unboundchat/services/subscription/revenuecat_product_catalog.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../_harness/scenario_harness.dart';

class _EmptyStoreActions extends SubscriptionNotifier {
  int restores = 0;

  @override
  Future<SubscriptionStatus> build() async => SubscriptionStatus.free();

  @override
  Future<AppPurchaseResult> restorePurchases() async {
    restores++;
    return const PurchaseFailure.nothingToRestore();
  }
}

void main() {
  group('SubscriptionScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const SubscriptionScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'SubscriptionScreen',
      );
    });

    testWidgets(
      'server manual grant survives an empty store and explains taps',
      (tester) async {
        AppConfig.debugApplePureByokOverride = false;
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() {
          AppConfig.debugApplePureByokOverride = null;
          PlatformUI.debugIsDesktopOverride = null;
        });
        final now = DateTime.utc(2030, 1, 1);
        final status = SubscriptionEntitlementReconciler.reconcileAt(
          serverStatus: SubscriptionStatus.fromJsonAt({
            'user_id': 'granted-account',
            'is_pro': false,
            'plan_id': 'free',
            'status': 'none',
            'has_promo_access': true,
            'promo_access_reason': 'manual_grant',
          }, now),
          storeStatus: SubscriptionStatus.free(
            userId: 'granted-account',
            verification: EntitlementVerification.store,
          ),
          expectedUserId: 'granted-account',
          now: now,
        );
        final (:overrides, :db) = createTestOverrides(
          subscriptionStatus: status,
          effectivePro: true,
        );
        final store = _EmptyStoreActions();
        addTearDown(db.close);
        await pumpScreen(
          tester,
          child: const SubscriptionScreen(),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            // The server grant belongs to this account; signed-out restores
            // intentionally open the account gate instead of grant actions.
            currentUserProvider.overrideWithValue(
              const User(
                id: 'granted-account',
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                createdAt: '2030-01-01T00:00:00Z',
              ),
            ),
            debugProHonoredProvider.overrideWithValue(false),
            subscriptionNotifierProvider.overrideWith(() => store),
          ],
        );
        final l10n = lookupAppLocalizations(const Locale('en'));
        expect(find.text(l10n.proGrantedByUnboundChat), findsOneWidget);
        for (final action in [l10n.manageSubscription, l10n.restorePurchases]) {
          await tester.scrollUntilVisible(find.text(action), 300);
          await tester.ensureVisible(find.text(action));
          await tester.pump();
          await tester.tap(find.text(action));
          await tester.pump();
          expect(find.text(l10n.subscriptionGrantActions), findsOneWidget);
          expect(find.text(l10n.couldNotOpenManagement), findsNothing);
          await tester.tap(find.text(l10n.ok));
          await tester.pump(const Duration(milliseconds: 300));
          expect(find.byKey(const ValueKey('subscriptionPro')), findsOneWidget);
        }
        expect(store.restores, 1);
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'open-ended manual grant after an expired store term shows no end',
      (tester) async {
        AppConfig.debugApplePureByokOverride = false;
        PlatformUI.debugIsDesktopOverride = false;
        addTearDown(() {
          AppConfig.debugApplePureByokOverride = null;
          PlatformUI.debugIsDesktopOverride = null;
        });
        // The screen reads grace from the wall clock, so the row is relative
        // to it: the store term ended two days ago, billing was read an hour
        // ago, and the beta-tester grant has no end.
        final now = DateTime.now().toUtc();
        final verifiedAt = now.subtract(const Duration(hours: 1));
        final status = SubscriptionEntitlementReconciler.reconcileAt(
          serverStatus: SubscriptionStatus.fromJsonAt({
            'user_id': 'granted-account',
            'is_pro': false,
            'plan_id': 'free',
            'status': 'expired',
            'subscription_expires_at': now
                .subtract(const Duration(days: 2))
                .toIso8601String(),
            'original_purchase_platform': 'play_store',
            'billing_source': 'revenuecat',
            'billing_verified_at': verifiedAt.toIso8601String(),
            'revenuecat_environment': 'production',
            'revenuecat_product_id':
                RevenueCatProductCatalog.androidYearlyProductId,
            'revenuecat_entitlement_id': RevenueCatProductCatalog.entitlementId,
            'revenuecat_observed_at_ms': verifiedAt.millisecondsSinceEpoch,
            'has_promo_access': true,
            'promo_access_reason': 'beta_tester',
            'promo_access_expires_at': null,
          }, now),
          storeStatus: SubscriptionStatus.free(
            userId: 'granted-account',
            verification: EntitlementVerification.store,
            verifiedAt: now,
          ),
          expectedUserId: 'granted-account',
          now: now,
        );
        final (:overrides, :db) = createTestOverrides(
          subscriptionStatus: status,
          effectivePro: true,
        );
        addTearDown(db.close);
        await pumpScreen(
          tester,
          child: const SubscriptionScreen(),
          overrides: [
            ...overrides,
            ...streamOverrides(),
            currentUserProvider.overrideWithValue(
              const User(
                id: 'granted-account',
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                createdAt: '2030-01-01T00:00:00Z',
              ),
            ),
            debugProHonoredProvider.overrideWithValue(false),
            subscriptionNotifierProvider.overrideWith(_EmptyStoreActions.new),
          ],
        );
        final l10n = lookupAppLocalizations(const Locale('en'));
        expect(find.text(l10n.proGrantedByUnboundChat), findsOneWidget);
        expect(find.text(l10n.status), findsOneWidget);
        expect(find.text(l10n.expires), findsNothing);
        for (
          var days = 0;
          days <= SubscriptionStatus.syncGracePeriodDays;
          days++
        ) {
          expect(find.text(l10n.gracePeriodWarning(days)), findsNothing);
          expect(find.text(l10n.syncGracePeriodWarning(days)), findsNothing);
        }
        await drainAnimations(tester);
      },
    );
  });
}
