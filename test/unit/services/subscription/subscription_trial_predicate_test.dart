// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

void main() {
  final now = DateTime.utc(2026, 7, 18, 12);

  group('active trial predicate', () {
    final cases =
        <
          ({
            String planId,
            SubscriptionPlanStatus status,
            DateTime? expiresAt,
            bool expected,
          })
        >[
          (
            planId: 'trial',
            status: SubscriptionPlanStatus.active,
            expiresAt: null,
            expected: true,
          ),
          (
            planId: 'trial',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.add(const Duration(days: 1)),
            expected: true,
          ),
          (
            planId: 'trial',
            status: SubscriptionPlanStatus.active,
            expiresAt: now,
            expected: false,
          ),
          (
            planId: 'trial',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.subtract(const Duration(seconds: 1)),
            expected: false,
          ),
          (
            planId: 'trial',
            status: SubscriptionPlanStatus.none,
            expiresAt: null,
            expected: false,
          ),
          (
            planId: 'trial',
            status: SubscriptionPlanStatus.cancelled,
            expiresAt: now.add(const Duration(days: 1)),
            expected: false,
          ),
          (
            planId: 'free',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.add(const Duration(days: 1)),
            expected: false,
          ),
          (
            planId: 'pro_monthly',
            status: SubscriptionPlanStatus.active,
            expiresAt: now.add(const Duration(days: 1)),
            expected: false,
          ),
        ];

    for (final testCase in cases) {
      test('${testCase.planId}/${testCase.status.name}/'
          '${testCase.expiresAt?.toIso8601String() ?? 'no-expiry'}', () {
        final subscription = SubscriptionStatus(
          isPro: false,
          planId: testCase.planId,
          status: testCase.status,
          trialExpiresAt: testCase.expiresAt,
        );

        expect(subscription.isInTrialAt(now), testCase.expected);
        expect(subscription.effectivelyProAt(now), testCase.expected);
        expect(subscription.canUseSyncAt(now), testCase.expected);
      });
    }

    test('active null-expiry trial has no finite countdown', () {
      const subscription = SubscriptionStatus(
        isPro: false,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
      );

      expect(subscription.isInTrialAt(now), isTrue);
      expect(subscription.trialDaysRemainingAt(now), isNull);
    });
  });

  group('legacy trial row compatibility', () {
    test('normalizes current start_own_trial plan/status shape', () {
      final subscription = SubscriptionStatus.fromJsonAt({
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'trial',
        'status': 'none',
        'trial_started_at': now
            .subtract(const Duration(days: 1))
            .toIso8601String(),
        'trial_expires_at': now.add(const Duration(days: 29)).toIso8601String(),
      }, now);

      expect(subscription.planId, 'trial');
      expect(subscription.status, SubscriptionPlanStatus.active);
      expect(subscription.isPro, isTrue);
      expect(subscription.isInTrialAt(now), isTrue);
    });

    test('normalizes older free/none rows only with bounded trial dates', () {
      final subscription = SubscriptionStatus.fromJsonAt({
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'free',
        'status': 'none',
        'trial_started_at': now
            .subtract(const Duration(days: 1))
            .toIso8601String(),
        'trial_expires_at': now.add(const Duration(days: 29)).toIso8601String(),
      }, now);

      expect(subscription.planId, 'trial');
      expect(subscription.status, SubscriptionPlanStatus.active);
      expect(subscription.effectivelyProAt(now), isTrue);
    });

    test('does not infer a trial from an unrelated future timestamp', () {
      final subscription = SubscriptionStatus.fromJsonAt({
        'user_id': 'user-1',
        'is_pro': false,
        'plan_id': 'free',
        'status': 'none',
        'trial_expires_at': now.add(const Duration(days: 29)).toIso8601String(),
      }, now);

      expect(subscription.planId, 'free');
      expect(subscription.isInTrialAt(now), isFalse);
      expect(subscription.effectivelyProAt(now), isFalse);
    });
  });
}
