// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/subscription/subscription_sync_service.dart';
import 'package:unboundchat/shared/providers/account_checkout_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_billing_port.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../widget/subscription/account_gate_fixture.dart';

class _Store extends Mock implements RevenueCatService {}

class _Web extends Mock implements DesktopSubscriptionService {}

class _Server extends Mock implements SubscriptionSyncService {}

void main() {
  late _Store store;
  late _Web web;
  late _Server server;
  final now = DateTime.utc(2026, 10, 31);
  final logs = SilentErrorLogCapture();
  setUpAll(() => registerFallbackValue(SubscriptionStatus.free()));
  setUp(() {
    store = _Store();
    web = _Web();
    server = _Server();
    logs.lines.clear();
    logs.install();
    when(
      () => store.settleAccountIdentity(gateUser.id),
    ).thenAnswer((_) async => true);
    when(
      () => store.getAppUserId(),
    ).thenAnswer((_) async => RevenueCatIdentityLookup.known(gateUser.id));
    when(() => store.refreshCustomerInfo(forceRefresh: true)).thenAnswer(
      (_) async => SubscriptionStatus.free(
        userId: gateUser.id,
        verification: EntitlementVerification.store,
      ),
    );
    when(() => web.checkEntitlement(gateUser.id)).thenAnswer(
      (_) async => SubscriptionStatus.free(
        userId: gateUser.id,
        verification: EntitlementVerification.store,
      ),
    );
    when(() => server.writeStatus(any())).thenAnswer((_) async {});
    when(() => server.syncStatus()).thenAnswer(
      (_) async => SubscriptionStatus.free(
        userId: gateUser.id,
        verification: EntitlementVerification.server,
      ),
    );
  });
  tearDown(logs.clear);

  ProviderContainer container({
    bool webBilling = false,
    RevenueCatService? storeService,
  }) {
    final result = ProviderContainer(
      overrides: [
        currentUserProvider.overrideWithValue(gateUser),
        accountUsesWebBillingProvider.overrideWithValue(webBilling),
        revenueCatServiceProvider.overrideWithValue(storeService ?? store),
        desktopSubscriptionServiceProvider.overrideWithValue(web),
        subscriptionSyncServiceProvider.overrideWithValue(server),
        entitlementNowProvider.overrideWithValue(() => now),
      ],
    );
    addTearDown(result.dispose);
    return result;
  }

  test('new account refreshes server absence before first checkout', () async {
    var refreshed = false;
    when(() => server.writeStatus(any())).thenAnswer((_) async {
      refreshed = true;
    });
    when(() => server.syncStatus()).thenAnswer(
      (_) async => SubscriptionStatus.free(
        userId: gateUser.id,
        verification: refreshed
            ? EntitlementVerification.serverBilling
            : EntitlementVerification.unknown,
      ),
    );
    expect(await container().read(accountCheckoutPreparationProvider)(), false);
    verify(() => server.writeStatus(any())).called(1);
  });

  for (final source in ['server', 'store']) {
    test('$source paid account never reaches checkout', () async {
      final paid = SubscriptionStatus(
        userId: gateUser.id,
        isPro: true,
        planId: 'pro_yearly',
        status: SubscriptionPlanStatus.active,
        expiresAt: now.add(const Duration(days: 30)),
        verification: source == 'server'
            ? EntitlementVerification.serverBilling
            : EntitlementVerification.store,
      );
      if (source == 'server') {
        when(() => server.syncStatus()).thenAnswer((_) async => paid);
      } else {
        when(
          () => store.refreshCustomerInfo(forceRefresh: true),
        ).thenAnswer((_) async => paid);
      }
      expect(
        await container().read(accountCheckoutPreparationProvider)(),
        true,
      );
    });
  }

  test(
    'a cached free store answer cannot hide a purchase made elsewhere',
    () async {
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = null);
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      addTearDown(() => debugDefaultTargetPlatformOverride = null);
      BillingCustomer answer(
        String requestDate, [
        Map<String, BillingEntitlement> entitlements = const {},
      ]) => BillingCustomer(
        activeEntitlements: entitlements,
        originalAppUserId: gateUser.id,
        requestDate: requestDate,
      );
      // The SDK cache still holds the answer from before the other-platform
      // purchase; only the store's servers know about the purchase.
      final port = FakeBillingPort()
        ..nextCustomer = answer('2026-10-30T23:50:00Z')
        ..freshCustomer = answer('2026-10-31T00:00:00Z', const {
          RevenueCatService.proEntitlementId: BillingEntitlement(
            productIdentifier: 'pro_subscription',
            productPlanIdentifier: 'yearly-plan',
            store: BillingStore.playStore,
            storeName: 'play_store',
            isActive: true,
            willRenew: true,
            isSandbox: false,
            originalPurchaseDate: '2026-10-30T23:55:00Z',
            expirationDate: '2099-10-30T23:55:00Z',
          ),
        });
      final client = SupabaseClient('https://example.invalid', 'synthetic');
      final service = RevenueCatService(client, billing: port);
      addTearDown(service.dispose);
      addTearDown(client.dispose);
      // The server row also predates the purchase.
      when(() => server.syncStatus()).thenAnswer(
        (_) async => SubscriptionStatus.free(
          userId: gateUser.id,
          verification: EntitlementVerification.serverBilling,
        ),
      );

      expect(
        await container(
          storeService: service,
        ).read(accountCheckoutPreparationProvider)(),
        true,
      );
      expect(port.calls.where((call) => call == 'customer:fresh'), [
        'customer:fresh',
      ]);
    },
  );

  for (final source in ['legacyServer', 'contradictoryStore']) {
    test(
      '$source Pro evidence prevents charging despite reconciliation',
      () async {
        final paid = SubscriptionStatus(
          userId: gateUser.id,
          isPro: true,
          planId: 'pro_yearly',
          status: SubscriptionPlanStatus.active,
          expiresAt: now.add(const Duration(days: 30)),
          verification: source == 'legacyServer'
              ? EntitlementVerification.server
              : EntitlementVerification.store,
        );
        if (source == 'legacyServer') {
          when(() => server.syncStatus()).thenAnswer((_) async => paid);
        } else {
          when(
            () => store.refreshCustomerInfo(forceRefresh: true),
          ).thenAnswer((_) async => paid);
          when(() => server.syncStatus()).thenAnswer(
            (_) async => SubscriptionStatus.free(
              userId: gateUser.id,
              verification: EntitlementVerification.serverBilling,
            ),
          );
        }
        expect(
          await container().read(accountCheckoutPreparationProvider)(),
          true,
        );
      },
    );
  }

  test(
    'store identity settles before refreshed sources permit checkout',
    () async {
      final ref = container();
      expect(await ref.read(accountCheckoutPreparationProvider)(), false);
      verifyInOrder([
        () => store.settleAccountIdentity(gateUser.id),
        () => store.getAppUserId(),
        () => store.refreshCustomerInfo(forceRefresh: true),
        () => server.syncStatus(),
      ]);
      verifyNever(() => web.checkEntitlement(any()));
    },
  );

  test('an existing server promo prevents a duplicate purchase', () async {
    when(() => server.syncStatus()).thenAnswer(
      (_) async => SubscriptionStatus(
        userId: gateUser.id,
        isPro: false,
        planId: 'promo',
        status: SubscriptionPlanStatus.active,
        hasPromoAccess: true,
        promoAccessReason: 'manual_grant',
        verification: EntitlementVerification.server,
      ),
    );
    expect(await container().read(accountCheckoutPreparationProvider)(), true);
  });

  test(
    'desktop uses web entitlement plus server grants, without the SDK',
    () async {
      expect(
        await container(
          webBilling: true,
        ).read(accountCheckoutPreparationProvider)(),
        false,
      );
      verify(() => web.checkEntitlement(gateUser.id)).called(1);
      verifyNever(() => store.settleAccountIdentity(any()));
    },
  );

  for (final wrongIdentity in [false, true]) {
    test(
      'unsettled ${wrongIdentity ? 'SDK identity' : 'link'} cannot offer checkout',
      () async {
        if (wrongIdentity) {
          when(() => store.getAppUserId()).thenAnswer(
            (_) async => RevenueCatIdentityLookup.known('other-account'),
          );
        } else {
          when(
            () => store.settleAccountIdentity(gateUser.id),
          ).thenAnswer((_) async => false);
        }
        await expectLater(
          container().read(accountCheckoutPreparationProvider)(),
          throwsA(isA<AccountCheckoutUnavailable>()),
        );
        verifyNever(() => store.refreshCustomerInfo(forceRefresh: true));
        verifyNever(() => server.syncStatus());
      },
    );
  }

  test(
    'unknown account evidence is never treated as a confirmed free account',
    () async {
      when(
        () => store.refreshCustomerInfo(forceRefresh: true),
      ).thenAnswer((_) async => SubscriptionStatus.free(userId: gateUser.id));
      when(
        () => server.syncStatus(),
      ).thenAnswer((_) async => SubscriptionStatus.free(userId: gateUser.id));
      await expectLater(
        container().read(accountCheckoutPreparationProvider)(),
        throwsA(
          isA<AccountCheckoutUnavailable>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.accountCheckoutStatusUnverified,
          ),
        ),
      );
    },
  );

  for (final unknownSource in ['server', 'store']) {
    test('$unknownSource unavailable still refuses after refresh', () async {
      when(() => server.syncStatus()).thenAnswer(
        (_) async => SubscriptionStatus.free(
          userId: gateUser.id,
          verification: unknownSource == 'server'
              ? EntitlementVerification.unknown
              : EntitlementVerification.serverBilling,
        ),
      );
      if (unknownSource == 'store') {
        when(
          () => store.refreshCustomerInfo(forceRefresh: true),
        ).thenAnswer((_) async => SubscriptionStatus.free(userId: gateUser.id));
      }
      await expectLater(
        container().read(accountCheckoutPreparationProvider)(),
        throwsA(
          isA<AccountCheckoutUnavailable>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.accountCheckoutStatusUnverified,
          ),
        ),
      );
    });
  }

  test('server refresh discovering Pro prevents the first purchase', () async {
    var refreshed = false;
    when(() => server.writeStatus(any())).thenAnswer((_) async {
      refreshed = true;
    });
    when(() => server.syncStatus()).thenAnswer(
      (_) async => refreshed
          ? SubscriptionStatus(
              userId: gateUser.id,
              isPro: true,
              planId: 'pro_yearly',
              status: SubscriptionPlanStatus.active,
              verification: EntitlementVerification.serverBilling,
              expiresAt: now.add(const Duration(days: 30)),
            )
          : SubscriptionStatus.free(userId: gateUser.id),
    );
    expect(await container().read(accountCheckoutPreparationProvider)(), true);
  });

  for (final outcome in ['expired', 'identityMismatch', 'duplicate']) {
    test(
      'account gate pending action fences $outcome and logs its outcome',
      () {
        final ref = ProviderContainer();
        addTearDown(ref.dispose);
        final action = PendingIdentityAction(
          kind: PendingIdentityActionKind.purchase,
          requestedFromIdentity: const LocalDataIdentity.guest(),
          requestedAt: outcome == 'expired'
              ? now.subtract(const Duration(minutes: 16))
              : now,
          packageIdentifier: 'monthly',
          accountGate: true,
          accountGateFromUpgrade: true,
        );
        final notifier = ref.read(pendingIdentityActionProvider.notifier);
        notifier.record(action);
        PendingIdentityAction? claim() => notifier.takeForResume(
          action: action,
          currentIdentity: LocalDataIdentity.authenticated(
            outcome == 'identityMismatch' ? 'other' : gateUser.id,
          ),
          authenticatedUserId: gateUser.id,
          now: now,
        );
        if (outcome == 'duplicate') {
          expect(claim(), same(action));
          expect(claim(), isNull);
          final replacement = action.withAnonymousAccountEmail(
            'fixture@anon.unboundchat.app',
          );
          expect(replacement.accountGate, true);
          expect(replacement.accountGateFromUpgrade, true);
          expect(replacement.packageIdentifier, 'monthly');
          expect(
            logs.lines
                .where(
                  (line) =>
                      line.contains('event=ui.pending_identity_action.ok'),
                )
                .length,
            1,
          );
        } else {
          expect(claim(), isNull);
          expect(
            logs.lines.join('\n'),
            contains(
              outcome == 'expired'
                  ? 'pending_identity_action_expired'
                  : 'pending_identity_action_identity_mismatch',
            ),
          );
        }
        expect(ref.read(pendingIdentityActionProvider), isNull);
      },
    );
  }
}
