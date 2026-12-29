// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import '../../../helpers/service_failure_logs.dart';

Future<void> waitForSubscriptionStatus(ProviderContainer container) async {
  final completer = Completer<void>();
  final subscription = container.listen(subscriptionStatusProvider, (
    previous,
    current,
  ) {
    if (current.hasValue && !completer.isCompleted) completer.complete();
  }, fireImmediately: true);
  addTearDown(subscription.close);
  await completer.future;
}

void main() {
  test('failed debug entitlement reads log and remain unknown', () async {
    final failureLogs = captureServiceFailureLogs();
    final container = ProviderContainer(
      overrides: [
        entitlementNowProvider.overrideWithValue(() => DateTime.utc(2030)),
        subscriptionStatusProvider.overrideWith(
          (_) => Stream.value(
            SubscriptionStatus.free(
              verification: EntitlementVerification.cached,
            ),
          ),
        ),
        debugProHonoredProvider.overrideWithValue(true),
        debugProActiveProvider.overrideWith(
          (_) async => throw StateError('private-failure-content'),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(entitlementAccessProvider, (_, _) {});
    addTearDown(subscription.close);
    await expectLater(
      container.read(debugProActiveProvider.future),
      throwsStateError,
    );
    container.read(entitlementAccessProvider);
    expectServiceFailureLog(
      failureLogs,
      event: 'subscription.entitlement_read.degraded',
      source: 'subscription_providers',
    );
  });

  final now = DateTime.utc(2026, 7, 18, 12);

  SubscriptionStatus serverTrial({DateTime? expiresAt}) {
    return SubscriptionStatus(
      userId: 'user-1',
      isPro: false,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      trialStartedAt: now.subtract(const Duration(days: 1)),
      trialExpiresAt: expiresAt,
      trialPlatform: 'supabase',
      verification: EntitlementVerification.server,
    );
  }

  group('SubscriptionEntitlementReconciler', () {
    test('reported production null-expiry trial survives RevenueCat free', () {
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: serverTrial(),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(reconciled.planId, 'trial');
      expect(reconciled.status, SubscriptionPlanStatus.active);
      expect(reconciled.isPro, isTrue);
      expect(reconciled.effectivelyProAt(now), isTrue);
      expect(reconciled.canUseSyncAt(now), isTrue);
      expect(reconciled.verification, EntitlementVerification.reconciled);
    });

    test('RevenueCat free does not erase a dated server trial', () {
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: serverTrial(expiresAt: now.add(const Duration(days: 4))),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(reconciled.isInTrialAt(now), isTrue);
      expect(reconciled.trialExpiresAt, now.add(const Duration(days: 4)));
    });

    test(
      'store-free result rejects unrelated server paid grant before P134',
      () {
        final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
          serverStatus: const SubscriptionStatus(
            userId: 'user-1',
            isPro: true,
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.active,
            verification: EntitlementVerification.server,
          ),
          storeStatus: SubscriptionStatus.free(
            userId: 'user-1',
            verification: EntitlementVerification.store,
          ),
          expectedUserId: 'user-1',
          now: now,
        );

        expect(reconciled.planId, 'free');
        expect(reconciled.effectivelyProAt(now), isFalse);
        expect(reconciled.canConfirmEntitlementDenial, isTrue);
      },
    );

    test('lapsed auto-renewing store snapshot stays unknown', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.server,
        ),
        storeStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.subtract(const Duration(days: 4)),
          autoRenewEnabled: true,
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.planId, 'pro_monthly');
      expect(resolved.verification, EntitlementVerification.unknown);
      expect(resolved.canConfirmEntitlementDenialAt(now), isFalse);
    });

    test('RevenueCat paid status wins while retaining trial history', () {
      final trialStartedAt = now.subtract(const Duration(days: 10));
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: false,
          planId: 'trial',
          status: SubscriptionPlanStatus.expired,
          trialStartedAt: trialStartedAt,
          trialExpiresAt: now.subtract(const Duration(days: 1)),
          verification: EntitlementVerification.server,
        ),
        storeStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 300)),
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(reconciled.planId, 'pro_yearly');
      expect(reconciled.effectivelyProAt(now), isTrue);
      expect(reconciled.trialStartedAt, trialStartedAt);
    });

    test('valid server promo survives RevenueCat free', () {
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'promo',
          status: SubscriptionPlanStatus.active,
          hasPromoAccess: true,
          promoAccessExpiresAt: now.add(const Duration(days: 10)),
          verification: EntitlementVerification.server,
        ),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(reconciled.planId, 'promo');
      expect(reconciled.effectivelyProAt(now), isTrue);
      expect(reconciled.canUseSyncAt(now), isTrue);
    });

    test('expired server promo retains its grace anchor after reconcile', () {
      final promoExpiry = now.subtract(const Duration(days: 1));
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: false,
          planId: 'promo',
          status: SubscriptionPlanStatus.expired,
          promoAccessReason: 'launch',
          promoAccessExpiresAt: promoExpiry,
          verification: EntitlementVerification.server,
        ),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(reconciled.planId, 'free');
      expect(reconciled.hasPromoAccess, isFalse);
      expect(reconciled.promoAccessReason, 'launch');
      expect(reconciled.promoAccessExpiresAt, promoExpiry);
      expect(reconciled.effectivelyProAt(now), isTrue);
      expect(reconciled.canUseSyncAt(now), isTrue);
      expect(reconciled.verification, EntitlementVerification.reconciled);
    });

    group('stale verified expired paid row', () {
      final paidExpiry = now.subtract(const Duration(hours: 36));
      final billingVerifiedAt = now.subtract(const Duration(hours: 30));

      Map<String, dynamic> expiredPaidRow() => {
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'free',
        'status': 'expired',
        'subscription_expires_at': paidExpiry.toIso8601String(),
        'billing_source': 'revenuecat',
        'billing_verified_at': billingVerifiedAt.toIso8601String(),
        'revenuecat_environment': 'production',
        'revenuecat_product_id': 'pro_subscription:monthly-plan',
        'revenuecat_entitlement_id': 'UnboundChat Pro',
        'revenuecat_observed_at_ms': billingVerifiedAt.millisecondsSinceEpoch,
      };

      SubscriptionStatus reconcileWithStoreFree(SubscriptionStatus server) {
        expect(server.verification, EntitlementVerification.server);
        return SubscriptionEntitlementReconciler.reconcileAt(
          serverStatus: server,
          storeStatus: SubscriptionStatus.free(
            userId: 'user-1',
            verification: EntitlementVerification.store,
          ),
          expectedUserId: 'user-1',
          now: now,
        );
      }

      test('retains its grace anchor after reconcile', () {
        final reconciled = reconcileWithStoreFree(
          SubscriptionStatus.fromJsonAt(expiredPaidRow(), now),
        );

        expect(reconciled.planId, 'free');
        expect(reconciled.isPro, isFalse);
        expect(reconciled.verification, EntitlementVerification.reconciled);
        expect(reconciled.expiresAt, paidExpiry);
        expect(reconciled.status, SubscriptionPlanStatus.expired);
        expect(reconciled.effectivelyProAt(now), isTrue);
        expect(reconciled.canUseSyncAt(now), isTrue);

        final dayFour = paidExpiry.add(const Duration(days: 4));
        expect(reconciled.effectivelyProAt(dayFour), isFalse);
        expect(reconciled.canUseSyncAt(dayFour), isTrue);

        final dayEight = paidExpiry.add(const Duration(days: 8));
        expect(reconciled.effectivelyProAt(dayEight), isFalse);
        expect(reconciled.canUseSyncAt(dayEight), isFalse);
      });

      test('without RevenueCat billing source stays denied', () {
        final reconciled = reconcileWithStoreFree(
          SubscriptionStatus.fromJsonAt(
            expiredPaidRow()..remove('billing_source'),
            now,
          ),
        );

        expect(reconciled.planId, 'free');
        expect(reconciled.expiresAt, isNull);
        expect(reconciled.effectivelyProAt(now), isFalse);
        expect(reconciled.canUseSyncAt(now), isFalse);
        expect(reconciled.canConfirmEntitlementDenialAt(now), isTrue);
      });
    });

    test('generic fresh server-paid without store is unknown', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: const SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          verification: EntitlementVerification.server,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.unknown);
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });

    test('verified server billing grants paid Pro without a store result', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          trialExpiresAt: now.add(const Duration(days: 2)),
          verification: EntitlementVerification.serverBilling,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.planId, 'pro_monthly');
      expect(resolved.effectivelyProAt(now), isTrue);
      expect(resolved.verification, EntitlementVerification.serverBilling);
    });

    test('verified server billing free overrides a stale cached grant', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.serverBilling,
        ),
        cachedStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 100)),
          verification: EntitlementVerification.cached,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.serverBilling);
      expect(resolved.canConfirmEntitlementDenialAt(now), isTrue);
    });

    test('verified server free overrides a contradictory store grant', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.serverBilling,
        ),
        storeStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 100)),
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.serverBilling);
      expect(resolved.canConfirmEntitlementDenialAt(now), isTrue);
    });

    test(
      'newer verified store renewal overrides stale server billing free',
      () {
        final resolved = SubscriptionEntitlementReconciler.reconcileAt(
          serverStatus: SubscriptionStatus.free(
            userId: 'user-1',
            verification: EntitlementVerification.serverBilling,
            verifiedAt: now.subtract(const Duration(minutes: 10)),
          ),
          storeStatus: SubscriptionStatus(
            userId: 'user-1',
            isPro: true,
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.add(const Duration(days: 30)),
            autoRenewEnabled: true,
            verification: EntitlementVerification.store,
            verifiedAt: now,
          ),
          expectedUserId: 'user-1',
          now: now,
        );

        expect(resolved.planId, 'pro_monthly');
        expect(resolved.effectivelyProAt(now), isTrue);
        expect(resolved.verification, EntitlementVerification.reconciled);
      },
    );

    test('newer verified store refund revokes stale server billing Pro', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          autoRenewEnabled: true,
          verification: EntitlementVerification.serverBilling,
          verifiedAt: now.subtract(const Duration(minutes: 10)),
        ),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
          verifiedAt: now,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.reconciled);
      expect(resolved.canConfirmEntitlementDenialAt(now), isTrue);
    });

    test(
      'newer server billing result still outranks an older store result',
      () {
        final resolved = SubscriptionEntitlementReconciler.reconcileAt(
          serverStatus: SubscriptionStatus(
            userId: 'user-1',
            isPro: true,
            planId: 'pro_yearly',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.add(const Duration(days: 200)),
            verification: EntitlementVerification.serverBilling,
            verifiedAt: now,
          ),
          storeStatus: SubscriptionStatus.free(
            userId: 'user-1',
            verification: EntitlementVerification.store,
            verifiedAt: now.subtract(const Duration(minutes: 10)),
          ),
          expectedUserId: 'user-1',
          now: now,
        );

        expect(resolved.effectivelyProAt(now), isTrue);
        expect(resolved.verification, EntitlementVerification.serverBilling);
      },
    );

    test('missing store read preserves verified server billing state', () {
      final server = SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'pro_monthly',
        status: SubscriptionPlanStatus.active,
        expiresAt: now.add(const Duration(days: 30)),
        verification: EntitlementVerification.serverBilling,
        verifiedAt: now.subtract(const Duration(minutes: 10)),
      );

      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: server,
        storeStatus: null,
        cachedStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.cached,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isTrue);
      expect(resolved.verification, EntitlementVerification.serverBilling);
    });

    test('verified server billing cannot cross account boundaries', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-other',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 100)),
          verification: EntitlementVerification.serverBilling,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.unknown);
    });

    test('verified store-paid grants without a server result', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        storeStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isTrue);
      expect(resolved.verification, EntitlementVerification.store);
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });

    test('verified store-free alone is an unknown single-source negative', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.unknown);
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });

    test('generic fresh server-free without store is unknown', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.server,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.unknown);
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });

    test('valid cached paid trial and promo preserve offline continuity', () {
      final cachedStatuses = <SubscriptionStatus>[
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.cached,
        ),
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: now.add(const Duration(days: 2)),
          verification: EntitlementVerification.cached,
        ),
        SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'promo',
          status: SubscriptionPlanStatus.active,
          hasPromoAccess: true,
          promoAccessExpiresAt: now.add(const Duration(days: 5)),
          verification: EntitlementVerification.cached,
        ),
      ];

      for (final cachedStatus in cachedStatuses) {
        final resolved = SubscriptionEntitlementReconciler.reconcileAt(
          cachedStatus: cachedStatus,
          expectedUserId: 'user-1',
          now: now,
        );

        expect(
          resolved.effectivelyProAt(now),
          isTrue,
          reason: cachedStatus.planId,
        );
        expect(resolved.verification, EntitlementVerification.cached);
        expect(resolved.canConfirmEntitlementDenial, isFalse);
      }
    });

    test('signed-out state cannot inherit an account-scoped cached grant', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        cachedStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: EntitlementVerification.cached,
        ),
        expectedUserId: null,
        now: now,
      );

      expect(resolved.userId, isNull);
      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.unknown);
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });

    test('cached free and error-demoted sources cannot confirm denial', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.unknown,
        ),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.unknown,
        ),
        cachedStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.cached,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.effectivelyProAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.unknown);
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });

    test('fresh results from different accounts are never reconciled', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: serverTrial(),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-2',
          verification: EntitlementVerification.store,
        ),
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.verification, isNot(EntitlementVerification.reconciled));
      expect(resolved.canConfirmEntitlementDenial, isFalse);
    });
  });

  group('unified entitlement decisions', () {
    ProviderContainer containerFor(SubscriptionStatus status) {
      final container = ProviderContainer(
        overrides: [
          entitlementNowProvider.overrideWithValue(() => now),
          subscriptionStatusProvider.overrideWith((_) => Stream.value(status)),
          debugProHonoredProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      return container;
    }

    test('offline cached paid access grants Pro and sync', () async {
      final container = containerFor(
        SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 10)),
          verification: EntitlementVerification.cached,
        ),
      );
      await waitForSubscriptionStatus(container);

      expect(
        container.read(entitlementAccessProvider).pro,
        EntitlementDecision.granted,
      );
      expect(
        container.read(entitlementAccessProvider).sync,
        EntitlementDecision.granted,
      );
      expect(container.read(effectiveProProvider), isTrue);
      expect(container.read(syncAccessProvider), isTrue);
    });

    test('offline cached promo access grants Pro and sync', () async {
      final container = containerFor(
        SubscriptionStatus(
          isPro: true,
          planId: 'promo',
          status: SubscriptionPlanStatus.active,
          hasPromoAccess: true,
          promoAccessExpiresAt: now.add(const Duration(days: 10)),
          verification: EntitlementVerification.cached,
        ),
      );
      await waitForSubscriptionStatus(container);

      expect(container.read(effectiveProProvider), isTrue);
      expect(container.read(syncAccessProvider), isTrue);
    });

    test(
      'cached free remains unknown instead of a destructive denial',
      () async {
        final container = containerFor(
          SubscriptionStatus.free(verification: EntitlementVerification.cached),
        );
        await waitForSubscriptionStatus(container);

        expect(
          container.read(entitlementAccessProvider).pro,
          EntitlementDecision.unknown,
        );
        expect(
          container.read(entitlementAccessProvider).sync,
          EntitlementDecision.unknown,
        );
        expect(container.read(effectiveProProvider), isFalse);
        expect(container.read(syncAccessProvider), isFalse);
      },
    );

    test('fresh reconciled free is the only authoritative denial', () async {
      final container = containerFor(
        SubscriptionStatus.free(
          verification: EntitlementVerification.reconciled,
        ),
      );
      await waitForSubscriptionStatus(container);

      expect(
        container.read(entitlementAccessProvider).pro,
        EntitlementDecision.denied,
      );
      expect(
        container.read(entitlementAccessProvider).sync,
        EntitlementDecision.denied,
      );
    });

    test(
      'reload keeps a previous Pro grant while first-load unknown stays gated',
      () async {
        final reload = StateProvider<int>((_) => 0);
        final statusLoads = [
          Completer<SubscriptionStatus>(),
          Completer<SubscriptionStatus>(),
        ];
        final container = ProviderContainer(
          overrides: [
            entitlementNowProvider.overrideWithValue(() => now),
            subscriptionStatusProvider.overrideWith((ref) {
              final generation = ref.watch(reload);
              return Stream.fromFuture(statusLoads[generation].future);
            }),
            debugProHonoredProvider.overrideWithValue(false),
          ],
        );
        addTearDown(container.dispose);

        expect(container.read(effectiveProProvider), isFalse);

        statusLoads.first.complete(
          SubscriptionStatus(
            isPro: true,
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.add(const Duration(days: 10)),
            verification: EntitlementVerification.cached,
          ),
        );
        await waitForSubscriptionStatus(container);
        expect(container.read(effectiveProProvider), isTrue);

        container.read(reload.notifier).state++;

        expect(container.read(subscriptionStatusProvider).isLoading, isTrue);
        expect(container.read(effectiveProProvider), isTrue);
      },
    );
  });
}
