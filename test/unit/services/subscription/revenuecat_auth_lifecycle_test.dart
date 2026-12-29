// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/services/cloud/cloud_grant_session.dart';
import 'package:unboundchat/services/cloud/service_grant.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

BillingCustomer _customerInfo(
  String userId, {
  bool paid = false,
  DateTime? requestDate,
  String? managementUrl,
  String productId = RevenueCatService.proAndroidSubscriptionId,
  String? productPlanId = RevenueCatService.proAndroidMonthlyPlanId,
  BillingStore store = BillingStore.playStore,
  bool sandbox = false,
  String periodType = 'unknown',
  String? expirationDate = '2099-08-19T00:00:00.000Z',
}) {
  final requestedAt = (requestDate ?? DateTime.utc(2026, 7, 19, 12))
      .toIso8601String();
  final entitlement = BillingEntitlement(
    productIdentifier: productId,
    productPlanIdentifier: productPlanId,
    isActive: true,
    willRenew: true,
    isSandbox: sandbox,
    store: store,
    storeName: store.name,
    originalPurchaseDate: DateTime.utc(2026, 7, 1).toIso8601String(),
    expirationDate: expirationDate,
  );
  return BillingCustomer(
    activeEntitlements: paid
        ? {RevenueCatService.proEntitlementId: entitlement}
        : {},
    originalAppUserId: userId,
    requestDate: requestedAt,
    managementURL: managementUrl,
  );
}

class _MockPackage extends Mock implements BillingPackage {}

class _FakeRevenueCatService extends RevenueCatService {
  _FakeRevenueCatService({Future<void> Function()? onPurchaseOrRestore})
    : super(
        SupabaseClient('https://example.supabase.co', 'anon-key'),
        onPurchaseOrRestore: onPurchaseOrRestore,
      );

  final operations = <String>[];
  Completer<void>? holdNextOperation;
  bool throwOnNextLink = false;
  final loginResults = <String, BillingCustomer>{};
  BillingCustomer refreshResult = _customerInfo(r'$RCAnonymousID:test');
  BillingCustomer purchaseResult = _customerInfo('user-a', paid: true);
  BillingCustomer restoreResult = _customerInfo('user-a', paid: true);
  Object? restoreError;
  Object? refreshError;
  Completer<void>? holdNextPurchase;
  Completer<void>? holdNextCustomerInfo;
  bool sdkReady = true;
  String appUserIdResult = 'identified-user';
  Object? appUserIdError;
  int appUserIdLookups = 0;
  bool initializeOnNextEnsure = false;
  String? initializeCurrentUserIdOnNextEnsure;
  final appUserIdOutcomes = <Object>[];

  @override
  Future<bool> ensureSdkReadyForOperation(String operation) async {
    if (initializeOnNextEnsure) {
      initializeOnNextEnsure = false;
      final initializeCurrentUserId = initializeCurrentUserIdOnNextEnsure;
      initializeCurrentUserIdOnNextEnsure = null;
      await reconcileInitialSdkIdentityFromSdk(initializeCurrentUserId);
    }
    return sdkReady;
  }

  @override
  Future<String> getAppUserIdFromSdk() async {
    appUserIdLookups++;
    if (appUserIdOutcomes.isNotEmpty) {
      final outcome = appUserIdOutcomes.removeAt(0);
      if (outcome is String) return outcome;
      throw outcome;
    }
    final error = appUserIdError;
    if (error != null) throw error;
    return appUserIdResult;
  }

  @override
  Future<BillingCustomer> logInCustomer(String userId) async {
    operations.add('link:$userId');
    appUserIdResult = userId;
    final hold = holdNextOperation;
    holdNextOperation = null;
    if (hold != null) await hold.future;
    if (throwOnNextLink) {
      throwOnNextLink = false;
      throw StateError('test transition failure');
    }
    return loginResults[userId] ?? _customerInfo(userId);
  }

  @override
  Future<void> logOutCustomer() async {
    operations.add('unlink');
  }

  @override
  Future<BillingCustomer> getCustomerInfoFromSdk([
    bool forceRefresh = false,
  ]) async {
    final hold = holdNextCustomerInfo;
    holdNextCustomerInfo = null;
    if (hold != null) await hold.future;
    final failure = refreshError;
    if (failure != null) throw failure;
    return refreshResult;
  }

  @override
  Future<BillingCustomer> purchasePackageFromSdk(BillingPackage package) async {
    operations.add('purchase');
    final hold = holdNextPurchase;
    holdNextPurchase = null;
    if (hold != null) await hold.future;
    return purchaseResult;
  }

  @override
  Future<BillingCustomer> restorePurchasesFromSdk() async {
    operations.add('restore');
    final error = restoreError;
    if (error != null) throw error;
    return restoreResult;
  }

  Future<void> reconcileInitialIdentity(
    String? appUserId,
    String? currentUserId,
  ) {
    final identity = appUserId == null
        ? RevenueCatIdentityLookup.unknown
        : RevenueCatIdentityLookup.known(appUserId);
    return reconcileInitialSdkIdentity(identity, currentUserId);
  }

  Future<void> reconcileInitialIdentityFromSdk(String? currentUserId) {
    return reconcileInitialSdkIdentityFromSdk(currentUserId);
  }

  void emitCustomerInfo(BillingCustomer customerInfo) {
    handleCustomerInfoUpdate(customerInfo);
  }
}

User _user(String id) {
  return User(
    id: id,
    appMetadata: const {},
    userMetadata: const {},
    aud: 'authenticated',
    createdAt: DateTime.utc(2026, 7, 19).toIso8601String(),
  );
}

Session _session(String userId) {
  return Session(
    accessToken: 'test-token',
    tokenType: 'bearer',
    user: _user(userId),
  );
}

void main() {
  for (final code in [
    'networkError',
    'invalidCredentialsError',
    'configurationError',
  ]) {
    test(
      'customer refresh diagnoses $code without leaking provider text',
      () async {
        final service = _FakeRevenueCatService();
        addTearDown(service.dispose);
        service.refreshError = BillingException(
          PlatformStatus.failed,
          code: code,
          message: 'PRIVATE_STORE_BODY',
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        expect(
          (await service.refreshCustomerInfo()).verification,
          EntitlementVerification.unknown,
        );
        final output = logs.join('\n');
        expect(
          output,
          contains(
            code == 'networkError'
                ? 'subscription.customer_info_refresh.degraded'
                : 'subscription.customer_info_refresh.failed',
          ),
        );
        expect(output, contains('errorCode=subscription_'));
        expect(output, contains('reason='));
        expect(
          output,
          contains(
            'providerCode=${switch (code) {
              'networkError' => 'network_error',
              'invalidCredentialsError' => 'invalid_credentials_error',
              _ => 'configuration_error',
            }}',
          ),
        );
        expect(output, isNot(contains('PRIVATE_STORE_BODY')));
      },
    );
  }

  test(
    'purchase and restore refresh signed Cloud rights before returning',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final fixture =
          jsonDecode(
                File('test/fixtures/cloud_grant_v1.json').readAsStringSync(),
              )
              as Map<String, dynamic>;
      final vectors = (fixture['vectors'] as List).cast<Map<String, dynamic>>();
      final key = fixture['publicKey'] as String;
      var token = vectors.first['token'] as String;
      final cloud = CloudGrantSession(
        fetch: () async => token,
        deviceKey: () async => key,
        verifier: CloudGrantVerifier(keys: {'test-v1': key}),
        cache: CloudGrantCache(key: 'purchase-test'),
        now: () =>
            DateTime.fromMillisecondsSinceEpoch((fixture['now'] as int) * 1000),
      );
      addTearDown(cloud.dispose);
      await cloud.refresh();
      expect(cloud.current.plan, CloudCurrentPlan.free);
      var refreshes = 0;
      final service = _FakeRevenueCatService(
        onPurchaseOrRestore: () async {
          refreshes++;
          token =
              vectors.firstWhere(
                    (v) =>
                        v['claims']['plan'] == 'legacy_pro' &&
                        v['claims']['phase'] == 'active',
                  )['token']
                  as String;
          await cloud.refreshAfterStoreChange();
        },
      );
      addTearDown(service.dispose);
      await service.onAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session('user-a')),
      );
      expect(
        await service.purchasePackage(_MockPackage()),
        isA<PurchaseSuccess>(),
      );
      expect(cloud.current.plan, CloudCurrentPlan.paid);
      expect(await service.restorePurchases(), isA<PurchaseSuccess>());
      expect(refreshes, 2);
    },
  );
  test(
    'an empty restore refreshes Cloud; refresh errors keep the store result',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var calls = 0;
      final service = _FakeRevenueCatService(
        onPurchaseOrRestore: () async {
          calls++;
          throw StateError('private-refresh-canary');
        },
      )..restoreResult = _customerInfo('user-a');
      addTearDown(service.dispose);
      await service.onAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session('user-a')),
      );
      expect(
        await service.purchasePackage(_MockPackage()),
        isA<PurchaseSuccess>(),
      );
      final restored = await service.restorePurchases();
      expect(restored, isA<PurchaseFailure>());
      expect(
        (restored as PurchaseFailure).errorCode,
        PurchaseFailure.nothingToRestoreErrorCode,
      );
      expect(calls, 2);
      expect(logs.join(), contains('subscription.cloud_refresh.degraded'));
      expect(logs.join(), isNot(contains('private-refresh-canary')));
    },
  );

  List<String> captureLogLines() {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    return lines;
  }

  Iterable<String> identityLookupEvents(List<String> lines) {
    return lines.where(
      (line) => line.contains(LogEvents.subscriptionIdentityLookupDegraded.id),
    );
  }

  test(
    'authenticated public lookup failure is structured and remains unknown',
    () async {
      const sensitiveUserId = 'supabase-user-sensitive-7f4d2a';
      const sensitiveError = 'RevenueCat alias payload secret 9b7e3c';
      final logLines = captureLogLines();
      final service = _FakeRevenueCatService()
        ..appUserIdError = StateError(sensitiveError);
      addTearDown(service.dispose);
      service.prepareForAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session(sensitiveUserId)),
      );

      final isAnonymous = await service.isAnonymous;

      expect(isAnonymous, isNull);
      expect(service.appUserIdLookups, 1);
      final event = identityLookupEvents(logLines).single;
      expect(
        event,
        matches(
          RegExp(
            r'event=subscription\.identity_lookup\.degraded '
            r'phase=public_query expectedState=authenticated '
            r'sdkState=configured errorType=StateError$',
          ),
        ),
      );
      expect(logLines.join('\n'), isNot(contains(sensitiveUserId)));
      expect(logLines.join('\n'), isNot(contains(sensitiveError)));
      expect(logLines.join('\n'), isNot(contains('alias payload')));
    },
  );

  test('unconfigured and successfully anonymous lookups stay quiet', () async {
    final logLines = captureLogLines();
    final unconfigured = _FakeRevenueCatService()
      ..sdkReady = false
      ..appUserIdError = StateError('must not be reached');
    addTearDown(unconfigured.dispose);
    unconfigured.prepareForAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-a')),
    );

    expect(await unconfigured.isAnonymous, isNull);
    expect(unconfigured.appUserIdLookups, 0);

    final anonymous = _FakeRevenueCatService()
      ..appUserIdResult = r'$RCAnonymousID:test';
    addTearDown(anonymous.dispose);

    expect(await anonymous.isAnonymous, isTrue);
    expect(anonymous.appUserIdLookups, 1);
    expect(identityLookupEvents(logLines), isEmpty);
  });

  test(
    'routine anonymous initial lookup failure is unknown and stays quiet',
    () async {
      final logLines = captureLogLines();
      final service = _FakeRevenueCatService()
        ..appUserIdError = StateError('anonymous startup lookup failed');
      addTearDown(service.dispose);

      await service.reconcileInitialIdentityFromSdk(null);
      final identity = await service.getAppUserId();

      expect(identity.state, RevenueCatIdentityState.unknown);
      expect(identity.isAnonymous, isNull);
      expect(service.appUserIdLookups, 1);
      expect(identityLookupEvents(logLines), isEmpty);
    },
  );

  test(
    'initial reconciliation result satisfies initiating public query once',
    () async {
      final logLines = captureLogLines();
      final service = _FakeRevenueCatService()
        ..appUserIdError = StateError('initial identity failure')
        ..initializeOnNextEnsure = true
        ..initializeCurrentUserIdOnNextEnsure = 'user-a';
      addTearDown(service.dispose);
      service.prepareForAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session('user-a')),
      );

      final identity = await service.getAppUserId();

      expect(identity.state, RevenueCatIdentityState.unknown);
      expect(service.appUserIdLookups, 1);
      final events = identityLookupEvents(logLines).toList();
      expect(events, hasLength(1));
      expect(events.single, contains('phase=initial_reconcile'));
      expect(events.single, isNot(contains('phase=public_query')));
    },
  );

  test('successful initialization is refreshed after reconciliation', () async {
    final logLines = captureLogLines();
    final service = _FakeRevenueCatService()..initializeOnNextEnsure = true;
    service.appUserIdOutcomes.addAll([
      'stale-identified-user',
      r'$RCAnonymousID:current',
    ]);
    addTearDown(service.dispose);

    final identity = await service.getAppUserId();

    expect(identity.state, RevenueCatIdentityState.anonymous);
    expect(identity.appUserId, r'$RCAnonymousID:current');
    expect(service.appUserIdLookups, 2);
    expect(service.operations, ['unlink']);
    expect(identityLookupEvents(logLines), isEmpty);
  });

  test('authenticated pre-logout lookup failure is reported once', () async {
    final logLines = captureLogLines();
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    await service.onAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-a')),
    );
    service.appUserIdError = StateError('pre-logout identity failure');

    await service.onAuthStateChange(
      const AuthState(AuthChangeEvent.signedOut, null),
    );

    expect(service.appUserIdLookups, 1);
    final events = identityLookupEvents(logLines).toList();
    expect(events, hasLength(1));
    expect(events.single, contains('phase=pre_logout'));
    expect(events.single, contains('expectedState=authenticated'));
  });

  test(
    'persisted identified SDK user is reset without a Supabase session',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);

      await service.reconcileInitialIdentity('user-a', null);

      expect(service.operations, ['unlink']);
      expect(service.currentStatus.userId, isNull);
      expect(service.currentStatus.verification, EntitlementVerification.store);
      expect(service.currentStatus.effectivelyPro, isFalse);
    },
  );

  test(
    'sign-in and initial-session events automatically link RevenueCat',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);

      await service.onAuthStateChange(
        AuthState(AuthChangeEvent.initialSession, _session('user-a')),
      );
      await service.onAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session('user-b')),
      );

      expect(service.operations, ['link:user-a', 'link:user-b']);
    },
  );

  test(
    'identity transition publishes unknown before async relinking',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      final statuses = <SubscriptionStatus>[];
      final subscription = service.statusStream.listen(statuses.add);
      addTearDown(subscription.cancel);

      service.prepareForAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session('user-b')),
      );
      await Future<void>.delayed(Duration.zero);

      expect(statuses.single.userId, 'user-b');
      expect(statuses.single.verification, EntitlementVerification.unknown);
    },
  );

  test('sign-out always resets RevenueCat to anonymous', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);

    await service.onAuthStateChange(
      const AuthState(AuthChangeEvent.signedOut, null),
    );

    expect(service.operations, ['unlink']);
    expect(service.currentStatus.userId, isNull);
    expect(service.currentStatus.verification, EntitlementVerification.store);
    expect(service.currentStatus.effectivelyPro, isFalse);
  });

  test('a failed transition does not poison later auth changes', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.throwOnNextLink = true;

    await service.onAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-a')),
    );
    await service.onAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-b')),
    );

    expect(service.operations, ['link:user-a', 'link:user-b']);
  });

  test('account transitions are serialized so late links cannot win', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    final firstOperation = Completer<void>();
    service.holdNextOperation = firstOperation;

    final first = service.onAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-a')),
    );
    await Future<void>.delayed(Duration.zero);
    expect(service.operations, ['link:user-a']);

    final second = service.onAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-b')),
    );
    final signOut = service.onAuthStateChange(
      const AuthState(AuthChangeEvent.signedOut, null),
    );

    firstOperation.complete();
    await Future.wait([first, second, signOut]);

    expect(service.operations, ['link:user-a', 'unlink']);
  });

  test(
    'purchase waits for the expected account link before charging',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      final firstOperation = Completer<void>();
      service.holdNextOperation = firstOperation;
      final auth = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
      service.prepareForAuthStateChange(auth);
      final linking = service.onAuthStateChange(auth);
      await Future<void>.delayed(Duration.zero);
      final package = _MockPackage();
      when(() => package.identifier).thenReturn('test-package');

      final purchase = service.purchasePackage(package);
      await Future<void>.delayed(Duration.zero);

      expect(service.operations, ['link:user-a']);
      firstOperation.complete();
      await linking;
      final result = await purchase;

      expect(result, isA<PurchaseSuccess>());
      expect(service.operations, ['link:user-a', 'purchase']);
      expect(service.currentStatus.userId, 'user-a');
      expect(service.currentStatus.isPro, isTrue);
    },
  );

  test('failed account link prevents a store charge', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.throwOnNextLink = true;
    service.prepareForAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-a')),
    );
    final package = _MockPackage();
    when(() => package.identifier).thenReturn('test-package');

    final result = await service.purchasePackage(package);

    expect(result, isA<PurchaseFailure>());
    expect(
      (result as PurchaseFailure).errorCode,
      PurchaseFailure.identityChangedErrorCode,
    );
    expect(service.operations, ['link:user-a']);
  });

  test(
    'auth transitions wait for an in-flight purchase SDK mutation',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      final auth = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
      service.prepareForAuthStateChange(auth);
      await service.onAuthStateChange(auth);
      final holdPurchase = Completer<void>();
      service.holdNextPurchase = holdPurchase;
      final package = _MockPackage();
      when(() => package.identifier).thenReturn('test-package');

      final purchase = service.purchasePackage(package);
      await Future<void>.delayed(Duration.zero);
      const signedOut = AuthState(AuthChangeEvent.signedOut, null);
      service.prepareForAuthStateChange(signedOut);
      final signOut = service.onAuthStateChange(signedOut);
      await Future<void>.delayed(Duration.zero);

      expect(service.operations, ['link:user-a', 'purchase']);
      holdPurchase.complete();
      final result = await purchase;
      await signOut;

      expect(result, isA<PurchaseFailure>());
      expect(service.operations, ['link:user-a', 'purchase', 'unlink']);
      expect(service.currentStatus.userId, isNull);
      expect(service.currentStatus.verification, EntitlementVerification.store);
    },
  );

  test('signed-out anonymous identity cannot start a purchase', () async {
    final logs = captureLogLines();
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    await service.onAuthStateChange(
      const AuthState(AuthChangeEvent.signedOut, null),
    );
    service.purchaseResult = _customerInfo(r'$RCAnonymousID:test', paid: true);
    final package = _MockPackage();
    when(() => package.identifier).thenReturn('test-package');

    final result = await service.purchasePackage(package);

    expect(result, isA<PurchaseFailure>());
    expect(service.operations, ['unlink']);
    expect(service.currentStatus.userId, isNull);
    expect(service.currentStatus.isPro, isFalse);
    expect(logs.join(), contains('subscription.purchase.failed'));
    expect(logs.join(), contains('subscription_account_required'));
  });

  test('recovery-phrase account settles to its UUID before purchase', () async {
    const account = '11111111-1111-4111-8111-111111111111';
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    final auth = AuthState(AuthChangeEvent.signedIn, _session(account));
    service.prepareForAuthStateChange(auth);
    service.purchaseResult = _customerInfo(account, paid: true);
    expect(
      await service.purchasePackage(_MockPackage()),
      isA<PurchaseSuccess>(),
    );
    expect(service.appUserIdResult, account);
    expect(service.operations, ['link:$account', 'purchase']);
  });

  test(
    'an unsettled anonymous SDK identity cannot charge an account',
    () async {
      final logs = captureLogLines();
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      await service.onAuthStateChange(
        AuthState(AuthChangeEvent.signedIn, _session('user-a')),
      );
      service.appUserIdResult = r'$RCAnonymousID:unsettled';
      expect(
        await service.purchasePackage(_MockPackage()),
        isA<PurchaseFailure>(),
      );
      expect(service.operations, ['link:user-a']);
      expect(logs.join(), contains('subscription.purchase.failed'));
      expect(logs.join(), contains('subscription_account_required'));
    },
  );

  for (final testCase in [
    (
      periodType: 'trial',
      productPlanId: RevenueCatService.proAndroidMonthlyPlanId,
      expectedPlanId: 'pro_monthly',
    ),
    (
      periodType: 'intro',
      productPlanId: RevenueCatService.proAndroidYearlyPlanId,
      expectedPlanId: 'pro_yearly',
    ),
  ]) {
    test('active Play ${testCase.periodType} entitlement maps to '
        '${testCase.expectedPlanId} Pro', () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      final auth = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
      service.prepareForAuthStateChange(auth);
      await service.onAuthStateChange(auth);
      service.purchaseResult = _customerInfo(
        'user-a',
        paid: true,
        periodType: testCase.periodType,
        productPlanId: testCase.productPlanId,
      );
      final package = _MockPackage();
      when(() => package.identifier).thenReturn('test-package');

      final result = await service.purchasePackage(package);

      expect(result, isA<PurchaseSuccess>());
      final status = (result as PurchaseSuccess).status;
      expect(status.isPro, isTrue);
      expect(status.planId, testCase.expectedPlanId);
      expect(status.verification, EntitlementVerification.store);
    });
  }

  test(
    'restore waits for the expected account link before SDK access',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      final firstOperation = Completer<void>();
      service.holdNextOperation = firstOperation;
      final auth = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
      service.prepareForAuthStateChange(auth);
      final linking = service.onAuthStateChange(auth);
      await Future<void>.delayed(Duration.zero);

      final restore = service.restorePurchases();
      await Future<void>.delayed(Duration.zero);

      expect(service.operations, ['link:user-a']);
      firstOperation.complete();
      await linking;
      final result = await restore;

      expect(result, isA<PurchaseSuccess>());
      expect(service.operations, ['link:user-a', 'restore']);
      expect(service.currentStatus.userId, 'user-a');
      expect(service.currentStatus.isPro, isTrue);
    },
  );

  test(
    'empty restore has its own outcome and is not logged as a failure',
    () async {
      final logLines = captureLogLines();
      final service = _FakeRevenueCatService()
        ..restoreResult = _customerInfo(r'$RCAnonymousID:test');
      addTearDown(service.dispose);

      final result = await service.restorePurchases();

      expect(result, isA<PurchaseFailure>());
      expect(
        (result as PurchaseFailure).errorCode,
        PurchaseFailure.nothingToRestoreErrorCode,
      );
      expect(service.operations, ['restore']);
      expect(
        logLines.join('\n'),
        contains(LogEvents.subscriptionRestoreObserved.id),
      );
      expect(
        logLines.join('\n'),
        isNot(contains(LogEvents.subscriptionRestoreFailed.id)),
      );
    },
  );

  test('Play restore refusal returns and logs a stable store code', () async {
    final logLines = captureLogLines();
    final service = _FakeRevenueCatService()
      ..restoreError = const BillingException(
        PlatformStatus.failed,
        code: 'purchaseNotAllowedError',
      );
    addTearDown(service.dispose);

    final result = await service.restorePurchases();

    expect(
      (result as PurchaseFailure).errorCode,
      AppErrorCode.subscriptionStoreUnavailable,
    );
    expect(
      logLines,
      contains(
        allOf(
          contains('event=subscription.restore_purchases.blocked'),
          contains('errorCode=subscription_store_unavailable'),
          contains('providerCode=purchase_not_allowed_error'),
          contains('errorRuntimeType=ApplicationError'),
        ),
      ),
    );
  });

  test('restore timeout retains an unknown outcome code and event', () async {
    final logLines = captureLogLines();
    final service = _FakeRevenueCatService()
      ..restoreError = const BillingException(
        PlatformStatus.timedOut,
        code: 'timedOut',
      );
    addTearDown(service.dispose);
    final result = await service.restorePurchases();
    expect(
      (result as PurchaseFailure).errorCode,
      AppErrorCode.subscriptionReadOutcomeUnknown,
    );
    expect(
      logLines.join('\n'),
      contains('subscription.restore_purchases.timed_out'),
    );
    expect(
      logLines.join('\n'),
      isNot(contains('subscription.restore_purchases.failed')),
    );
  });

  test('SDK restore errors are not mistaken for an empty store', () async {
    final logLines = captureLogLines();
    final service = _FakeRevenueCatService()
      ..restoreError = StateError('store unavailable');
    addTearDown(service.dispose);

    final result = await service.restorePurchases();

    expect(result, isA<PurchaseFailure>());
    expect(
      (result as PurchaseFailure).errorCode,
      isNot(PurchaseFailure.nothingToRestoreErrorCode),
    );
    expect(
      logLines.join('\n'),
      contains('errorCode=subscription_restore_failed'),
    );
    expect(
      logLines.join('\n'),
      contains(LogEvents.subscriptionRestoreFailed.id),
    );
  });

  test(
    'superseded login result cannot mutate or publish as next user',
    () async {
      final service = _FakeRevenueCatService();
      addTearDown(service.dispose);
      final statuses = <SubscriptionStatus>[];
      final subscription = service.statusStream.listen(statuses.add);
      addTearDown(subscription.cancel);
      final firstOperation = Completer<void>();
      service.holdNextOperation = firstOperation;
      service.loginResults['user-a'] = _customerInfo(
        'user-a',
        paid: true,
        requestDate: DateTime.utc(2026, 7, 19, 12),
      );

      final authA = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
      service.prepareForAuthStateChange(authA);
      final first = service.onAuthStateChange(authA);
      await Future<void>.delayed(Duration.zero);

      final authB = AuthState(AuthChangeEvent.signedIn, _session('user-b'));
      service.prepareForAuthStateChange(authB);
      final second = service.onAuthStateChange(authB);
      firstOperation.complete();
      await Future.wait([first, second]);
      await Future<void>.delayed(Duration.zero);

      expect(
        statuses.where(
          (status) =>
              status.userId == 'user-b' &&
              status.planId == 'pro_monthly' &&
              status.verification == EntitlementVerification.store,
        ),
        isEmpty,
      );
      expect(service.isAccountIdentitySettled, isTrue);
      expect(service.isLinkedToAccount, isFalse);
      expect(service.currentStatus.userId, 'user-b');
      expect(service.currentStatus.isPro, isFalse);

      final statusCount = statuses.length;
      service.emitCustomerInfo(
        _customerInfo(
          'user-a',
          paid: true,
          requestDate: DateTime.utc(2026, 7, 19, 11),
        ),
      );
      await Future<void>.delayed(Duration.zero);

      expect(statuses.length, statusCount);
      expect(service.currentStatus.userId, 'user-b');
      expect(service.currentStatus.isPro, isFalse);
    },
  );

  test('authenticated pre-link BillingCustomer remains unknown', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = service.statusStream.listen(statuses.add);
    addTearDown(subscription.cancel);

    service.prepareForAuthStateChange(
      AuthState(AuthChangeEvent.signedIn, _session('user-b')),
    );
    service.emitCustomerInfo(_customerInfo(r'$RCAnonymousID:old'));
    await Future<void>.delayed(Duration.zero);

    expect(statuses, isNotEmpty);
    expect(
      statuses.every(
        (status) => status.verification == EntitlementVerification.unknown,
      ),
      isTrue,
    );
    expect(service.currentStatus.verification, EntitlementVerification.unknown);
  });

  test('current auth generation links and recovers store status', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = service.statusStream.listen(statuses.add);
    addTearDown(subscription.cancel);
    service.loginResults['user-b'] = _customerInfo('user-b', paid: true);
    final authB = AuthState(AuthChangeEvent.signedIn, _session('user-b'));

    service.prepareForAuthStateChange(authB);
    await service.onAuthStateChange(authB);
    await Future<void>.delayed(Duration.zero);

    expect(statuses.last.userId, 'user-b');
    expect(statuses.last.planId, 'pro_monthly');
    expect(statuses.last.verification, EntitlementVerification.store);
    expect(service.currentStatus, statuses.last);
  });

  test('live Android yearly base plan maps to yearly Pro', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.loginResults['user-b'] = _customerInfo(
      'user-b',
      paid: true,
      productPlanId: RevenueCatService.proAndroidYearlyPlanId,
    );
    final auth = AuthState(AuthChangeEvent.signedIn, _session('user-b'));

    service.prepareForAuthStateChange(auth);
    await service.onAuthStateChange(auth);

    expect(service.currentStatus.isPro, isTrue);
    expect(service.currentStatus.planId, 'pro_yearly');
    expect(service.currentStatus.verification, EntitlementVerification.store);
  });

  test('sandbox entitlement cannot grant mobile Pro', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.loginResults['user-b'] = _customerInfo(
      'user-b',
      paid: true,
      sandbox: true,
    );
    final auth = AuthState(AuthChangeEvent.signedIn, _session('user-b'));

    service.prepareForAuthStateChange(auth);
    await service.onAuthStateChange(auth);

    expect(service.currentStatus.isPro, isFalse);
    expect(service.currentStatus.verification, EntitlementVerification.store);
    expect(service.isPro, isFalse);
  });

  test('Tip Jar product cannot grant mobile Pro', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.loginResults['user-b'] = _customerInfo(
      'user-b',
      paid: true,
      productId: RevenueCatService.tipSmallProductId,
      productPlanId: null,
    );
    final auth = AuthState(AuthChangeEvent.signedIn, _session('user-b'));

    service.prepareForAuthStateChange(auth);
    await service.onAuthStateChange(auth);

    expect(service.currentStatus.isPro, isFalse);
    expect(service.currentStatus.verification, EntitlementVerification.store);
    expect(service.isPro, isFalse);
  });

  test('Test Store product cannot grant mobile Pro', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.loginResults['user-b'] = _customerInfo(
      'user-b',
      paid: true,
      store: BillingStore.other,
    );
    final auth = AuthState(AuthChangeEvent.signedIn, _session('user-b'));

    service.prepareForAuthStateChange(auth);
    await service.onAuthStateChange(auth);

    expect(service.currentStatus.isPro, isFalse);
    expect(service.currentStatus.verification, EntitlementVerification.store);
  });

  test('mobile Pro entitlement requires a future expiry', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    service.loginResults['user-b'] = _customerInfo(
      'user-b',
      paid: true,
      expirationDate: null,
    );
    final auth = AuthState(AuthChangeEvent.signedIn, _session('user-b'));

    service.prepareForAuthStateChange(auth);
    await service.onAuthStateChange(auth);

    expect(service.currentStatus.isPro, isFalse);
    expect(service.currentStatus.verification, EntitlementVerification.store);
    expect(service.isPro, isFalse);
  });

  test('management URL cannot cross an auth transition', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    final auth = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
    service.prepareForAuthStateChange(auth);
    await service.onAuthStateChange(auth);
    service.refreshResult = _customerInfo(
      'user-a',
      paid: true,
      managementUrl: 'https://play.google.com/account/subscriptions',
    );

    expect(
      await service.getManagementUrl(),
      'https://play.google.com/account/subscriptions',
    );

    final holdCustomerInfo = Completer<void>();
    service.holdNextCustomerInfo = holdCustomerInfo;
    final staleUrl = service.getManagementUrl();
    await Future<void>.delayed(Duration.zero);
    const signedOut = AuthState(AuthChangeEvent.signedOut, null);
    service.prepareForAuthStateChange(signedOut);
    final signOut = service.onAuthStateChange(signedOut);

    holdCustomerInfo.complete();
    expect(await staleUrl, isNull);
    await signOut;
  });

  test('late BillingCustomer after dispose is ignored safely', () {
    final service = _FakeRevenueCatService();
    service.dispose();

    expect(
      () => service.emitCustomerInfo(_customerInfo('user-a', paid: true)),
      returnsNormally,
    );
  });

  test('sign-out remains final after late login and BillingCustomer', () async {
    final service = _FakeRevenueCatService();
    addTearDown(service.dispose);
    final statuses = <SubscriptionStatus>[];
    final subscription = service.statusStream.listen(statuses.add);
    addTearDown(subscription.cancel);
    final firstOperation = Completer<void>();
    service.holdNextOperation = firstOperation;
    service.loginResults['user-a'] = _customerInfo('user-a', paid: true);
    final authA = AuthState(AuthChangeEvent.signedIn, _session('user-a'));
    service.prepareForAuthStateChange(authA);
    final first = service.onAuthStateChange(authA);
    await Future<void>.delayed(Duration.zero);

    const signedOut = AuthState(AuthChangeEvent.signedOut, null);
    service.prepareForAuthStateChange(signedOut);
    final signOut = service.onAuthStateChange(signedOut);
    firstOperation.complete();
    await Future.wait([first, signOut]);
    service.emitCustomerInfo(_customerInfo('user-a', paid: true));
    await Future<void>.delayed(Duration.zero);

    expect(service.isLinkedToAccount, isFalse);
    expect(statuses.last.userId, isNull);
    expect(statuses.last.verification, EntitlementVerification.store);
    expect(statuses.last.effectivelyPro, isFalse);
  });
}
