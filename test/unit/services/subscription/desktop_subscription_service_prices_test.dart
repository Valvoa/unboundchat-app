// SPDX-License-Identifier: MIT
/// Desktop plan prices come from RevenueCat, never from a literal.
///
/// The bug these tests pin: desktop had no offerings call at all, so the
/// paywall rendered compiled-in `$12` / `$96` amounts to users billed in
/// another currency. Every failure path here must degrade to "no price",
/// which the UI renders as `l10n.priceUnavailable` — never a number.
library;

import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/intl.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/desktop_subscription_service.dart';
import 'package:unboundchat/services/subscription/revenuecat_product_catalog.dart';

class _MockDio extends Mock implements Dio {
  @override
  BaseOptions options = BaseOptions();
}

void main() {
  late _MockDio dio;
  late DesktopSubscriptionService service;

  setUp(() {
    dio = _MockDio();
    service = _service(dio);
  });

  tearDown(() => service.dispose());

  test('both Web Billing steps are called with the documented URLs', () async {
    _respondWithLiveCatalog(dio);

    await service.fetchPlanPrices(appUserId: 'user-1');

    final captured = verify(
      () => dio.get<dynamic>(
        captureAny(),
        queryParameters: captureAny(named: 'queryParameters'),
        options: captureAny(named: 'options'),
      ),
    ).captured;
    expect(
      captured[0],
      'https://api.revenuecat.com/v1/subscribers/user-1/offerings',
    );
    expect(captured[1], isNull);
    expect((captured[2] as Options).headers, {'X-Platform': 'rc_billing'});
    expect(
      captured[3],
      'https://api.revenuecat.com/rcbilling/v1/subscribers/user-1/products',
    );
    expect(captured[4], {
      'id': [RevenueCatProductCatalog.webYearlyProductId],
    });
    expect((captured[5] as Options).headers, {'X-Platform': 'rc_billing'});
  });

  test('anonymous pricing id is used when nobody is signed in', () async {
    _respondWithLiveCatalog(dio);

    await service.fetchPlanPrices();

    final paths = verify(
      () => dio.get<dynamic>(
        captureAny(),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    ).captured;
    const anonymous = DesktopSubscriptionService.anonymousPricingUserId;
    expect(
      paths.first,
      'https://api.revenuecat.com/v1/subscribers/$anonymous/offerings',
    );
  });

  test(
    'the live yearly product prices at EUR 19.99 with a one-month trial',
    () async {
      _respondWithLiveCatalog(dio);

      final prices = await service.fetchPlanPrices(appUserId: 'user-1');

      expect(prices.yearly, isNotNull);
      expect(prices.yearly!.planId, 'pro_yearly');
      expect(prices.yearly!.amount, closeTo(19.99, 0.0001));
      expect(prices.yearly!.currencyCode, 'EUR');
      expect(prices.yearly!.trialPeriodDuration, 'P1M');
      expect(prices.offersTrial, isTrue);
      // Monthly is absent from Web Billing today, so its tile must hide.
      expect(prices.monthly, isNull);

      expect(
        NumberFormat.simpleCurrency(
          locale: 'de_DE',
          name: prices.yearly!.currencyCode,
          decimalDigits: 2,
        ).format(prices.yearly!.amount),
        contains('€'),
      );
    },
  );

  test('a P1M product prices as monthly, in its own currency', () async {
    _respondWithCatalog(
      dio,
      productIds: const ['pro_monthly_web', 'pro_yearly_web'],
      productDetails: [
        _productDetail(
          identifier: 'pro_monthly_web',
          period: 'P1M',
          amountMicros: 2990000,
          currency: 'USD',
        ),
        _productDetail(
          identifier: 'pro_yearly_web',
          period: 'P1Y',
          amountMicros: 19990000,
          currency: 'USD',
        ),
      ],
    );

    final prices = await service.fetchPlanPrices(appUserId: 'user-1');

    expect(prices.monthly!.planId, 'pro_monthly');
    expect(prices.monthly!.amount, closeTo(2.99, 0.0001));
    expect(prices.monthly!.currencyCode, 'USD');
    expect(prices.yearly!.amount, closeTo(19.99, 0.0001));
    expect(
      NumberFormat.simpleCurrency(
        locale: 'en_US',
        name: prices.yearly!.currencyCode,
        decimalDigits: 2,
      ).format(prices.yearly!.amount),
      r'$19.99',
    );
  });

  test(
    'a purchase-option base price stands in for a missing current_price',
    () async {
      _respondWithCatalog(
        dio,
        productIds: const ['pro_yearly_web'],
        productDetails: [
          {
            'identifier': 'pro_yearly_web',
            'product_type': 'subscription',
            'normal_period_duration': 'P1Y',
            'purchase_options': {
              'base_option': {
                'base': {
                  'cycle_count': 1,
                  'period_duration': 'P1Y',
                  'price': {
                    'amount': 1999,
                    'amount_micros': 19990000,
                    'currency': 'gbp',
                  },
                },
                'trial': null,
              },
            },
          },
        ],
      );

      final prices = await service.fetchPlanPrices(appUserId: 'user-1');

      expect(prices.yearly!.amount, closeTo(19.99, 0.0001));
      expect(prices.yearly!.currencyCode, 'GBP');
      expect(prices.offersTrial, isFalse);
    },
  );

  test('a product with an unknown billing period is never priced', () async {
    _respondWithCatalog(
      dio,
      productIds: const ['pro_lifetime_web'],
      productDetails: [
        _productDetail(
          identifier: 'pro_lifetime_web',
          period: 'P10Y',
          amountMicros: 49990000,
          currency: 'EUR',
        ),
      ],
    );

    final prices = await service.fetchPlanPrices(appUserId: 'user-1');

    expect(prices.isEmpty, isTrue);
    expect(prices.offersTrial, isNull);
  });

  test(
    'an offering with no packages never reaches the products step',
    () async {
      when(
        () => dio.get<dynamic>(
          any(that: contains('/offerings')),
          queryParameters: any(named: 'queryParameters'),
          options: any(named: 'options'),
        ),
      ).thenAnswer(
        (_) async => _ok({
          'current_offering_id': 'default',
          'offerings': [
            {'identifier': 'default', 'packages': <dynamic>[]},
          ],
        }),
      );

      final prices = await service.fetchPlanPrices(appUserId: 'user-1');

      expect(prices.isEmpty, isTrue);
      verifyNever(
        () => dio.get<dynamic>(
          any(that: contains('/rcbilling/')),
          queryParameters: any(named: 'queryParameters'),
          options: any(named: 'options'),
        ),
      );
    },
  );

  test('HTTP 500 on the products step yields no price and one event', () async {
    final logLines = _captureLogs();
    _respondWithOfferings(dio, productIds: const ['pro_yearly_web']);
    when(
      () => dio.get<dynamic>(
        any(that: contains('/rcbilling/')),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    ).thenAnswer(
      (_) async => Response<dynamic>(
        requestOptions: RequestOptions(path: '/products'),
        statusCode: 500,
        data: 'upstream exploded',
      ),
    );

    final prices = await service.fetchPlanPrices(appUserId: 'user-1');

    expect(prices.isEmpty, isTrue);
    expect(
      logLines.where(
        (line) =>
            (line.contains('offerings_load.failed') ||
            line.contains('offerings_load.timed_out')),
      ),
      hasLength(1),
    );
    expect(logLines.join('\n'), contains('500'));
    expect(
      logLines.join('\n'),
      contains('errorCode=subscription_offerings_load_failed'),
    );
    expect(logLines.join('\n'), isNot(contains('upstream exploded')));
    expect(logLines.join('\n'), isNot(contains('rcb_test_public_key')));
  });

  test('receive timeout is an unknown outcome, not a price', () async {
    final logLines = _captureLogs();
    when(
      () => dio.get<dynamic>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    ).thenThrow(
      DioException(
        requestOptions: RequestOptions(path: '/offerings'),
        type: DioExceptionType.receiveTimeout,
      ),
    );

    final prices = await service.fetchPlanPrices(appUserId: 'user-1');

    expect(prices.isEmpty, isTrue);
    expect(
      logLines.join('\n'),
      contains('event=subscription.offerings_load.timed_out'),
    );
    expect(
      logLines.join('\n'),
      contains('errorCode=subscription_read_outcome_unknown'),
    );
    expect(
      logLines.where(
        (line) =>
            (line.contains('offerings_load.failed') ||
            line.contains('offerings_load.timed_out')),
      ),
      hasLength(1),
    );
  });

  test(
    'a bounded deadline breach is an unknown outcome, not a price',
    () async {
      when(
        () => dio.get<dynamic>(
          any(),
          queryParameters: any(named: 'queryParameters'),
          options: any(named: 'options'),
        ),
      ).thenThrow(TimeoutException('deadline'));

      final prices = await service.fetchPlanPrices(appUserId: 'user-1');

      expect(prices.isEmpty, isTrue);
      expect(prices.monthly, isNull);
    },
  );

  test('malformed payloads yield no price', () async {
    for (final body in <dynamic>[
      'not json at all',
      <String, dynamic>{},
      {'offerings': 'nope'},
      {
        'current_offering_id': 'default',
        'offerings': [
          {
            'identifier': 'default',
            'packages': [
              {'platform_product_identifier': 'pro_yearly_web'},
            ],
          },
        ],
        'product_details': 'nope',
      },
    ]) {
      final localDio = _MockDio();
      final localService = _service(localDio);
      addTearDown(localService.dispose);
      when(
        () => localDio.get<dynamic>(
          any(),
          queryParameters: any(named: 'queryParameters'),
          options: any(named: 'options'),
        ),
      ).thenAnswer((_) async => _ok(body));

      final prices = await localService.fetchPlanPrices(appUserId: 'user-1');

      expect(prices.isEmpty, isTrue, reason: 'body: $body');
    }
  });

  test('an unconfigured key never reaches the network', () async {
    final guardedDio = _MockDio();
    final guarded = DesktopSubscriptionService(
      dio: guardedDio,
      webApiKey: 'YOUR_REVENUECAT_WEB_API_KEY',
      webPurchaseLinkToken: 'YOUR_WEB_PURCHASE_LINK_TOKEN',
      urlLauncher: (uri, {required mode}) async => true,
    );
    addTearDown(guarded.dispose);

    final prices = await guarded.fetchPlanPrices(appUserId: 'user-1');

    expect(prices.isEmpty, isTrue);
    verifyNever(
      () => guardedDio.get<dynamic>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    );
  });

  test('a successful read is cached for the session', () async {
    _respondWithLiveCatalog(dio);

    await service.fetchPlanPrices(appUserId: 'user-1');
    await service.fetchPlanPrices(appUserId: 'user-1');

    verify(
      () => dio.get<dynamic>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    ).called(2);
  });

  test('a failed read is not cached', () async {
    when(
      () => dio.get<dynamic>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    ).thenThrow(
      DioException(
        requestOptions: RequestOptions(path: '/offerings'),
        type: DioExceptionType.connectionError,
      ),
    );

    await service.fetchPlanPrices(appUserId: 'user-1');
    await service.fetchPlanPrices(appUserId: 'user-1');

    verify(
      () => dio.get<dynamic>(
        any(),
        queryParameters: any(named: 'queryParameters'),
        options: any(named: 'options'),
      ),
    ).called(2);
  });
}

List<String> _captureLogs() {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return lines;
}

DesktopSubscriptionService _service(_MockDio dio) {
  return DesktopSubscriptionService(
    dio: dio,
    webApiKey: 'rcb_test_public_key',
    webPurchaseLinkToken: 'configured_purchase_link',
    urlLauncher: (uri, {required mode}) async => true,
  );
}

Response<dynamic> _ok(dynamic data) {
  return Response<dynamic>(
    requestOptions: RequestOptions(path: '/web-billing'),
    statusCode: 200,
    data: data,
  );
}

/// The `product_details` shape RevenueCat returns today.
Map<String, dynamic> _productDetail({
  required String identifier,
  required String period,
  required int amountMicros,
  required String currency,
  String? trialPeriod,
}) {
  final price = {
    'amount': amountMicros ~/ 10000,
    'amount_micros': amountMicros,
    'currency': currency,
  };
  return {
    'identifier': identifier,
    'product_type': 'subscription',
    'normal_period_duration': period,
    'current_price': price,
    'purchase_options': {
      'base_option': {
        'base': {'cycle_count': 1, 'period_duration': period, 'price': price},
        if (trialPeriod != null)
          'trial': {
            'cycle_count': 1,
            'period_duration': trialPeriod,
            'price': null,
          },
      },
    },
  };
}

/// Step 1 only: the offerings payload, which carries identifiers and no price.
void _respondWithOfferings(_MockDio dio, {required List<String> productIds}) {
  when(
    () => dio.get<dynamic>(
      any(that: contains('/offerings')),
      queryParameters: any(named: 'queryParameters'),
      options: any(named: 'options'),
    ),
  ).thenAnswer(
    (_) async => _ok({
      'current_offering_id': 'default',
      'offerings': [
        {
          'identifier': 'default',
          'packages': [
            for (final id in productIds)
              {
                'identifier': id.contains('monthly')
                    ? r'$rc_monthly'
                    : r'$rc_annual',
                'platform_product_identifier': id,
                'web_checkout_url': 'https://pay.rev.cat/test/user-1',
              },
          ],
        },
      ],
    }),
  );
}

/// Both steps wired together.
void _respondWithCatalog(
  _MockDio dio, {
  required List<String> productIds,
  required List<Map<String, dynamic>> productDetails,
}) {
  _respondWithOfferings(dio, productIds: productIds);
  when(
    () => dio.get<dynamic>(
      any(that: contains('/rcbilling/')),
      queryParameters: any(named: 'queryParameters'),
      options: any(named: 'options'),
    ),
  ).thenAnswer((_) async => _ok({'product_details': productDetails}));
}

/// The catalog as it exists in production today: one yearly Web Billing
/// product at EUR 19.99 with a one-month trial, and no monthly product.
void _respondWithLiveCatalog(_MockDio dio) {
  _respondWithCatalog(
    dio,
    productIds: const [RevenueCatProductCatalog.webYearlyProductId],
    productDetails: [
      _productDetail(
        identifier: RevenueCatProductCatalog.webYearlyProductId,
        period: 'P1Y',
        amountMicros: 19990000,
        currency: 'EUR',
        trialPeriod: 'P1M',
      ),
    ],
  );
}
