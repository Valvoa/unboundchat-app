// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../helpers/deployment_fixtures.dart';

class _MockDio extends Mock implements Dio {
  @override
  BaseOptions options = BaseOptions();
}

final class _FailIfRequestedAdapter implements HttpClientAdapter {
  int requestCount = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requestCount++;
    throw StateError('Unconfigured Web Billing reached the network');
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  late _MockDio dio;
  late DesktopSubscriptionService service;
  late List<Uri> launchedUrls;

  setUp(() {
    // Checkout uses the build profile's anonymous email domain to omit the email.
    if (!BackendBuildProfile.selected.isConfigured) {
      final previous = BackendBuildProfile.debugSelectedOverride;
      BackendBuildProfile.debugSelectedOverride =
          BackendBuildProfile.fromValues({
            ...DeploymentFixtures.values('production'),
            BackendBuildProfileDefines.hermesEnvironment: 'off',
          });
      addTearDown(() => BackendBuildProfile.debugSelectedOverride = previous);
    }

    dio = _MockDio();
    launchedUrls = <Uri>[];
    service = DesktopSubscriptionService(
      dio: dio,
      authenticatedAccountId: () => 'user-1',
      webApiKey: 'rcb_test_public_key',
      webPurchaseLinkToken: 'configured_purchase_link',
      urlLauncher: (uri, {required mode}) async {
        launchedUrls.add(uri);
        return true;
      },
    );
  });

  tearDown(() {
    service.dispose();
  });

  test('checkout refuses accountless and forged account attribution', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    String? account;
    final guarded = DesktopSubscriptionService(
      dio: dio,
      webApiKey: 'rcb_test_public_key',
      webPurchaseLinkToken: 'configured_purchase_link',
      authenticatedAccountId: () => account,
      urlLauncher: (uri, {required mode}) async {
        launchedUrls.add(uri);
        return true;
      },
    );
    addTearDown(guarded.dispose);
    expect(await guarded.openCheckout('user-1'), false);
    account = 'another-account';
    expect(await guarded.openCheckout('user-1'), false);
    expect(launchedUrls, isEmpty);
    expect(logs.join(), contains('subscription.desktop_checkout.blocked'));
    expect(logs.join(), contains('subscription_account_required'));
    account = 'user-1';
    expect(
      await guarded.openCheckout('user-1', email: 'uuid@anon.unboundchat.app'),
      true,
    );
    expect(launchedUrls.single.queryParameters, isEmpty);
  });

  test(
    'account switch during checkout cannot publish the old result',
    () async {
      String? account = 'user-1';
      final guarded = DesktopSubscriptionService(
        dio: dio,
        webApiKey: 'rcb_test_public_key',
        webPurchaseLinkToken: 'configured_purchase_link',
        authenticatedAccountId: () => account,
        urlLauncher: (uri, {required mode}) async {
          account = 'user-2';
          return true;
        },
      );
      addTearDown(guarded.dispose);
      expect(await guarded.openCheckout('user-1'), false);
    },
  );

  test(
    'checkout fences an A to B to A transition and auth stream errors',
    () async {
      final changes = StreamController<String?>.broadcast(sync: true);
      addTearDown(changes.close);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var failStream = false;
      final guarded = DesktopSubscriptionService(
        dio: dio,
        webApiKey: 'rcb_test_public_key',
        webPurchaseLinkToken: 'configured_purchase_link',
        authenticatedAccountId: () => 'user-1',
        authenticatedAccountChanges: changes.stream,
        urlLauncher: (uri, {required mode}) async {
          if (failStream) {
            changes.addError(StateError('auth_stream_unavailable'));
          } else {
            changes.add('user-2');
            changes.add('user-1');
          }
          return true;
        },
      );
      addTearDown(guarded.dispose);
      expect(await guarded.openCheckout('user-1'), false);
      expect(logs.join(), contains('subscription.desktop_checkout.blocked'));
      failStream = true;
      expect(await guarded.openCheckout('user-1'), false);
      expect(logs.join(), contains('account_observation_failed'));
      expect(logs.join(), contains('async_read_failed'));
    },
  );

  testWidgets('poll fences A to B to A while entitlement is pending', (
    tester,
  ) async {
    final changes = StreamController<String?>.broadcast(sync: true);
    addTearDown(changes.close);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final pending = Completer<Response<dynamic>>();
    when(() => dio.get(any())).thenAnswer((_) => pending.future);
    final guarded = DesktopSubscriptionService(
      dio: dio,
      webApiKey: 'rcb_test_public_key',
      webPurchaseLinkToken: 'configured_purchase_link',
      authenticatedAccountId: () => 'user-1',
      authenticatedAccountChanges: changes.stream,
    );
    addTearDown(guarded.dispose);
    final result = guarded.pollForPurchase('user-1');
    await tester.pump(const Duration(seconds: 3));
    changes.add('user-2');
    changes.add('user-1');
    pending.complete(
      Response<dynamic>(
        requestOptions: RequestOptions(),
        statusCode: 200,
        data: {
          'subscriber': {
            'entitlements': {
              RevenueCatService.proEntitlementId: {
                'product_identifier': RevenueCatService.proWebYearlyProductId,
              },
            },
            'subscriptions': {
              RevenueCatService.proWebYearlyProductId: _subscription(
                store: 'rc_billing',
              ),
            },
          },
        },
      ),
    );
    await tester.pump();
    expect((await result).verification, EntitlementVerification.unknown);
    expect(logs.join(), contains('subscription.desktop_checkout.blocked'));
  });

  test('live Android product and base plan grant Pro through REST', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.proAndroidSubscriptionId,
      entitlementPlanId: RevenueCatService.proAndroidMonthlyPlanId,
      subscriptions: {
        RevenueCatService.proAndroidSubscriptionId: _subscription(
          productPlanId: RevenueCatService.proAndroidMonthlyPlanId,
        ),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isTrue);
    expect(status.planId, 'pro_monthly');
    expect(status.status, SubscriptionPlanStatus.active);
    expect(status.verification, EntitlementVerification.store);
  });

  test('live RevenueCat Billing yearly product grants yearly Pro', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.proWebYearlyProductId,
      subscriptions: {
        RevenueCatService.proWebYearlyProductId: _subscription(
          store: 'rc_billing',
        ),
      },
    );

    final launched = await service.openCheckout(
      'user-1',
      email: 'subscriber@example.com',
    );
    final status = await service.checkEntitlement('user-1');

    expect(service.isConfigured, isTrue);
    expect(launched, isTrue);
    expect(launchedUrls, hasLength(1));
    expect(launchedUrls.single.host, 'pay.rev.cat');
    expect(launchedUrls.single.pathSegments, [
      'configured_purchase_link',
      'user-1',
    ]);
    expect(
      launchedUrls.single.queryParameters['email'],
      'subscriber@example.com',
    );
    expect(status.isPro, isTrue);
    expect(status.planId, 'pro_yearly');
  });

  test(
    'unconfigured web billing blocks browser and network operations',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final adapter = _FailIfRequestedAdapter();
      final guardedDio = Dio()..httpClientAdapter = adapter;
      var launchCount = 0;
      final guardedService = DesktopSubscriptionService(
        dio: guardedDio,
        webApiKey: 'YOUR_REVENUECAT_WEB_API_KEY',
        webPurchaseLinkToken: 'YOUR_WEB_PURCHASE_LINK_TOKEN',
        urlLauncher: (Uri uri, {required LaunchMode mode}) async {
          launchCount++;
          return true;
        },
      );
      addTearDown(guardedService.dispose);

      final launched = await guardedService.openCheckout('user-1');
      final checked = await guardedService.checkEntitlement('user-1');
      final polled = await guardedService.pollForPurchase('user-1');
      final managementUrl = await guardedService.getManagementUrl('user-1');

      expect(guardedService.isConfigured, isFalse);
      expect(launched, isFalse);
      expect(checked.isPro, isFalse);
      expect(checked.verification, EntitlementVerification.unknown);
      expect(polled.isPro, isFalse);
      expect(polled.verification, EntitlementVerification.store);
      expect(managementUrl, isNull);
      expect(adapter.requestCount, 0);
      expect(launchCount, 0);
      final blockedEvents = logLines.where(
        (line) => line.contains(
          'event=${LogEvents.subscriptionDesktopCheckoutBlocked.id}',
        ),
      );
      expect(blockedEvents, hasLength(4));
      expect(
        blockedEvents,
        everyElement(contains('reason=web_billing_unconfigured')),
      );
    },
  );

  test('Tip Jar purchase cannot grant desktop Pro', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.tipSmallProductId,
      subscriptions: {
        RevenueCatService.tipSmallProductId: _subscription(expiresDate: null),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isFalse);
    expect(status.verification, EntitlementVerification.store);
  });

  test('subscription without the exact entitlement cannot grant Pro', () async {
    _respondWithCustomerInfo(
      dio,
      subscriptions: {
        RevenueCatService.proAndroidSubscriptionId: _subscription(
          productPlanId: RevenueCatService.proAndroidYearlyPlanId,
        ),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isFalse);
  });

  test('sandbox Pro subscription cannot grant desktop Pro', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.proAndroidSubscriptionId,
      entitlementPlanId: RevenueCatService.proAndroidYearlyPlanId,
      subscriptions: {
        RevenueCatService.proAndroidSubscriptionId: _subscription(
          sandbox: true,
          productPlanId: RevenueCatService.proAndroidYearlyPlanId,
        ),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isFalse);
  });

  test('exact Android product on Test Store cannot grant Pro', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.proAndroidSubscriptionId,
      entitlementPlanId: RevenueCatService.proAndroidMonthlyPlanId,
      subscriptions: {
        RevenueCatService.proAndroidSubscriptionId: _subscription(
          productPlanId: RevenueCatService.proAndroidMonthlyPlanId,
          store: 'test_store',
        ),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isFalse);
  });

  test('production Pro subscription requires a server expiry', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.proAndroidSubscriptionId,
      entitlementPlanId: RevenueCatService.proAndroidMonthlyPlanId,
      subscriptions: {
        RevenueCatService.proAndroidSubscriptionId: _subscription(
          expiresDate: null,
          productPlanId: RevenueCatService.proAndroidMonthlyPlanId,
        ),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isFalse);
  });

  test('RevenueCat grace expiry is the desktop access boundary', () async {
    _respondWithCustomerInfo(
      dio,
      entitlementProduct: RevenueCatService.proAndroidSubscriptionId,
      entitlementPlanId: RevenueCatService.proAndroidYearlyPlanId,
      subscriptions: {
        RevenueCatService.proAndroidSubscriptionId: _subscription(
          expiresDate: '2020-01-01T00:00:00Z',
          graceExpiresDate: '2099-02-01T00:00:00Z',
          billingIssue: true,
          productPlanId: RevenueCatService.proAndroidYearlyPlanId,
        ),
      },
    );

    final status = await service.checkEntitlement('user-1');

    expect(status.isPro, isTrue);
    expect(status.status, SubscriptionPlanStatus.gracePeriod);
    expect(status.expiresAt, DateTime.utc(2099, 2));
  });
}

Map<String, dynamic> _subscription({
  bool sandbox = false,
  String? expiresDate = '2099-01-01T00:00:00Z',
  String? graceExpiresDate,
  bool billingIssue = false,
  String? productPlanId,
  String store = 'play_store',
}) {
  return {
    'product_plan_identifier': productPlanId,
    'is_sandbox': sandbox,
    'expires_date': expiresDate,
    'grace_period_expires_date': graceExpiresDate,
    'purchase_date': '2026-01-01T00:00:00Z',
    'original_purchase_date': '2026-01-01T00:00:00Z',
    'billing_issues_detected_at': billingIssue ? '2026-07-01T00:00:00Z' : null,
    'unsubscribe_detected_at': null,
    'refunded_at': null,
    'store': store,
  };
}

void _respondWithCustomerInfo(
  _MockDio dio, {
  String? entitlementProduct,
  String? entitlementPlanId,
  Map<String, dynamic> subscriptions = const {},
}) {
  when(() => dio.get<dynamic>(any())).thenAnswer(
    (_) async => Response<dynamic>(
      requestOptions: RequestOptions(path: '/subscribers/user-1'),
      statusCode: 200,
      data: {
        'subscriber': {
          'entitlements': {
            if (entitlementProduct != null)
              RevenueCatService.proEntitlementId: {
                'product_identifier': entitlementProduct,
                'product_plan_identifier': entitlementPlanId,
              },
          },
          'subscriptions': subscriptions,
        },
      },
    ),
  );
}
