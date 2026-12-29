// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/entitlement_clock.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('subscription entitlement boundaries', () {
    test('uses exact subscription grace boundaries', () {
      final expiry = DateTime(2026, 8, 1, 12);
      final status = SubscriptionStatus(
        isPro: true,
        planId: 'pro_monthly',
        status: SubscriptionPlanStatus.expired,
        expiresAt: expiry,
      );

      expect(
        status.effectivelyProAt(expiry.add(const Duration(days: 2))),
        isTrue,
      );
      expect(
        status.effectivelyProAt(expiry.add(const Duration(days: 4))),
        isFalse,
      );
      expect(status.canUseSyncAt(expiry.add(const Duration(days: 6))), isTrue);
      expect(status.canUseSyncAt(expiry.add(const Duration(days: 8))), isFalse);
    });

    test('expires trial and promo access at their own boundaries', () {
      final trialExpiry = DateTime(2026, 8, 1);
      final promoExpiry = DateTime(2026, 8, 2);

      final trial = SubscriptionStatus(
        isPro: true,
        planId: 'trial',
        status: SubscriptionPlanStatus.active,
        trialExpiresAt: trialExpiry,
      );
      expect(
        trial.effectivelyProAt(
          trialExpiry.subtract(const Duration(seconds: 1)),
        ),
        isTrue,
      );
      expect(trial.effectivelyProAt(trialExpiry), isFalse);
      expect(
        trial.effectivelyProAt(trialExpiry.add(const Duration(seconds: 1))),
        isFalse,
      );

      final promo = SubscriptionStatus(
        isPro: true,
        planId: 'promo',
        status: SubscriptionPlanStatus.active,
        hasPromoAccess: true,
        promoAccessExpiresAt: promoExpiry,
      );
      expect(
        promo.effectivelyProAt(
          promoExpiry.subtract(const Duration(seconds: 1)),
        ),
        isTrue,
      );
      expect(
        promo.effectivelyProAt(promoExpiry),
        isTrue,
        reason: 'promo expiry begins the configured general grace window',
      );
      expect(
        promo.effectivelyProAt(promoExpiry.add(const Duration(days: 4))),
        isFalse,
      );
      expect(
        promo.canUseSyncAt(promoExpiry.add(const Duration(days: 6))),
        isTrue,
      );
      expect(
        promo.canUseSyncAt(promoExpiry.add(const Duration(days: 8))),
        isFalse,
      );
    });
  });

  test('boundary calculator schedules subscription cutovers', () {
    final status = SubscriptionStatus(
      isPro: true,
      planId: 'pro_monthly',
      status: SubscriptionPlanStatus.active,
      expiresAt: DateTime(2026, 8, 1),
    );

    expect(
      EntitlementBoundaryCalculator.nextBoundary(
        now: DateTime(2026, 7, 9),
        status: status,
      ),
      DateTime(2026, 8, 1),
    );
  });

  test('boundary calculator advances past an exact trial expiry', () {
    final expiry = DateTime.utc(2030, 8, 1, 12);
    final status = SubscriptionStatus(
      isPro: true,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      trialExpiresAt: expiry,
    );

    expect(
      EntitlementBoundaryCalculator.nextBoundary(
        now: expiry.subtract(const Duration(microseconds: 1)),
        status: status,
      ),
      expiry,
    );
    expect(
      EntitlementBoundaryCalculator.nextBoundary(now: expiry, status: status),
      isNull,
    );
  });

  test('wall-clock rollback cannot restore an expired local trial', () {
    var wall = DateTime.utc(2026, 8, 10);
    var monotonic = Duration.zero;
    final clock = MonotonicEntitlementClock(
      wallNow: () => wall,
      monotonicNow: () => monotonic,
    );
    final trial = SubscriptionStatus(
      isPro: true,
      planId: 'trial',
      status: SubscriptionPlanStatus.active,
      trialExpiresAt: DateTime.utc(2026, 8, 5),
    );

    expect(trial.effectivelyProAt(clock.now()), isFalse);

    wall = DateTime.utc(2026, 8, 1);
    monotonic = const Duration(hours: 1);
    final afterRollback = clock.now();

    expect(afterRollback, DateTime.utc(2026, 8, 10, 1));
    expect(clock.implausibleRollbackObserved, isTrue);
    expect(trial.effectivelyProAt(afterRollback), isFalse);
  });

  test('fresh server time advances a rolled-back clock conservatively', () {
    var wall = DateTime.utc(2026, 8, 1);
    var monotonic = Duration.zero;
    final clock = MonotonicEntitlementClock(
      wallNow: () => wall,
      monotonicNow: () => monotonic,
    );

    expect(
      clock.now(serverAnchor: DateTime.utc(2026, 8, 10)),
      DateTime.utc(2026, 8, 10),
    );

    wall = DateTime.utc(2026, 8, 2);
    monotonic = const Duration(hours: 2);
    expect(clock.now(), DateTime.utc(2026, 8, 10, 2));
  });

  test(
    'valid offline cached entitlement advances normally without network',
    () {
      var wall = DateTime.utc(2026, 8, 1);
      var monotonic = Duration.zero;
      final clock = MonotonicEntitlementClock(
        wallNow: () => wall,
        monotonicNow: () => monotonic,
      );
      final cached = SubscriptionStatus(
        isPro: true,
        planId: 'pro_monthly',
        status: SubscriptionPlanStatus.active,
        expiresAt: DateTime.utc(2026, 8, 3),
        verification: EntitlementVerification.cached,
      );

      expect(cached.effectivelyProAt(clock.now()), isTrue);

      wall = DateTime.utc(2026, 8, 1, 6);
      monotonic = const Duration(hours: 6);
      expect(cached.effectivelyProAt(clock.now()), isTrue);
    },
  );

  test('persisted high-water floors a rolled-back fresh process', () async {
    final persisted = DateTime.utc(2026, 8, 10);
    SharedPreferences.setMockInitialValues({
      MonotonicEntitlementClock.trustedHighWaterPreferencesKey:
          persisted.millisecondsSinceEpoch,
    });
    final preferences = await SharedPreferences.getInstance();
    final clock = MonotonicEntitlementClock(
      wallNow: () => DateTime.utc(2026, 8, 1),
      monotonicNow: () => Duration.zero,
      preferences: preferences,
    );

    expect(clock.now(), persisted);
    expect(clock.implausibleRollbackObserved, isTrue);
  });

  test('persisted floor does not lock out valid offline entitlement', () async {
    final persisted = DateTime.utc(2026, 8, 1);
    final wall = DateTime.utc(2026, 8, 2);
    SharedPreferences.setMockInitialValues({
      MonotonicEntitlementClock.trustedHighWaterPreferencesKey:
          persisted.millisecondsSinceEpoch,
    });
    final preferences = await SharedPreferences.getInstance();
    final clock = MonotonicEntitlementClock(
      wallNow: () => wall,
      monotonicNow: () => Duration.zero,
      preferences: preferences,
    );
    final cached = SubscriptionStatus(
      isPro: true,
      planId: 'pro_monthly',
      status: SubscriptionPlanStatus.active,
      expiresAt: DateTime.utc(2026, 8, 3),
      verification: EntitlementVerification.cached,
    );

    expect(clock.now(), wall);
    expect(cached.effectivelyProAt(clock.now()), isTrue);
    expect(clock.implausibleRollbackObserved, isFalse);
  });

  test('small persisted clock skew keeps rollback diagnostic quiet', () async {
    final wall = DateTime.utc(2026, 8, 1, 12);
    final persisted = wall.add(const Duration(minutes: 4));
    SharedPreferences.setMockInitialValues({
      MonotonicEntitlementClock.trustedHighWaterPreferencesKey:
          persisted.millisecondsSinceEpoch,
    });
    final preferences = await SharedPreferences.getInstance();
    final clock = MonotonicEntitlementClock(
      wallNow: () => wall,
      monotonicNow: () => Duration.zero,
      preferences: preferences,
    );

    expect(clock.now(), persisted);
    expect(clock.implausibleRollbackObserved, isFalse);
  });

  group('observeServerNow', () {
    Future<SharedPreferences> preferencesWithFloor(DateTime floor) async {
      SharedPreferences.setMockInitialValues({
        MonotonicEntitlementClock.trustedHighWaterPreferencesKey:
            floor.millisecondsSinceEpoch,
      });
      return SharedPreferences.getInstance();
    }

    int? persistedFloor(SharedPreferences preferences) => preferences.getInt(
      MonotonicEntitlementClock.trustedHighWaterPreferencesKey,
    );

    test('a fresh server time lowers a far-future persisted floor', () async {
      final realNow = DateTime.now().toUtc();
      final preferences = await preferencesWithFloor(
        realNow.add(const Duration(days: 365)),
      );
      final clock = MonotonicEntitlementClock(
        wallNow: () => realNow,
        monotonicNow: () => Duration.zero,
        preferences: preferences,
      );

      clock.observeServerNow(realNow, Duration.zero);
      final now = clock.now();
      await Future<void>.delayed(Duration.zero);

      expect(
        now.difference(realNow).abs(),
        lessThan(const Duration(seconds: 5)),
      );
      final persisted = DateTime.fromMillisecondsSinceEpoch(
        persistedFloor(preferences)!,
        isUtc: true,
      );
      expect(
        persisted.difference(realNow).abs(),
        lessThan(const Duration(seconds: 5)),
      );
      expect(clock.implausibleRollbackObserved, isFalse);
    });

    test('the lowered floor is the server time plus the response age', () {
      final serverNow = DateTime.utc(2026, 8, 1, 12);
      var wall = DateTime.utc(2027, 8, 1);
      var monotonic = Duration.zero;
      final clock = MonotonicEntitlementClock(
        wallNow: () => wall,
        monotonicNow: () => monotonic,
      );
      expect(clock.now(), wall);

      wall = serverNow;
      monotonic = const Duration(hours: 1);
      clock.observeServerNow(serverNow, const Duration(seconds: 2));
      monotonic = const Duration(hours: 1, seconds: 3);

      expect(clock.now(), serverNow.add(const Duration(seconds: 5)));
    });

    test('a server time within the threshold changes nothing', () async {
      final floor = DateTime.utc(2026, 8, 10);
      final preferences = await preferencesWithFloor(floor);
      final serverNow = floor.subtract(
        MonotonicEntitlementClock.implausibleRollbackThreshold,
      );
      final clock = MonotonicEntitlementClock(
        wallNow: () => serverNow,
        monotonicNow: () => Duration.zero,
        preferences: preferences,
      );

      clock.observeServerNow(serverNow, Duration.zero);
      final now = clock.now();
      await Future<void>.delayed(Duration.zero);

      expect(now, floor);
      expect(persistedFloor(preferences), floor.millisecondsSinceEpoch);
    });

    test('a server time later than the floor changes nothing', () async {
      final floor = DateTime.utc(2026, 8, 10);
      final preferences = await preferencesWithFloor(floor);
      final clock = MonotonicEntitlementClock(
        wallNow: () => DateTime.utc(2026, 8, 1),
        monotonicNow: () => Duration.zero,
        preferences: preferences,
      );

      clock.observeServerNow(DateTime.utc(2026, 9, 1), Duration.zero);
      final now = clock.now();
      await Future<void>.delayed(Duration.zero);

      expect(now, floor);
      expect(persistedFloor(preferences), floor.millisecondsSinceEpoch);
    });

    test('a clock without any floor ignores the server time', () {
      final wall = DateTime.utc(2026, 8, 10);
      final clock = MonotonicEntitlementClock(
        wallNow: () => wall,
        monotonicNow: () => Duration.zero,
      );

      clock.observeServerNow(DateTime.utc(2026, 8, 1), Duration.zero);

      expect(clock.now(), wall);
    });
  });
}
