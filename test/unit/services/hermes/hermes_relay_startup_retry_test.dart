// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/hermes_binding_migration_registry_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/test_database.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  setUp(
    () => BackendBuildProfile.debugSelectedOverride =
        BackendBuildProfile.fromValues(
          DeploymentFixtures.values('production')
            ..[BackendBuildProfileDefines.hermesEnvironment] = 'off',
        ),
  );
  tearDown(() => BackendBuildProfile.debugSelectedOverride = null);
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));

  for (final quota in [
    'device_quota_exceeded',
    'cloud_device_quota_exceeded',
  ]) {
    test('a $quota registration is tried once and held until resume', () async {
      final events = _captureSessionEvents();
      final harness = _StartupHarness(
        _QuotaRelayAdapter(deviceStatus: 429, deviceError: quota),
        // A fake clock that lets the old loop run five more registrations.
        wait: (delay, waits) =>
            waits.length <= 5 ? Future<void>.value() : Completer<void>().future,
      );
      addTearDown(harness.dispose);

      harness.listen();
      await _eventually(
        () =>
            harness.adapter.deviceRegistrations >= 1 &&
            (harness.settledWithError || harness.waits.length >= 5),
      );
      await pumpEventQueue();

      expect(harness.adapter.deviceRegistrations, 1);
      expect(harness.waits, isEmpty);
      expect(
        harness.sessionState.error,
        isA<HermesRelayTransportException>()
            .having((error) => error.statusCode, 'statusCode', 429)
            .having((error) => error.isCountQuota, 'isCountQuota', isTrue),
      );
      final failed = events.named('sync.hermes_session.failed');
      expect(failed, hasLength(1));
      expect(failed.single['name'], 'startup_quota');
      expect(failed.single['relayCode'], quota);
      expect(failed.single['requestStage'], 'device');
      expect(failed.single['httpStatus'], '429');
      expect(failed.single['failureClass'], 'quota');
      expect(failed.single['errorCode'], 'hermes_device_quota_exceeded');
      expect(failed.single['willRetry'], 'false');
      expect(events.named('sync.hermes_session.degraded'), isEmpty);

      // The provider can rebuild many times; a rebuild must not re-register.
      harness.container.invalidate(hermesRelaySessionProvider);
      await _eventually(() => harness.settledWithError);
      await pumpEventQueue();
      expect(harness.adapter.deviceRegistrations, 1);
      expect(events.named('sync.hermes_session.failed'), hasLength(1));

      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await _eventually(() => harness.adapter.deviceRegistrations == 2);
      await _eventually(() => harness.settledWithError);
      await pumpEventQueue();
      expect(harness.adapter.deviceRegistrations, 2);
      expect(harness.waits, isEmpty);
      expect(events.named('sync.hermes_session.failed'), hasLength(2));
    });
  }

  test(
    'a rebuild during a rate-limit wait continues the backoff schedule',
    () async {
      final events = _captureSessionEvents();
      final releases = <Completer<void>>[];
      final harness = _StartupHarness(
        _QuotaRelayAdapter(deviceStatus: 429, deviceError: 'rate_limited'),
        wait: (delay, waits) {
          final release = Completer<void>();
          releases.add(release);
          return release.future;
        },
      );
      addTearDown(harness.dispose);

      harness.listen();
      await _eventually(() => harness.waits.length == 1);
      releases[0].complete();
      await _eventually(() => harness.waits.length == 2);
      expect(harness.adapter.deviceRegistrations, 2);

      harness.container.invalidate(hermesRelaySessionProvider);
      await _eventually(() {
        for (final release in releases.skip(2)) {
          if (!release.isCompleted) release.complete();
        }
        return harness.waits.any((wait) => wait.registrations == 3);
      });

      // Default schedule 1, 2, 4 s; jitter shortens each by at most 25%.
      final waits = harness.waits;
      expect(waits[0].delay, _within(750, 1000));
      expect(waits[1].delay, _within(1500, 2000));
      final afterRebuild = waits.firstWhere((wait) => wait.registrations == 3);
      expect(afterRebuild.delay, _within(3000, 4000));
      // The rebuilt provider first waited out the interrupted 2 s step.
      expect(waits[2].registrations, 2);
      expect(waits[2].delay, lessThanOrEqualTo(waits[1].delay));
      expect(waits[2].delay, greaterThan(Duration.zero));

      final retries = events.named('sync.hermes_session.degraded');
      expect(retries, hasLength(1));
      expect(retries.single['name'], 'startup_retry');
      expect(retries.single['relayCode'], 'rate_limited');
      expect(retries.single['errorCode'], 'provider_rate_limited');
      expect(retries.single.containsKey('retryAfterMs'), isFalse);
      expect(retries.single['attempt'], '1');
      expect(events.named('sync.hermes_session.failed'), isEmpty);
    },
  );
}

Matcher _within(int minMs, int maxMs) => allOf(
  greaterThanOrEqualTo(Duration(milliseconds: minMs)),
  lessThanOrEqualTo(Duration(milliseconds: maxMs)),
);

typedef _RecordedWait = ({Duration delay, int registrations});

final class _StartupHarness {
  _StartupHarness(
    this.adapter, {
    required Future<void> Function(Duration delay, List<_RecordedWait> waits)
    wait,
  }) {
    const userId = 'account-one';
    final identity = LocalDataIdentity.authenticated(userId);
    final relay = HermesRelayClient(
      baseUri: Uri.parse('https://relay.example.test'),
      dio: _dio,
      auth: _FreshRelayAuth(),
      socketConnector: _NoSocketConnector(),
    );
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(_database),
        supabaseReadyProvider.overrideWithValue(true),
        hermesBindingMigrationRegistryProvider.overrideWithValue(null),
        currentUserProvider.overrideWithValue(
          User(
            id: userId,
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            createdAt: DateTime.utc(2026, 9, 2).toIso8601String(),
          ),
        ),
        hermesRelayBaseUriProvider.overrideWithValue(
          Uri.parse('https://relay.example.test'),
        ),
        hermesRelayClientProvider.overrideWithValue(relay),
        hermesRelayLocalDeviceIdProvider.overrideWithValue(
          const AsyncData('11111111-1111-4111-8111-111111111111'),
        ),
        syncIdentityGuardProvider.overrideWithValue(
          SyncIdentityGuard(
            identity: identity,
            currentSupabaseUserId: () => userId,
          ),
        ),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        hermesRelayStartupRetryWaitProvider.overrideWithValue((delay) {
          waits.add((delay: delay, registrations: adapter.deviceRegistrations));
          return wait(delay, waits);
        }),
      ],
    );
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  }

  final _QuotaRelayAdapter adapter;
  final AppDatabase _database = createTestDatabase();
  late final Dio _dio = Dio()..httpClientAdapter = adapter;
  late final ProviderContainer container;
  final List<_RecordedWait> waits = [];
  ProviderSubscription<Object?>? _subscription;

  AsyncValue<Object?> get sessionState =>
      container.read(hermesRelaySessionProvider);

  bool get settledWithError => sessionState.hasError && !sessionState.isLoading;

  void listen() {
    _subscription = container.listen(
      hermesRelaySessionProvider,
      (previous, next) {},
      fireImmediately: true,
    );
  }

  Future<void> dispose() async {
    _subscription?.close();
    container.dispose();
    _dio.close(force: true);
    await _database.close();
  }
}

final class _SessionEvents {
  final List<({String name, Map<String, Object?> data})> _events = [];

  List<Map<String, Object?>> named(String name) => [
    for (final event in _events)
      if (event.name == name) event.data,
  ];
}

_SessionEvents _captureSessionEvents() {
  final events = _SessionEvents();
  AppLogger.instance.installBreadcrumbSink((name, {category, type, data}) {
    if (name.startsWith('sync.hermes_session.') &&
        data?['origin'] == 'hermes_relay_providers') {
      events._events.add((name: name, data: {...?data}));
    }
  });
  addTearDown(AppLogger.instance.clearBreadcrumbSink);
  return events;
}

Future<void> _eventually(bool Function() condition) async {
  for (var attempt = 0; attempt < 500; attempt++) {
    if (condition()) return;
    await Future<void>.delayed(const Duration(milliseconds: 5));
  }
  fail('condition was not met');
}

/// One active gateway whose device registration always fails.
final class _QuotaRelayAdapter implements HttpClientAdapter {
  _QuotaRelayAdapter({required this.deviceStatus, required this.deviceError});

  final int deviceStatus;
  final String deviceError;
  int deviceRegistrations = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final path = options.uri.path;
    var status = 200;
    Object? body;
    if (path.endsWith('/protocol')) {
      body = {
        'protocolVersion': 2,
        'capabilities': [
          'typed_text_actions',
          'typed_text_events',
          'history_gaps',
        ],
        'actions': ['send_text'],
        'eventTypes': ['message_created', 'message_edited'],
      };
    } else if (path.endsWith('/gateways')) {
      body = {
        'gateways': [
          {
            'gatewayId': 'gateway-one',
            'state': 'active',
            'connected': true,
            'createdAt': 1788244496000,
            'channelCount': 1,
            'deviceCount': 10,
            'queuedMessageCount': 0,
            'undeliveredEventCount': 0,
            'undeliveredBytes': 0,
          },
        ],
      };
    } else if (path.endsWith('/channels') && options.method == 'GET') {
      body = {
        'channels': [
          {
            'gatewayId': 'gateway-one',
            'channelId': '30000000-0000-4000-8000-000000000001',
            'displayName': 'General',
            'archived': false,
            'home': true,
            'createdAt': 1788244496000,
          },
        ],
      };
    } else if (path.endsWith('/devices') && options.method == 'POST') {
      deviceRegistrations++;
      status = deviceStatus;
      body = {'error': deviceError};
    } else {
      status = 204;
    }
    return ResponseBody.fromString(
      status == 204 ? '' : jsonEncode(body),
      status,
      headers: const {
        'content-type': ['application/json'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

final class _FreshRelayAuth implements HermesRelayAuthSession {
  @override
  String? currentAccessToken() => 'fresh-test-bearer';

  @override
  Future<bool> ensureValidToken() async => true;

  @override
  void verifyIdentity() {}
}

final class _NoSocketConnector implements HermesRelaySocketConnector {
  @override
  HermesRelayLiveSocket connect({
    required Uri uri,
    required Map<String, Object> headers,
    required Duration connectTimeout,
  }) => throw StateError('a held startup never opens a live socket');
}
