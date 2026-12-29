// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/revenuecat_product_catalog.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';

void main() {
  group('SubscriptionStatus', () {
    group('factory constructors', () {
      test('free() creates a free subscription', () {
        final status = SubscriptionStatus.free(userId: 'user1');
        expect(status.isPro, isFalse);
        expect(status.planId, 'free');
        expect(status.status, SubscriptionPlanStatus.none);
        expect(status.userId, 'user1');
        expect(status.verification, EntitlementVerification.unknown);
      });

      test('free() works without userId', () {
        final status = SubscriptionStatus.free();
        expect(status.userId, isNull);
        expect(status.isPro, isFalse);
      });
    });

    group('fromJson', () {
      test('parses paid pro subscription', () {
        final json = {
          'user_id': 'u1',
          'is_pro': true,
          'plan_id': 'pro_monthly',
          'status': 'active',
          'subscription_expires_at': '2099-12-31T23:59:59Z',
          'auto_renew_enabled': true,
        };
        final status = SubscriptionStatus.fromJson(json);
        expect(status.isPro, isTrue);
        expect(status.planId, 'pro_monthly');
        expect(status.status, SubscriptionPlanStatus.active);
        expect(status.autoRenewEnabled, isTrue);
        expect(status.verification, EntitlementVerification.server);
      });

      test('trusts an exact production RevenueCat paid server row', () {
        final now = DateTime.utc(2026, 7, 19, 12);
        final status = SubscriptionStatus.fromJsonAt({
          'user_id': 'u1',
          'is_pro': true,
          'plan_id': 'pro_monthly',
          'status': 'cancelled',
          'subscription_expires_at': now
              .add(const Duration(days: 20))
              .toIso8601String(),
          'billing_source': 'revenuecat',
          'billing_verified_at': now.toIso8601String(),
          'revenuecat_environment': 'production',
          'revenuecat_product_id':
              RevenueCatProductCatalog.androidMonthlyProductId,
          'revenuecat_entitlement_id': 'UnboundChat Pro',
          'revenuecat_observed_at_ms': now.millisecondsSinceEpoch,
        }, now);

        expect(status.effectivelyProAt(now), isTrue);
        expect(status.verification, EntitlementVerification.serverBilling);
        expect(status.verifiedAt, now);
        expect(status.canConfirmEntitlementDenialAt(now), isTrue);
      });

      test('trusts only a fresh well-formed RevenueCat free server row', () {
        final now = DateTime.utc(2026, 7, 19, 12);
        Map<String, dynamic> freeRow(DateTime verifiedAt) => {
          'user_id': 'u1',
          'is_pro': false,
          'plan_id': 'free',
          'status': 'none',
          'billing_source': 'revenuecat',
          'billing_verified_at': verifiedAt.toIso8601String(),
          'revenuecat_environment': 'production',
          'revenuecat_product_id': null,
          'revenuecat_entitlement_id': null,
          'revenuecat_observed_at_ms': now.millisecondsSinceEpoch,
        };

        final fresh = SubscriptionStatus.fromJsonAt(freeRow(now), now);
        final stale = SubscriptionStatus.fromJsonAt(
          freeRow(now.subtract(const Duration(hours: 25))),
          now,
        );

        expect(fresh.verification, EntitlementVerification.serverBilling);
        expect(fresh.canConfirmEntitlementDenialAt(now), isTrue);
        expect(stale.verification, EntitlementVerification.server);
        expect(stale.canConfirmEntitlementDenialAt(now), isFalse);
      });

      test('verified expired billing preserves bounded grace', () {
        final now = DateTime.utc(2026, 7, 19, 12);
        final status = SubscriptionStatus.fromJsonAt({
          'user_id': 'u1',
          'is_pro': false,
          'plan_id': 'free',
          'status': 'expired',
          'subscription_expires_at': now
              .subtract(const Duration(days: 1))
              .toIso8601String(),
          'billing_source': 'revenuecat',
          'billing_verified_at': now.toIso8601String(),
          'revenuecat_environment': 'production',
          'revenuecat_product_id':
              RevenueCatProductCatalog.androidMonthlyProductId,
          'revenuecat_entitlement_id': 'UnboundChat Pro',
          'revenuecat_observed_at_ms': now.millisecondsSinceEpoch,
        }, now);

        expect(status.verification, EntitlementVerification.serverBilling);
        expect(status.effectivelyProAt(now), isTrue);
        expect(status.canUseSyncAt(now), isTrue);
      });

      test('does not trust incomplete or sandbox billing provenance', () {
        final now = DateTime.utc(2026, 7, 19, 12);
        final base = <String, dynamic>{
          'user_id': 'u1',
          'is_pro': true,
          'plan_id': 'pro_yearly',
          'status': 'active',
          'subscription_expires_at': now
              .add(const Duration(days: 200))
              .toIso8601String(),
          'billing_source': 'revenuecat',
          'billing_verified_at': now.toIso8601String(),
          'revenuecat_environment': 'production',
          'revenuecat_product_id':
              RevenueCatProductCatalog.androidYearlyProductId,
          'revenuecat_entitlement_id': 'UnboundChat Pro',
          'revenuecat_observed_at_ms': now.millisecondsSinceEpoch,
        };

        final incomplete = SubscriptionStatus.fromJsonAt({
          ...base,
          'revenuecat_entitlement_id': null,
        }, now);
        final sandbox = SubscriptionStatus.fromJsonAt({
          ...base,
          'revenuecat_environment': 'sandbox',
        }, now);
        final inconsistentFree = SubscriptionStatus.fromJsonAt({
          ...base,
          'is_pro': false,
          'plan_id': 'free',
          'status': 'none',
          'subscription_expires_at': null,
        }, now);

        expect(incomplete.verification, EntitlementVerification.server);
        expect(sandbox.verification, EntitlementVerification.server);
        expect(inconsistentFree.verification, EntitlementVerification.server);
      });

      test('parses free user', () {
        final json = {
          'user_id': 'u2',
          'is_pro': false,
          'plan_id': 'free',
          'status': 'none',
        };
        final status = SubscriptionStatus.fromJson(json);
        expect(status.isPro, isFalse);
        expect(status.planId, 'free');
      });

      test('parses promo access', () {
        final json = {
          'user_id': 'u3',
          'is_pro': false,
          'has_promo_access': true,
          'promo_access_reason': 'beta_tester',
          'plan_id': 'free',
          'status': 'none',
        };
        final status = SubscriptionStatus.fromJson(json);
        expect(status.isPro, isTrue);
        expect(status.planId, 'promo');
        expect(status.hasPromoAccess, isTrue);
      });

      test('expired promo is not pro', () {
        final json = {
          'user_id': 'u4',
          'is_pro': false,
          'has_promo_access': true,
          'promo_access_expires_at': DateTime.now()
              .subtract(const Duration(days: 1))
              .toIso8601String(),
          'plan_id': 'free',
          'status': 'none',
        };
        final status = SubscriptionStatus.fromJson(json);
        expect(status.isPro, isFalse);
        expect(status.hasPromoAccess, isFalse);
      });

      test('repeated finite free/none trial parsing stays active without '
          'a degraded diagnostic', () async {
        final now = DateTime.utc(2026, 8, 3, 12);
        final logger = AppLogger.instance;
        final logLines = <String>[];
        logger.installSessionSink(logLines.add);
        addTearDown(logger.clearSessionSink);
        final json = {
          'user_id': 'u5',
          'is_pro': false,
          'has_promo_access': false,
          'plan_id': 'free',
          'status': 'none',
          'trial_started_at': now
              .subtract(const Duration(days: 1))
              .toIso8601String(),
          'trial_expires_at': now
              .add(const Duration(days: 6))
              .toIso8601String(),
        };
        final statuses = List.generate(
          5,
          (_) => SubscriptionStatus.fromJsonAt(json, now),
        );
        await Future<void>.delayed(Duration.zero);

        for (final status in statuses) {
          expect(status.isPro, isTrue);
          expect(status.planId, 'trial');
          expect(status.status, SubscriptionPlanStatus.active);
          expect(status.isInTrialAt(now), isTrue);
          expect(status.hasLegacyTrialDegradation, isFalse);
        }
        expect(
          logLines.where(
            (line) =>
                line.contains(LogEvents.subscriptionLegacyTrialDegraded.id),
          ),
          isEmpty,
        );
      });

      test('normalizes a legacy active trial with no expiry', () {
        final status = SubscriptionStatus.fromJson({
          'user_id': 'u5',
          'is_pro': false,
          'has_promo_access': false,
          'plan_id': 'trial',
          'status': 'none',
          'trial_started_at': DateTime.now()
              .subtract(const Duration(days: 1))
              .toIso8601String(),
          'trial_expires_at': null,
        });

        expect(status.isPro, isTrue);
        expect(status.planId, 'trial');
        expect(status.status, SubscriptionPlanStatus.active);
        expect(status.isInTrial, isTrue);
      });

      test('flags open-ended free/none trial without changing entitlement', () {
        final now = DateTime.utc(2026, 8, 3, 12);
        final status = SubscriptionStatus.fromJsonAt({
          'user_id': 'u5',
          'is_pro': false,
          'has_promo_access': false,
          'plan_id': 'free',
          'status': 'none',
          'trial_started_at': now
              .subtract(const Duration(days: 1))
              .toIso8601String(),
          'trial_expires_at': null,
        }, now);

        expect(status.hasLegacyTrialDegradation, isTrue);
        expect(status.isPro, isTrue);
        expect(status.planId, 'trial');
        expect(status.status, SubscriptionPlanStatus.active);
        expect(status.isInTrialAt(now), isTrue);
      });

      test('expired trial is not pro', () {
        final json = {
          'user_id': 'u6',
          'is_pro': false,
          'has_promo_access': false,
          'plan_id': 'free',
          'status': 'none',
          'trial_started_at': DateTime.now()
              .subtract(const Duration(days: 10))
              .toIso8601String(),
          'trial_expires_at': DateTime.now()
              .subtract(const Duration(days: 3))
              .toIso8601String(),
        };
        final status = SubscriptionStatus.fromJson(json);
        expect(status.isPro, isFalse);
        expect(status.isInTrial, isFalse);
      });

      test('parses all status strings', () {
        for (final pair in [
          ('active', SubscriptionPlanStatus.active),
          ('cancelled', SubscriptionPlanStatus.cancelled),
          ('expired', SubscriptionPlanStatus.expired),
          ('grace_period', SubscriptionPlanStatus.gracePeriod),
          ('unknown', SubscriptionPlanStatus.none),
          (null, SubscriptionPlanStatus.none),
        ]) {
          final json = {
            'is_pro': true,
            'plan_id': 'pro_monthly',
            'status': pair.$1,
          };
          final status = SubscriptionStatus.fromJson(json);
          expect(
            status.status,
            pair.$2,
            reason: 'status "${pair.$1}" should map to ${pair.$2}',
          );
        }
      });
    });

    group('grace period logic', () {
      test('daysSinceExpiration is null for non-expired subscription', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: DateTime.now().add(const Duration(days: 30)),
        );
        expect(status.daysSinceExpiration, isNull);
      });

      test('daysSinceExpiration returns 0 on expiration day', () {
        // Use a time slightly in the past so isBefore(DateTime.now())
        // is true at evaluation time
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(minutes: 1)),
        );
        expect(status.daysSinceExpiration, 0);
      });

      test('isInGeneralGracePeriod true within 3 days', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 2)),
        );
        expect(status.isInGeneralGracePeriod, isTrue);
        expect(status.generalGracePeriodRemaining, greaterThan(0));
      });

      test('isInGeneralGracePeriod false after 3 days', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 5)),
        );
        expect(status.isInGeneralGracePeriod, isFalse);
        expect(status.generalGracePeriodRemaining, isNull);
      });

      test('isInSyncGracePeriod true within 7 days', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 5)),
        );
        expect(status.isInSyncGracePeriod, isTrue);
        expect(status.syncGracePeriodRemaining, greaterThan(0));
      });

      test('isInSyncGracePeriod false after 7 days', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 10)),
        );
        expect(status.isInSyncGracePeriod, isFalse);
        expect(status.syncGracePeriodRemaining, isNull);
      });

      test('syncGracePeriodTimeRemaining returns Duration', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 3)),
        );
        final remaining = status.syncGracePeriodTimeRemaining;
        expect(remaining, isNotNull);
        expect(remaining!.inDays, greaterThanOrEqualTo(3));
      });

      test('syncGracePeriodTimeRemaining null when not expired', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: DateTime.now().add(const Duration(days: 30)),
        );
        expect(status.syncGracePeriodTimeRemaining, isNull);
      });
    });

    group('destructive denial freshness', () {
      final now = DateTime.utc(2030, 8, 10, 12);
      final lapsed = now.subtract(const Duration(days: 4));

      test('stale auto-renewing paid status cannot confirm denial', () {
        final status = SubscriptionStatus(
          userId: 'user-1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: lapsed,
          autoRenewEnabled: true,
          verification: EntitlementVerification.reconciled,
        );

        expect(status.effectivelyProAt(now), isFalse);
        expect(status.canConfirmEntitlementDenialAt(now), isFalse);
      });

      test('non-renewing paid and fixed grants still confirm denial', () {
        final statuses = [
          SubscriptionStatus(
            userId: 'user-1',
            isPro: false,
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.cancelled,
            expiresAt: lapsed,
            verification: EntitlementVerification.reconciled,
          ),
          SubscriptionStatus(
            userId: 'user-1',
            isPro: false,
            planId: 'trial',
            status: SubscriptionPlanStatus.expired,
            trialExpiresAt: lapsed,
            verification: EntitlementVerification.reconciled,
          ),
          SubscriptionStatus(
            userId: 'user-1',
            isPro: false,
            planId: 'promo',
            status: SubscriptionPlanStatus.expired,
            promoAccessExpiresAt: lapsed,
            verification: EntitlementVerification.reconciled,
          ),
          SubscriptionStatus.free(
            userId: 'user-1',
            verification: EntitlementVerification.reconciled,
          ),
        ];

        for (final status in statuses) {
          expect(
            status.canConfirmEntitlementDenialAt(now),
            isTrue,
            reason: status.planId,
          );
        }
      });
    });

    group('effectivelyPro matrix', () {
      test('active paid is effectivelyPro', () {
        const status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
        );
        expect(status.effectivelyPro, isTrue);
      });

      test('cancelled but isPro is effectivelyPro', () {
        const status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.cancelled,
        );
        expect(status.effectivelyPro, isTrue);
      });

      test('promo access is effectivelyPro', () {
        const status = SubscriptionStatus(
          isPro: false,
          planId: 'promo',
          status: SubscriptionPlanStatus.none,
          hasPromoAccess: true,
        );
        expect(status.effectivelyPro, isTrue);
      });

      test('active trial is effectivelyPro', () {
        final status = SubscriptionStatus(
          isPro: false,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: DateTime.now().add(const Duration(days: 5)),
        );
        expect(status.effectivelyPro, isTrue);
      });

      test('in general grace period is effectivelyPro', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 1)),
        );
        expect(status.effectivelyPro, isTrue);
      });

      test('expired beyond grace period is NOT effectivelyPro', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 10)),
        );
        expect(status.effectivelyPro, isFalse);
      });

      test('free user is NOT effectivelyPro', () {
        final status = SubscriptionStatus.free();
        expect(status.effectivelyPro, isFalse);
      });
    });

    group('canUseSync matrix', () {
      test('active paid can sync', () {
        const status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
        );
        expect(status.canUseSync, isTrue);
      });

      test('in sync grace period (day 5) can sync', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 5)),
        );
        expect(status.canUseSync, isTrue);
      });

      test('beyond sync grace period (day 10) cannot sync', () {
        final status = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
          expiresAt: DateTime.now().subtract(const Duration(days: 10)),
        );
        expect(status.canUseSync, isFalse);
      });

      test('trial user can sync', () {
        final status = SubscriptionStatus(
          isPro: false,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: DateTime.now().add(const Duration(days: 5)),
        );
        expect(status.canUseSync, isTrue);
      });

      test('free user cannot sync', () {
        final status = SubscriptionStatus.free();
        expect(status.canUseSync, isFalse);
      });
    });

    group('display names', () {
      test('planDisplayName for each plan type', () {
        expect(
          const SubscriptionStatus(
            isPro: true,
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.active,
          ).planDisplayName,
          'Pro Monthly',
        );
        expect(
          const SubscriptionStatus(
            isPro: true,
            planId: 'pro_yearly',
            status: SubscriptionPlanStatus.active,
          ).planDisplayName,
          'Pro Yearly',
        );
        expect(
          const SubscriptionStatus(
            isPro: false,
            planId: 'free',
            status: SubscriptionPlanStatus.none,
          ).planDisplayName,
          'Free',
        );
        expect(
          const SubscriptionStatus(
            isPro: true,
            planId: 'promo',
            status: SubscriptionPlanStatus.active,
            promoAccessReason: 'beta_tester',
          ).planDisplayName,
          'Pro (Beta Tester)',
        );
        expect(
          const SubscriptionStatus(
            isPro: true,
            planId: 'trial',
            status: SubscriptionPlanStatus.active,
          ).planDisplayName,
          'Pro (Free Trial)',
        );
      });

      test('statusDisplayName for each status', () {
        for (final pair in [
          (SubscriptionPlanStatus.active, 'Active'),
          (SubscriptionPlanStatus.cancelled, 'Cancelled'),
          (SubscriptionPlanStatus.expired, 'Expired'),
          (SubscriptionPlanStatus.gracePeriod, 'Grace Period'),
          (SubscriptionPlanStatus.none, 'Free'),
        ]) {
          final status = SubscriptionStatus(
            isPro: false,
            planId: 'free',
            status: pair.$1,
          );
          expect(status.statusDisplayName, pair.$2);
        }
      });
    });

    group('toJson roundtrip', () {
      test('toJson produces expected keys', () {
        const status = SubscriptionStatus(
          userId: 'u1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          autoRenewEnabled: true,
        );
        final json = status.toJson();
        expect(json['user_id'], 'u1');
        expect(json['is_pro'], true);
        expect(json['plan_id'], 'pro_monthly');
        expect(json['status'], 'active');
        expect(json['auto_renew_enabled'], true);
      });
    });

    group('trial properties', () {
      test('isInTrial true when trial not expired', () {
        final status = SubscriptionStatus(
          isPro: false,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: DateTime.now().add(const Duration(days: 5)),
        );
        expect(status.isInTrial, isTrue);
        expect(status.trialDaysRemaining, greaterThanOrEqualTo(4));
      });

      test('isInTrial false when trial expired', () {
        final status = SubscriptionStatus(
          isPro: false,
          planId: 'trial',
          status: SubscriptionPlanStatus.active,
          trialExpiresAt: DateTime.now().subtract(const Duration(days: 1)),
        );
        expect(status.isInTrial, isFalse);
        expect(status.trialDaysRemaining, isNull);
      });

      test('hasUsedTrial', () {
        final status = SubscriptionStatus(
          isPro: false,
          planId: 'free',
          status: SubscriptionPlanStatus.none,
          trialStartedAt: DateTime.now().subtract(const Duration(days: 10)),
        );
        expect(status.hasUsedTrial, isTrue);
      });

      test('hasUsedTrial false when never started', () {
        final status = SubscriptionStatus.free();
        expect(status.hasUsedTrial, isFalse);
      });
    });

    group('boolean properties', () {
      test('isActivePaid', () {
        const active = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
        );
        expect(active.isActivePaid, isTrue);

        final free = SubscriptionStatus.free();
        expect(free.isActivePaid, isFalse);
      });

      test('isExpired', () {
        const expired = SubscriptionStatus(
          isPro: false,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.expired,
        );
        expect(expired.isExpired, isTrue);
      });

      test('isCancelled', () {
        const cancelled = SubscriptionStatus(
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.cancelled,
        );
        expect(cancelled.isCancelled, isTrue);
      });
    });

    group('equality and copyWith', () {
      test('equal instances are equal', () {
        const a = SubscriptionStatus(
          userId: 'u1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
        );
        const b = SubscriptionStatus(
          userId: 'u1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
        );
        expect(a, equals(b));
        expect(a.hashCode, equals(b.hashCode));
      });

      test('equality and hash include every immutable status field', () {
        final base = SubscriptionStatus(
          userId: 'u1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
          expiresAt: DateTime.utc(2026, 8, 1),
          startedAt: DateTime.utc(2026, 7, 1),
          autoRenewEnabled: true,
          originalPlatform: 'play_store',
          revenueCatId: 'rc-u1',
          hasPromoAccess: true,
          promoAccessReason: 'reviewer',
          promoAccessExpiresAt: DateTime.utc(2026, 9, 1),
          trialStartedAt: DateTime.utc(2026, 6, 1),
          trialExpiresAt: DateTime.utc(2026, 6, 8),
          trialPlatform: 'supabase',
          verification: EntitlementVerification.reconciled,
          verifiedAt: DateTime.utc(2026, 7, 20),
        );
        final variants = <String, SubscriptionStatus>{
          'userId': base.copyWith(userId: 'u2'),
          'isPro': base.copyWith(isPro: false),
          'planId': base.copyWith(planId: 'pro_yearly'),
          'status': base.copyWith(status: SubscriptionPlanStatus.cancelled),
          'expiresAt': base.copyWith(expiresAt: DateTime.utc(2026, 8, 2)),
          'startedAt': base.copyWith(startedAt: DateTime.utc(2026, 7, 2)),
          'autoRenewEnabled': base.copyWith(autoRenewEnabled: false),
          'originalPlatform': base.copyWith(originalPlatform: 'app_store'),
          'revenueCatId': base.copyWith(revenueCatId: 'rc-u2'),
          'hasPromoAccess': base.copyWith(hasPromoAccess: false),
          'promoAccessReason': base.copyWith(promoAccessReason: 'friend'),
          'promoAccessExpiresAt': base.copyWith(
            promoAccessExpiresAt: DateTime.utc(2026, 9, 2),
          ),
          'trialStartedAt': base.copyWith(
            trialStartedAt: DateTime.utc(2026, 6, 2),
          ),
          'trialExpiresAt': base.copyWith(
            trialExpiresAt: DateTime.utc(2026, 6, 9),
          ),
          'trialPlatform': base.copyWith(trialPlatform: 'play_store'),
          'hasLegacyTrialDegradation': base.copyWith(
            hasLegacyTrialDegradation: true,
          ),
          'verification': base.copyWith(
            verification: EntitlementVerification.store,
          ),
          'verifiedAt': base.copyWith(verifiedAt: DateTime.utc(2026, 7, 21)),
        };

        for (final entry in variants.entries) {
          expect(entry.value, isNot(equals(base)), reason: entry.key);
          expect(
            entry.value.hashCode,
            isNot(equals(base.hashCode)),
            reason: entry.key,
          );
        }
      });

      test('copyWith changes specified fields', () {
        const original = SubscriptionStatus(
          userId: 'u1',
          isPro: true,
          planId: 'pro_monthly',
          status: SubscriptionPlanStatus.active,
        );
        final copy = original.copyWith(isPro: false, planId: 'free');
        expect(copy.isPro, isFalse);
        expect(copy.planId, 'free');
        expect(copy.userId, 'u1'); // unchanged
      });
    });
  });

  group('grant union and the grace anchor', () {
    // A manual beta-tester grant with no end on an account whose Play term
    // ended two days earlier, read back fresh by the server.
    final now = DateTime.utc(2026, 11, 15, 12);
    final storeExpiry = DateTime.utc(2026, 11, 13, 12);

    Map<String, dynamic> grantRow(
      DateTime verifiedAt, {
      DateTime? promoExpiresAt,
    }) => {
      'user_id': 'user-1',
      'revenuecat_app_user_id': r'$RCAnonymousID:x',
      'plan_id': 'free',
      'is_pro': false,
      'status': 'expired',
      'subscription_started_at': null,
      'subscription_expires_at': storeExpiry.toIso8601String(),
      'auto_renew_enabled': false,
      'original_purchase_platform': 'play_store',
      'billing_source': 'revenuecat',
      'billing_verified_at': verifiedAt.toIso8601String(),
      'revenuecat_product_id': RevenueCatProductCatalog.androidYearlyProductId,
      'revenuecat_entitlement_id': RevenueCatProductCatalog.entitlementId,
      'revenuecat_environment': 'production',
      'revenuecat_observed_at_ms': verifiedAt.millisecondsSinceEpoch,
      'has_promo_access': true,
      'promo_access_reason': 'beta_tester',
      'promo_access_expires_at': promoExpiresAt?.toIso8601String(),
    };

    SubscriptionStatus reconcile(
      Map<String, dynamic> row,
      DateTime at, {
      SubscriptionStatus? cached,
    }) => SubscriptionEntitlementReconciler.reconcileAt(
      serverStatus: SubscriptionStatus.fromJsonAt(row, at),
      storeStatus: SubscriptionStatus.free(
        userId: 'user-1',
        verification: EntitlementVerification.store,
        verifiedAt: at,
      ),
      cachedStatus: cached,
      expectedUserId: 'user-1',
      now: at,
    );

    SubscriptionCacheData cacheRow(SubscriptionStatus status, DateTime at) {
      final companion = status.toCacheCompanion();
      return SubscriptionCacheData(
        id: 1,
        userId: companion.userId.value,
        isPro: companion.isPro.value,
        planId: companion.planId.value,
        status: companion.status.value,
        expiresAt: companion.expiresAt.value,
        cachedAt: at,
        trialStartedAt: companion.trialStartedAt.value,
        trialExpiresAt: companion.trialExpiresAt.value,
      );
    }

    void expectNoGrace(SubscriptionStatus status, DateTime at) {
      expect(status.isInGeneralGracePeriodAt(at), isFalse);
      expect(status.isInSyncGracePeriodAt(at), isFalse);
      expect(status.generalGracePeriodRemainingAt(at), isNull);
      expect(status.syncGracePeriodRemainingAt(at), isNull);
      expect(status.syncGracePeriodTimeRemainingAt(at), isNull);
      expect(status.daysSinceExpirationAt(at), isNull);
    }

    test('open-ended promo after store expiry is not in grace', () {
      final server = SubscriptionStatus.fromJsonAt(grantRow(now), now);
      expect(server.verification, EntitlementVerification.serverBilling);

      final reconciled = reconcile(grantRow(now), now);

      expect(reconciled.planId, 'promo');
      expect(reconciled.effectivelyProAt(now), isTrue);
      expect(reconciled.canUseSyncAt(now), isTrue);
      expect(
        SubscriptionActionSource.fromStatus(reconciled),
        SubscriptionActionSource.grant,
      );
      expectNoGrace(reconciled, now);
      expectNoGrace(reconciled, now.add(const Duration(days: 30)));
    });

    test('grace starts when the promo ends after the store term', () {
      final promoEnd = DateTime.utc(2026, 11, 20, 12);
      final dayAfter = promoEnd.add(const Duration(days: 1));
      final whileValid = reconcile(
        grantRow(now, promoExpiresAt: promoEnd),
        now,
      );
      final rereadAfter = reconcile(
        grantRow(dayAfter, promoExpiresAt: promoEnd),
        dayAfter,
      );

      expectNoGrace(whileValid, promoEnd.subtract(const Duration(hours: 1)));
      for (final status in [whileValid, rereadAfter]) {
        expect(status.isInGeneralGracePeriodAt(dayAfter), isTrue);
        expect(status.generalGracePeriodRemainingAt(dayAfter), 2);
        expect(status.isInSyncGracePeriodAt(dayAfter), isTrue);
        expect(status.syncGracePeriodRemainingAt(dayAfter), 6);
        expect(status.effectivelyProAt(dayAfter), isTrue);
        final afterSyncGrace = promoEnd.add(const Duration(days: 7));
        expect(status.canUseSyncAt(afterSyncGrace), isFalse);
      }
    });

    test('open-ended promo survives the cache with a stale billing expiry', () {
      final later = now.add(const Duration(days: 30));
      for (final status in [
        SubscriptionStatus.fromJsonAt(grantRow(now), now),
        reconcile(grantRow(now), now),
      ]) {
        final row = cacheRow(status, now);
        expect(row.planId, 'promo');
        expect(row.isPro, isTrue);
        expect(row.expiresAt, isNull);

        final cached = SubscriptionStatus.fromCacheAt(row, later);
        expect(cached.hasPromoAccess, isTrue);
        expect(cached.promoAccessExpiresAt, isNull);
        expect(cached.effectivelyProAt(later), isTrue);
        expect(cached.canUseSyncAt(later), isTrue);
        expectNoGrace(cached, later);
      }
    });

    test('a finite promo is cached with its own end', () {
      final promoEnd = DateTime.utc(2026, 11, 20, 12);
      final row = cacheRow(
        reconcile(grantRow(now, promoExpiresAt: promoEnd), now),
        now,
      );
      expect(row.planId, 'promo');
      expect(row.expiresAt, promoEnd);
    });

    test('an active account trial suppresses an expired billing anchor', () {
      final server = SubscriptionStatus.fromJsonAt({
        ...grantRow(now),
        'plan_id': 'trial',
        'status': 'active',
        'has_promo_access': false,
        'trial_started_at': now
            .subtract(const Duration(days: 1))
            .toIso8601String(),
        'trial_expires_at': now.add(const Duration(days: 29)).toIso8601String(),
      }, now);
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: server,
        expectedUserId: 'user-1',
        now: now,
      );

      expect(reconciled.planId, 'trial');
      expect(reconciled.expiresAt, storeExpiry);
      expect(reconciled.effectivelyProAt(now), isTrue);
      expectNoGrace(reconciled, now);
    });

    test('an active paid term suppresses an ended promo anchor', () {
      final status = SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'pro_yearly',
        status: SubscriptionPlanStatus.active,
        expiresAt: now.add(const Duration(days: 300)),
        promoAccessExpiresAt: now.subtract(const Duration(days: 1)),
        verification: EntitlementVerification.serverBilling,
      );

      expect(status.effectivelyProAt(now), isTrue);
      expectNoGrace(status, now);
    });

    test('expired paid without other grants keeps its billing grace', () {
      final status = SubscriptionStatus(
        userId: 'user-1',
        isPro: true,
        planId: 'pro_monthly',
        status: SubscriptionPlanStatus.expired,
        expiresAt: now.subtract(const Duration(days: 1)),
        verification: EntitlementVerification.serverBilling,
      );

      expect(status.daysSinceExpirationAt(now), 1);
      expect(status.generalGracePeriodRemainingAt(now), 2);
      expect(status.syncGracePeriodRemainingAt(now), 6);
    });
  });

  group('AppPurchaseResult', () {
    test('PurchaseSuccess holds status', () {
      final status = SubscriptionStatus.free();
      final result = PurchaseSuccess(status);
      expect(result.status, status);
    });

    test('PurchaseFailure holds message and optional errorCode', () {
      const result = PurchaseFailure('Failed', errorCode: 'ERR_001');
      expect(result.message, 'Failed');
      expect(result.errorCode, 'ERR_001');
    });

    test('identity changes are failures, never purchase successes', () {
      const result = PurchaseFailure.identityChanged();
      final shared = SharedSubscriptionActionResult.fromService(result);

      expect(result, isA<PurchaseFailure>());
      expect(result.errorCode, PurchaseFailure.identityChangedErrorCode);
      expect(shared.type, SharedSubscriptionActionResultType.failure);
      expect(shared.identityChanged, isTrue);
    });

    test('PurchaseCancelled is a valid result', () {
      const result = PurchaseCancelled();
      expect(result, isA<AppPurchaseResult>());
    });
  });
}
