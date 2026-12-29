// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/src/billing.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

class _StoreService extends RevenueCatService {
  _StoreService(super.client) : super(billing: PlayBilling());

  @override
  Future<bool> ensureSdkReadyForOperation(String operation) async => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('purchases_flutter');
  late SupabaseClient client;
  late RevenueCatService service;
  late List<String> logs;
  late List<String> methods;
  late Object failure;

  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    client = SupabaseClient('https://example.invalid', 'synthetic');
    service = _StoreService(client);
    logs = [];
    methods = [];
    AppLogger.instance.installSessionSink(logs.add);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, (call) async {
          methods.add(call.method);
          throw failure;
        });
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    service.dispose();
    await client.dispose();
    debugDefaultTargetPlatformOverride = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(channel, null);
  });

  // Numeric codes are the purchases_flutter native channel contract. Exercise
  // the real adapter so enum-name classification cannot drift from that wire.
  const cases = [
    ('1', 'cancelled', 'subscription_read_cancelled'),
    ('2', 'blocked', 'subscription_store_unavailable'),
    ('3', 'blocked', 'subscription_store_unavailable'),
    ('5', 'blocked', 'subscription_store_unavailable'),
    ('10', 'degraded', 'subscription_network_unavailable'),
    ('11', 'failed', 'subscription_store_credentials_invalid'),
    ('12', 'failed', 'subscription_response_invalid'),
    ('14', 'failed', 'subscription_store_configuration'),
    ('17', 'failed', 'subscription_store_credentials_invalid'),
    ('19', 'failed', 'subscription_permission_denied'),
    ('23', 'failed', 'subscription_store_configuration'),
    ('24', 'blocked', 'subscription_store_unavailable'),
    ('29', 'failed', 'subscription_response_invalid'),
    ('32', 'timed_out', 'subscription_read_outcome_unknown'),
    ('33', 'degraded', 'subscription_network_unavailable'),
    ('35', 'degraded', 'subscription_network_unavailable'),
    ('37', 'failed', 'subscription_response_invalid'),
    ('38', 'blocked', 'subscription_store_unavailable'),
    ('999', 'failed', 'fallback'),
  ];

  for (final (operation, method) in [
    ('offerings_load', 'getOfferings'),
    ('restore_purchases', 'restorePurchases'),
    ('customer_info_refresh', 'getCustomerInfo'),
  ]) {
    for (final (nativeCode, outcome, errorCode) in cases) {
      test(
        '$operation diagnoses native code $nativeCode as $errorCode',
        () async {
          final expectedCode = errorCode == 'fallback'
              ? switch (operation) {
                  'offerings_load' => 'subscription_offerings_load_failed',
                  'restore_purchases' => 'subscription_restore_failed',
                  _ => 'subscription_read_failed',
                }
              : errorCode;
          failure = PlatformException(
            code: nativeCode,
            message: 'PRIVATE_MESSAGE',
            details: {'token': 'PRIVATE_TOKEN', 'user': 'PRIVATE_USER'},
          );
          switch (operation) {
            case 'offerings_load':
              expect(await service.getOfferings(), isEmpty);
            case 'restore_purchases':
              expect(await service.restorePurchases(), isA<PurchaseFailure>());
            case 'customer_info_refresh':
              expect(
                (await service.refreshCustomerInfo()).verification,
                EntitlementVerification.unknown,
              );
          }
          expect(methods, [method]);
          final terminals = logs.where(
            (line) =>
                line.contains('event=subscription.$operation.') &&
                !line.contains('.started'),
          );
          expect(terminals, hasLength(1));
          expect(
            terminals.single,
            allOf(
              contains('event=subscription.$operation.$outcome'),
              contains('errorCode=$expectedCode'),
              contains('errorRuntimeType='),
              contains('providerCode='),
            ),
          );
          expect(logs.join(), isNot(contains('PRIVATE_')));
          expect(logs.join(), isNot(contains('unknown_general')));
          expect(logs.join(), isNot(contains('invalid_token')));
        },
      );
    }
  }
}
