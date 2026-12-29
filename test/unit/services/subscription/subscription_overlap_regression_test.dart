// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

void main() {
  final now = DateTime.utc(2030, 8, 1);
  final paidExpiry = now.add(const Duration(days: 300));
  final promoExpiry = now.add(const Duration(days: 1));

  SubscriptionStatus paid(EntitlementVerification verification) =>
      SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'pro_yearly',
        status: SubscriptionPlanStatus.cancelled,
        expiresAt: paidExpiry,
        startedAt: now.subtract(const Duration(days: 65)),
        originalPlatform: 'play_store',
        revenueCatId: 'user-1',
        hasPromoAccess: true,
        promoAccessExpiresAt: promoExpiry,
        verification: verification,
        verifiedAt: now,
      );

  for (final verification in [
    EntitlementVerification.serverBilling,
    EntitlementVerification.cached,
    EntitlementVerification.store,
  ]) {
    test('overlap keeps paid metadata and access from $verification', () {
      final source = paid(verification);
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: verification == EntitlementVerification.serverBilling
            ? source
            : null,
        cachedStatus: verification == EntitlementVerification.cached
            ? source
            : null,
        storeStatus: verification == EntitlementVerification.store
            ? source
            : null,
        expectedUserId: 'user-1',
        now: now,
      );
      expect(resolved.planId, source.planId);
      expect(resolved.status, source.status);
      expect(resolved.expiresAt, paidExpiry);
      expect(resolved.startedAt, source.startedAt);
      expect(resolved.originalPlatform, source.originalPlatform);
      expect(resolved.revenueCatId, source.revenueCatId);
      expect(resolved.verifiedAt, source.verifiedAt);
      expect(resolved.promoAccessExpiresAt, promoExpiry);
      expect(
        SubscriptionActionSource.fromStatus(resolved),
        SubscriptionActionSource.fromStatus(source),
      );
      final afterPromoGrace = promoExpiry.add(const Duration(days: 8));
      expect(resolved.effectivelyProAt(afterPromoGrace), isTrue);
      expect(resolved.canUseSyncAt(afterPromoGrace), isTrue);
      expect(resolved.toCacheCompanion().planId.value, 'pro_yearly');
      expect(resolved.toCacheCompanion().expiresAt.value, paidExpiry);
    });
  }

  test('verified lapsed paid metadata survives a longer promotion', () {
    final source = paid(EntitlementVerification.serverBilling).copyWith(
      expiresAt: now.subtract(const Duration(days: 10)),
      autoRenewEnabled: true,
    );
    final resolved = SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: source,
      expectedUserId: 'user-1',
      now: now,
    );
    expect(resolved.planId, 'pro_yearly');
    expect(resolved.autoRenewEnabled, isTrue);
    expect(resolved.effectivelyProAt(now), isTrue);
    expect(resolved.canConfirmEntitlementDenialAt(now), isFalse);
    expect(
      resolved.canUseSyncAt(promoExpiry.add(const Duration(days: 6))),
      isTrue,
    );
    expect(
      resolved.canUseSyncAt(promoExpiry.add(const Duration(days: 7))),
      isFalse,
    );
  });

  test('a newer paid refund preserves the independent server promotion', () {
    final resolved = SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: paid(EntitlementVerification.serverBilling),
      storeStatus: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.store,
        verifiedAt: now.add(const Duration(minutes: 1)),
      ),
      expectedUserId: 'user-1',
      now: now,
    );
    expect(resolved.isActivePaidAt(now), isFalse);
    expect(resolved.expiresAt, isNull);
    expect(resolved.hasValidPromoAccessAt(now), isTrue);
    expect(resolved.effectivelyProAt(now), isTrue);
    expect(resolved.canUseSyncAt(now), isTrue);
    expect(
      resolved.canUseSyncAt(promoExpiry.add(const Duration(days: 8))),
      isFalse,
    );
  });

  test('trial reconciliation retains a longer independent promotion', () {
    final resolved = SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: now.add(const Duration(hours: 1)),
        hasPromoAccess: true,
        promoAccessExpiresAt: promoExpiry,
        verification: EntitlementVerification.server,
      ),
      expectedUserId: 'user-1',
      now: now,
    );
    expect(resolved.hasPromoAccess, isTrue);
    expect(resolved.canUseSyncAt(now.add(const Duration(hours: 2))), isTrue);
  });

  test('a promotion does not verify legacy paid metadata', () {
    final resolved = SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: paid(EntitlementVerification.server),
      storeStatus: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.store,
      ),
      expectedUserId: 'user-1',
      now: now,
    );
    expect(resolved.planId, 'promo');
    expect(resolved.expiresAt, isNull);
    expect(resolved.effectivelyProAt(now), isTrue);
    expect(
      resolved.canUseSyncAt(promoExpiry.add(const Duration(days: 8))),
      isFalse,
    );
  });

  group('a promotion never shortens a trusted cached paid term', () {
    // chatapp-nuihj: the cache holds the paid term; the server row is legacy.
    final cachedPaid = SubscriptionStatus.fromCacheAt(
      SubscriptionCacheData(
        id: 1,
        userId: 'user-1',
        isPro: true,
        planId: 'pro_yearly',
        status: SubscriptionPlanStatus.active,
        expiresAt: paidExpiry,
        cachedAt: now,
      ),
      now,
    );

    test('without a fresh store, access and cache keep the paid end', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: paid(EntitlementVerification.server),
        cachedStatus: cachedPaid,
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.planId, 'pro_yearly');
      expect(resolved.expiresAt, paidExpiry);
      expect(resolved.verification, EntitlementVerification.cached);
      expect(resolved.canConfirmEntitlementDenialAt(now), isFalse);
      expect(resolved.hasValidPromoAccessAt(now), isTrue);
      expect(resolved.promoAccessExpiresAt, promoExpiry);
      final afterPromoGrace = promoExpiry.add(const Duration(days: 8));
      expect(resolved.effectivelyProAt(afterPromoGrace), isTrue);
      expect(resolved.canUseSyncAt(afterPromoGrace), isTrue);
      expect(resolved.isInSyncGracePeriodAt(afterPromoGrace), isFalse);
      expect(resolved.toCacheCompanion().planId.value, 'pro_yearly');
      expect(resolved.toCacheCompanion().expiresAt.value, paidExpiry);
    });

    // The server row knows only the promotion (webhook lag, store-only buy).
    SubscriptionStatus promoOnlyServerUntil(DateTime? end) =>
        SubscriptionStatus.fromJsonAt({
          'user_id': 'user-1',
          'is_pro': false,
          'plan_id': 'free',
          'status': 'none',
          'has_promo_access': true,
          'promo_access_reason': 'beta_tester',
          'promo_access_expires_at': end?.toIso8601String(),
        }, now);
    final promoOnlyServer = promoOnlyServerUntil(promoExpiry);

    test('a promotion-only server row keeps the paid end too', () {
      expect(promoOnlyServer.verification, EntitlementVerification.server);
      expect(promoOnlyServer.planId, 'promo');

      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: promoOnlyServer,
        cachedStatus: cachedPaid,
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.planId, 'pro_yearly');
      expect(resolved.expiresAt, paidExpiry);
      expect(resolved.verification, EntitlementVerification.cached);
      expect(resolved.promoAccessExpiresAt, promoExpiry);
      final afterPromoGrace = promoExpiry.add(const Duration(days: 8));
      expect(resolved.effectivelyProAt(afterPromoGrace), isTrue);
      expect(resolved.canUseSyncAt(afterPromoGrace), isTrue);
      expect(resolved.isInSyncGracePeriodAt(afterPromoGrace), isFalse);
      expect(resolved.toCacheCompanion().planId.value, 'pro_yearly');
      expect(resolved.toCacheCompanion().expiresAt.value, paidExpiry);
    });

    test('another account or a shorter term is never kept', () {
      SubscriptionStatus? union(
        SubscriptionStatus cached, {
        bool openEnded = false,
      }) => SubscriptionEntitlementReconciler.promoWithLongerCachedPaidTermAt(
        server: promoOnlyServerUntil(openEnded ? null : promoExpiry),
        cachedPaid: cached,
        now: now,
      );

      expect(union(cachedPaid), isNotNull);
      expect(union(cachedPaid.copyWith(userId: 'user-2')), isNull);
      expect(
        union(
          cachedPaid.copyWith(
            expiresAt: promoExpiry.subtract(const Duration(hours: 1)),
          ),
        ),
        isNull,
      );
      expect(
        union(
          cachedPaid.copyWith(verification: EntitlementVerification.server),
        ),
        isNull,
      );
      // An open-ended promotion is never outlasted.
      expect(union(cachedPaid, openEnded: true), isNull);
    });

    test('a fresh store denial still outranks the cached paid term', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: paid(EntitlementVerification.server),
        storeStatus: SubscriptionStatus.free(
          userId: 'user-1',
          verification: EntitlementVerification.store,
        ),
        cachedStatus: cachedPaid,
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.planId, 'promo');
      expect(resolved.isActivePaidAt(now), isFalse);
      expect(
        resolved.canUseSyncAt(promoExpiry.add(const Duration(days: 8))),
        isFalse,
      );
    });

    test('verified server billing still outranks the cached paid term', () {
      final resolved = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'promo',
          status: SubscriptionPlanStatus.active,
          hasPromoAccess: true,
          promoAccessExpiresAt: promoExpiry,
          verification: EntitlementVerification.serverBilling,
          verifiedAt: now,
        ),
        cachedStatus: cachedPaid,
        expectedUserId: 'user-1',
        now: now,
      );

      expect(resolved.planId, 'promo');
      expect(resolved.isActivePaidAt(now), isFalse);
      expect(resolved.verification, EntitlementVerification.serverBilling);
    });
  });
}
