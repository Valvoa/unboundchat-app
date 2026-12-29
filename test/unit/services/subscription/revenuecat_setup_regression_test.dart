// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/revenuecat_service.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/fake_billing_port.dart';

class _Service extends RevenueCatService {
  _Service(super.client, BillingPort port) : super(billing: port);

  @override
  String get storeApiKey => 'synthetic-store-key';
}

class _SetupPort extends FakeBillingPort {
  String? failurePhase;
  bool keepFailing = false;
  Completer<void>? configureHold;
  Completer<void>? identityHold;
  final identityStarted = Completer<void>();

  void failIfRequested(String phase) {
    if (failurePhase != phase) return;
    if (!keepFailing) failurePhase = null;
    throw const BillingException(
      PlatformStatus.failed,
      code: 'networkError',
      message: 'PRIVATE_SETUP_FAILURE',
    );
  }

  @override
  Future<void> setDebugLogLevel() async {
    await super.setDebugLogLevel();
    failIfRequested('log');
  }

  @override
  Future<void> configure(String apiKey) async {
    await super.configure(apiKey);
    await configureHold?.future;
    failIfRequested('configure');
  }

  @override
  Future<String> appUserId() async {
    final identity = await super.appUserId();
    if (!identityStarted.isCompleted) identityStarted.complete();
    await identityHold?.future;
    return identity;
  }
}

void main() {
  setUp(() {
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

  _Service serviceFor(_SetupPort port) {
    final client = SupabaseClient('https://example.invalid', 'synthetic');
    final service = _Service(client, port);
    addTearDown(service.dispose);
    addTearDown(client.dispose);
    return service;
  }

  for (final phase in ['log', 'configure']) {
    test(
      'explicit operations retry a transient $phase setup failure',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final port = _SetupPort()..failurePhase = phase;
        final service = serviceFor(port);
        await service.initialize();
        expect(service.isSdkConfigured, isFalse);
        final offerings = await Future.wait([
          service.getOfferings(),
          service.getOfferings(),
        ]);
        expect(offerings, [isEmpty, isEmpty]);
        expect(service.isSdkConfigured, isTrue);
        expect(port.calls.where((call) => call == phase), hasLength(2));
        expect(port.calls.where((call) => call == 'listen'), hasLength(1));
        expect(port.calls.where((call) => call == 'packages'), hasLength(2));
        expect(
          logs.join(),
          contains('subscription.revenuecat_initialize.failed'),
        );
        expect(
          logs.join(),
          contains('errorCode=subscription_network_unavailable'),
        );
        expect(logs.join(), isNot(contains('PRIVATE_SETUP_FAILURE')));
      },
    );
  }

  test('one explicit operation makes only one failed retry', () async {
    final port = _SetupPort()
      ..failurePhase = 'configure'
      ..keepFailing = true;
    final service = serviceFor(port);
    await service.initialize();
    await service.getOfferings();
    expect(service.isSdkConfigured, isFalse);
    expect(port.calls.where((call) => call == 'configure'), hasLength(2));
    expect(port.listeners, isEmpty);
  });

  test(
    'disposal while identity is pending cannot install a listener',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final port = _SetupPort()..identityHold = Completer<void>();
      final service = serviceFor(port);
      final initialization = service.initialize();
      await port.identityStarted.future;
      service.dispose();
      port.identityHold!.complete();
      await initialization;
      expect(port.listeners, isEmpty);
      expect(port.calls, isNot(contains('customer')));
      await service.getOfferings();
      expect(port.calls, isNot(contains('packages')));
      expect(logs.join(), contains('reason=setup_superseded'));
    },
  );

  test(
    'disposal while configure is pending cancels subsequent setup',
    () async {
      final port = _SetupPort()..configureHold = Completer<void>();
      final service = serviceFor(port);
      final initialization = service.initialize();
      await Future<void>.delayed(Duration.zero);
      expect(port.calls, contains('configure'));
      service.dispose();
      port.configureHold!.complete();
      await initialization;
      expect(port.calls, isNot(contains('identity')));
      expect(port.listeners, isEmpty);
    },
  );

  test('operations await identity setup before reading offerings', () async {
    final port = _SetupPort()..identityHold = Completer<void>();
    final service = serviceFor(port);
    final initialization = service.initialize();
    await port.identityStarted.future;
    final offerings = service.getOfferings();
    await Future<void>.delayed(Duration.zero);
    expect(port.calls, isNot(contains('packages')));
    port.identityHold!.complete();
    await initialization;
    await offerings;
    expect(port.calls.last, 'packages');
  });
}
