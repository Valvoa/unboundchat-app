// SPDX-License-Identifier: MIT
/// Apple pure BYOK gate (App Store guideline 3.1.1).
///
/// `AppConfig.kIsApplePureByok` covers BOTH Apple platforms (iOS and macOS
/// App Store builds): no subscription tier, no server-proxied free tier,
/// local features unlocked, hosted sync still paid, Tip Jar as the only
/// monetization surface. These
/// tests pin the flag relationships and the entitlement/provider behavior on
/// gated builds via the `debugApplePureByokOverride` test seam (the real
/// getter reads `Platform`, which tests cannot fake).
library;

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'dart:async';

import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

void main() {
  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    AppConfig.debugSubscriptionsEnabledOverride = null;
    ClientPlatform.debugOperatingSystemOverride = null;
  });

  group('AppConfig flag relationships', () {
    test('Apple pure BYOK build: no subs, no free tier, Tip Jar on', () {
      AppConfig.debugApplePureByokOverride = true;

      expect(AppConfig.kIsApplePureByok, isTrue);
      expect(AppConfig.kSubscriptionsEnabled, isFalse);
      expect(AppConfig.kServerFreeTierEnabled, isFalse);
      expect(AppConfig.kTipJarEnabled, isTrue);
    });

    test('non-Apple build: subs and free tier on, Tip Jar off', () {
      AppConfig.debugApplePureByokOverride = false;

      expect(AppConfig.kIsApplePureByok, isFalse);
      expect(AppConfig.kSubscriptionsEnabled, isTrue);
      expect(AppConfig.kServerFreeTierEnabled, isTrue);
      expect(AppConfig.kTipJarEnabled, isFalse);
    });
  });

  group('kSubscriptionsEnabled is the single subscription switch', () {
    test('an Apple build with subscriptions turned back on sells again', () {
      AppConfig.debugApplePureByokOverride = true;
      AppConfig.debugSubscriptionsEnabledOverride = true;

      // The escape hatch that keeps the Apple unlock reversible: the sync
      // layer keys every subscription behaviour off this getter, so restoring
      // paid behaviour on Apple is one change here and none elsewhere.
      expect(AppConfig.kIsApplePureByok, isTrue);
      expect(AppConfig.kSubscriptionsEnabled, isTrue);
    });
  });

  group('client platform header', () {
    test('Apple builds assert exactly ios or macos', () {
      ClientPlatform.debugOperatingSystemOverride = 'ios';
      expect(AppConfig.kClientPlatformHeaderValue, 'ios');
      expect(AppConfig.kSupabaseClientHeaders, {'x-unbound-platform': 'ios'});

      ClientPlatform.debugOperatingSystemOverride = 'macos';
      expect(AppConfig.kClientPlatformHeaderValue, 'macos');
      expect(AppConfig.kSupabaseClientHeaders, {'x-unbound-platform': 'macos'});
    });

    test('no other platform can assert an Apple value', () {
      for (final os in ['android', 'windows', 'linux']) {
        ClientPlatform.debugOperatingSystemOverride = os;
        // Each build names itself, so the server grant branch — which fires
        // only for ios/macos — can never be reached from these builds.
        expect(AppConfig.kClientPlatformHeaderValue, os);
        expect(AppConfig.kSupabaseClientHeaders, {'x-unbound-platform': os});
      }
    });

    test('an unrecognised platform asserts nothing at all', () {
      // Never a placeholder such as 'unknown': the header is an assertion,
      // and a build that cannot name itself must stay silent.
      for (final os in ['fuchsia', '', 'IOS', ' ios ']) {
        ClientPlatform.debugOperatingSystemOverride = os;
        expect(AppConfig.kClientPlatformHeaderValue, isNull, reason: os);
        expect(AppConfig.kSupabaseClientHeaders, isEmpty, reason: os);
      }
    });

    test('the header value is derived from the platform, not the gate', () {
      // Flipping the Apple gate must not move the header: the two answer
      // different questions, and only the platform may answer this one.
      ClientPlatform.debugOperatingSystemOverride = 'android';
      AppConfig.debugApplePureByokOverride = true;

      expect(AppConfig.kClientPlatformHeaderValue, 'android');
    });

    test('the header name matches what PostgREST lowercases it to', () {
      expect(AppConfig.kClientPlatformHeader, 'x-unbound-platform');
      expect(
        AppConfig.kClientPlatformHeader,
        AppConfig.kClientPlatformHeader.toLowerCase(),
      );
    });
  });

  group('entitlement providers on Apple pure BYOK builds', () {
    test('effectiveProProvider grants Pro without any status source', () {
      AppConfig.debugApplePureByokOverride = true;
      final container = ProviderContainer(
        overrides: [
          subscriptionStatusProvider.overrideWithValue(const AsyncLoading()),
          entitlementClockProvider.overrideWithValue(
            DateTime.utc(2026, 10, 23),
          ),
        ],
      );
      addTearDown(container.dispose);

      // Local features remain available while billing evidence is unknown.
      expect(container.read(effectiveProProvider), isTrue);
    });

    test('syncAccessProvider denies sync without a paid status', () {
      AppConfig.debugApplePureByokOverride = true;
      final container = ProviderContainer(
        overrides: [
          subscriptionStatusProvider.overrideWithValue(
            AsyncData(
              SubscriptionStatus.free(
                verification: EntitlementVerification.serverBilling,
              ),
            ),
          ),
          entitlementClockProvider.overrideWithValue(
            DateTime.utc(2026, 10, 23),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(syncAccessProvider), isFalse);
    });

    test('syncAccessProvider retains an existing Pro grant on Apple', () {
      AppConfig.debugApplePureByokOverride = true;
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final container = ProviderContainer(
        overrides: [
          subscriptionStatusProvider.overrideWithValue(
            AsyncData(
              SubscriptionStatus(
                isPro: true,
                planId: 'pro_yearly',
                status: SubscriptionPlanStatus.active,
                expiresAt: DateTime.utc(2027),
                verification: EntitlementVerification.serverBilling,
              ),
            ),
          ),
          entitlementClockProvider.overrideWithValue(
            DateTime.utc(2026, 10, 23),
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(container.read(syncAccessProvider), isTrue);
      final observed = lines.singleWhere(
        (line) => line.contains(LogEvents.subscriptionSyncAccessObserved.id),
      );
      expect(observed, contains('paidActive=true'));
      expect(observed, contains('applePureByok=true'));
      expect(observed, contains('statusObserved=true'));
    });

    for (final timeout in [false, true]) {
      test(
        'Apple sync billing ${timeout ? 'timeout' : 'error'} is unknown and logged',
        () {
          AppConfig.debugApplePureByokOverride = true;
          final lines = <String>[];
          AppLogger.instance.installSessionSink(lines.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final error = timeout
              ? TimeoutException('private billing fixture')
              : StateError('private billing fixture');
          final container = ProviderContainer(
            overrides: [
              subscriptionStatusProvider.overrideWithValue(
                AsyncError(error, StackTrace.current),
              ),
              entitlementClockProvider.overrideWithValue(
                DateTime.utc(2026, 10, 23),
              ),
            ],
          );
          addTearDown(container.dispose);
          expect(
            container.read(syncAccessDecisionProvider),
            EntitlementDecision.unknown,
          );
          final event = timeout
              ? LogEvents.subscriptionEntitlementReadTimedOut
              : LogEvents.subscriptionStatusDegraded;
          final emitted = lines.where((line) => line.contains(event.id));
          expect(emitted, hasLength(1));
          expect(emitted.single, contains('errorCode=async_read_failed'));
          expect(emitted.single, contains('errorType='));
          expect(emitted.single, isNot(contains('private billing fixture')));
        },
      );
    }

    test('desktopSubscriptionServiceProvider throws (Stripe path banned)', () {
      AppConfig.debugApplePureByokOverride = true;
      final container = ProviderContainer();
      addTearDown(container.dispose);

      // Riverpod 3 surfaces the provider's StateError as a ProviderException
      // wrapping it.
      expect(
        () => container.read(desktopSubscriptionServiceProvider),
        throwsA(
          predicate(
            (e) => e.toString().contains(
              'Desktop subscription service unreachable on Apple platforms',
            ),
          ),
        ),
      );
    });

    test('desktopSubscriptionServiceProvider resolves on non-Apple builds', () {
      AppConfig.debugApplePureByokOverride = false;
      final container = ProviderContainer();
      addTearDown(container.dispose);

      expect(container.read(desktopSubscriptionServiceProvider), isNotNull);
    });
  });
}
