// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

import '../../../helpers/silent_error_log_capture.dart';

BillingCustomer customer({String? transaction = 'private-canary'}) =>
    BillingCustomer(
      activeEntitlements: {
        'UnboundChat Pro': BillingEntitlement(
          productIdentifier: 'pro_subscription',
          productPlanIdentifier: 'yearly-plan',
          storeTransactionId: transaction,
          store: BillingStore.playStore,
          storeName: 'play_store',
          isActive: true,
          willRenew: true,
          isSandbox: false,
          originalPurchaseDate: '2026-10-01T00:00:00Z',
          expirationDate: '2099-10-01T00:00:00Z',
        ),
      },
      originalAppUserId: r'$RCAnonymousID:device',
      requestDate: DateTime.now().toIso8601String(),
    );

class Store extends RevenueCatService {
  Store(super.client);
  int logins = 0;
  String? transaction = 'private-canary';
  Object? sdkError;
  bool loginPaid = true;
  Future<PurchaseLinkResult>? ownershipConfirmation;
  @override
  Future<bool> ensureSdkReadyForOperation(String operation) async => true;
  @override
  Future<BillingCustomer> getCustomerInfoFromSdk([
    bool forceRefresh = false,
  ]) async => customer(transaction: transaction);
  @override
  Future<String> getAppUserIdFromSdk() async => r'$RCAnonymousID:device';
  @override
  Future<BillingCustomer> logInCustomer(String userId) async {
    logins++;
    if (sdkError != null) throw sdkError!;
    return loginPaid
        ? customer()
        : BillingCustomer(
            activeEntitlements: {},
            originalAppUserId: userId,
            requestDate: DateTime.now().toIso8601String(),
          );
  }

  @override
  Duration get purchaseLinkPollDelay => Duration.zero;
  @override
  // Allow cold JSON-isolate startup; timeout cases hold the response open.
  Duration get purchaseLinkBudget => const Duration(seconds: 5);

  @override
  Future<PurchaseLinkResult> confirmPurchaseOwnership(
    String userId,
    DeviceProPurchase purchase,
  ) => ownershipConfirmation = super.confirmPurchaseOwnership(userId, purchase);
}

void main() {
  final logs = SilentErrorLogCapture();
  setUp(() {
    logs.lines.clear();
    logs.install();
  });
  tearDown(logs.clear);

  for (final state in [
    'confirmed',
    'pendingThenConfirmed',
    'pending',
    'other_account',
    'malformed',
    'wrongAccount',
    'wrongPurchase',
    'sdkFailure',
    'sdkTimeout',
    'noProof',
    'network',
    'timeout',
  ]) {
    test('SDK login plus server $state has an honest ownership outcome', () async {
      var requests = 0;
      final serverResponse = Completer<void>();
      final client = SupabaseClient(
        'https://local.invalid',
        'test-key',
        httpClient: MockClient((request) async {
          requests++;
          final proof = jsonDecode(request.body) as Map;
          expect(proof['store_transaction_id'], 'private-canary');
          expect(proof['product_id'], 'pro_subscription:yearly-plan');
          if (state == 'network') return http.Response('{}', 502);
          if (state == 'timeout') {
            await serverResponse.future;
          }
          return http.Response(
            jsonEncode(
              state == 'malformed'
                  ? {
                      'subscription': {'is_pro': true},
                    }
                  : {
                      'ownership': {
                        'state':
                            state == 'wrongAccount' ||
                                state == 'wrongPurchase' ||
                                state == 'timeout' ||
                                (state == 'pendingThenConfirmed' &&
                                    requests > 1)
                            ? 'confirmed'
                            : state == 'pendingThenConfirmed'
                            ? 'pending'
                            : state,
                        'account_id': state == 'wrongAccount'
                            ? 'other'
                            : 'account',
                        'store_transaction_id': state == 'wrongPurchase'
                            ? 'different'
                            : 'private-canary',
                      },
                    },
            ),
            200,
            headers: {'content-type': 'application/json'},
          );
        }),
      );
      addTearDown(client.dispose);
      final store = Store(client);
      addTearDown(store.dispose);
      if (state == 'noProof') store.transaction = null;
      if (state == 'sdkFailure') {
        store.sdkError = StateError('private-canary');
      }
      if (state == 'sdkTimeout') {
        store.sdkError = const BillingException(
          PlatformStatus.timedOut,
          code: 'timedOut',
        );
      }
      await store.captureDeviceProPurchase();
      final result = await store.linkPurchaseToAccount('account');
      expect(
        result,
        (state == 'confirmed' || state == 'pendingThenConfirmed')
            ? PurchaseLinkResult.done
            : state == 'other_account'
            ? PurchaseLinkResult.otherAccount
            : state == 'sdkFailure'
            ? PurchaseLinkResult.failed
            : PurchaseLinkResult.unknown,
      );
      expect(
        store.isLinkedToAccount,
        (state == 'confirmed' || state == 'pendingThenConfirmed'),
      );
      expect(store.logins, 1);
      if (state == 'noProof' ||
          state == 'sdkFailure' ||
          state == 'sdkTimeout') {
        expect(requests, 0);
      }
      if (state == 'pendingThenConfirmed') expect(requests, 2);
      if (state == 'timeout') {
        expect(requests, 1);
        // Release only after the deadline, then await real response processing
        // so neither timeout nor the late-success assertion races a CI clock.
        serverResponse.complete();
        expect(await store.ownershipConfirmation, PurchaseLinkResult.done);
        expect(
          store.isLinkedToAccount,
          false,
          reason: 'late success must not turn unknown into done',
        );
        expect(requests, 1);
        expect(
          logs.lines.join('\n'),
          isNot(contains('event=subscription.link_subscription.ok')),
        );
      }
      final records = logs.lines.join('\n');
      expect(records, contains('event=subscription.link_subscription.started'));
      expect(
        records,
        contains(
          state == 'network'
              ? 'event=subscription.server_refresh.degraded'
              : 'event=subscription.link_subscription.${(state == 'confirmed' || state == 'pendingThenConfirmed')
                    ? 'ok'
                    : state == 'other_account'
                    ? 'blocked'
                    : state == 'sdkFailure'
                    ? 'failed'
                    : 'timed_out'}',
        ),
      );
      if (state == 'network') {
        expect(
          records,
          isNot(contains('subscription.link_subscription.timed_out')),
        );
      }
      expect(records, isNot(contains('private-canary')));
    });
  }

  test(
    'SDK success alone never makes legacy linkToAccount return true',
    () async {
      final store = Store(SupabaseClient('https://local.invalid', 'test'));
      addTearDown(store.dispose);
      expect(await store.linkToAccount('account'), false);
      expect(store.isAccountIdentitySettled, true);
      expect(store.isLinkedToAccount, false);
    },
  );
  test(
    'a new unconfirmed attempt cannot retain an earlier done flag',
    () async {
      var confirmed = true;
      final store = Store(
        SupabaseClient(
          'https://local.invalid',
          'test',
          httpClient: MockClient(
            (request) async => http.Response(
              jsonEncode({
                'ownership': {
                  'state': confirmed ? 'confirmed' : 'pending',
                  'account_id': 'account',
                  'store_transaction_id': 'private-canary',
                },
              }),
              200,
              headers: {'content-type': 'application/json'},
            ),
          ),
        ),
      );
      addTearDown(store.dispose);
      await store.captureDeviceProPurchase();
      expect(
        await store.linkPurchaseToAccount('account'),
        PurchaseLinkResult.done,
      );
      confirmed = false;
      expect(
        await store.linkPurchaseToAccount('account'),
        PurchaseLinkResult.unknown,
      );
      expect(store.isLinkedToAccount, false);
      expect(
        logs.lines.join('\n'),
        contains('subscription_purchase_ownership_unknown'),
      );
    },
  );

  test(
    'unknown ownership retains the previously verified device Pro term',
    () async {
      final store = Store(
        SupabaseClient(
          'https://local.invalid',
          'test',
          httpClient: MockClient(
            (request) async => http.Response(
              '{}',
              200,
              headers: {'content-type': 'application/json'},
            ),
          ),
        ),
      )..loginPaid = false;
      addTearDown(store.dispose);
      await store.captureDeviceProPurchase();
      expect(
        await store.linkPurchaseToAccount('account'),
        PurchaseLinkResult.unknown,
      );
      expect(store.currentStatus.isPro, true);
      expect(store.isLinkedToAccount, false);
      expect(store.currentStatus.expiresAt, DateTime.utc(2099, 10, 1));
      final now = DateTime.now();
      final retained = store.currentStatus;
      expect(retained.deviceStoreOnly, true);
      final accountFree = SubscriptionStatus.free(
        userId: 'account',
        verification: EntitlementVerification.serverBilling,
        verifiedAt: now.add(const Duration(seconds: 1)),
      );
      final reconciled = SubscriptionEntitlementReconciler.reconcileAt(
        serverStatus: accountFree,
        storeStatus: retained,
        expectedUserId: 'account',
        now: now,
      );
      expect(reconciled.effectivelyProAt(now), true);
      expect(reconciled.canUseSyncAt(now), false);
      expect(reconciled.canConfirmEntitlementDenialAt(now), false);
      expect(
        reconciled.effectivelyProAt(DateTime.utc(2099, 10, 2)),
        false,
        reason: 'unconfirmed device access never extends the original term',
      );
      expect(logs.lines.join('\n'), contains('state=device_pro_retained'));
    },
  );
}
