// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/widgets.dart' show AppLifecycleState;
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart' hide Headers;
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_platform_push.dart';
import 'package:unboundchat/services/hermes/hermes_preview_veto.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_relay_session.dart';
import 'package:unboundchat/services/notifications/notification_content_settings.dart';
import 'package:unboundchat/services/subscription/device_session_availability.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/hermes_send_fixture.dart';
import '../../../helpers/silent_error_log_capture.dart';
import '../../../helpers/test_database.dart';
import 'helpers/hermes_push_test_sources.dart' show SessionClientAuth;

const _fossCase =
    'FOSS Android failed disconnect after drain keeps the old registrar retired and restores retained-account writes';
const _fossCommand =
    'flutter test --no-pub --dart-define-from-file=config/production.json '
    '--dart-define=UNBOUND_DISABLE_HERMES=true --reporter expanded '
    "--plain-name '$_fossCase' "
    'test/unit/services/hermes/foss_disconnect_after_drain_test.dart';
const _methods = MethodChannel(hermesAndroidFcmMethodChannelName);
const _events = MethodChannel(
  'com.marko.unboundchat/hermes_unifiedpush/events',
);
const _connector = MethodChannel(
  'org.unifiedpush.flutter.connector.PLUGIN_CHANNEL',
);
const _deadline = Duration(seconds: 10);
const _account = 'retained-fixture-account';
const _refusal = 'fixture_disconnect_refused';

String _credential(String suffix) => jsonEncode({
  'endpoint': 'https://push.example.test/$suffix',
  'p256dh':
      'BGsX0fLhLEJH-Lzm5WOkQPJ3A32BLeszoPShOUXYmMKWT-'
      'NC4v4af5uO5-tKfA-eFivOM1drMV7Oy7ZAaDe_UfU',
  'auth': 'AAAAAAAAAAAAAAAAAAAAAA',
});

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;
  late _Native native;
  setUp(() {
    final previous = debugDefaultTargetPlatformOverride;
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    addTearDown(() => debugDefaultTargetPlatformOverride = previous);
    native = _Native()..install(messenger);
  });

  test(
    _fossCase,
    () async {
      expect(defaultTargetPlatform, TargetPlatform.android);
      expect(platformDistribution, 'foss');
      expect(platformPush, isA<PushLifecyclePort>());
      expect(platformPush.supported, isTrue);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      addTearDown(binding.resetInternalState);

      final marker = _PreviewMarker();
      await IOOverrides.runWithIOOverrides(() async {
        final relay = _RelayAdapter();
        final tokens = _ObservedTokens();
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        final (container, auth, sdkLogouts) = await _start(
          relay,
          tokens,
          marker,
        );
        final savedSession = auth.currentSession;
        expect(savedSession?.user.id, _account);
        final partition = container.read(localDataPartitionControllerProvider);
        expect(partition.isReady, isTrue);
        expect(partition.activeIdentity.userId, _account);
        final keepAlive = container.listen(
          hermesRelaySessionProvider,
          (_, _) {},
        );
        addTearDown(keepAlive.close);
        final old = (await container.read(hermesRelaySessionProvider.future))!;
        await relay.firstPut.future.timeout(_deadline);
        await _enroll(container);
        expect(relay.enrollments, 1);
        expect(relay.pushBodies, [_pushBody(_credential('a'))]);
        expect(old.isActive, isTrue);
        expect(tokens.counts, [(1, 0, 0)]);

        await marker.enabled.future.timeout(_deadline);
        final preview = container.read(hermesPreviewRegistrationProvider)!;
        expect(container.read(hermesAdmittedPreviewOwnerProvider), isNotNull);
        expect(native.receipts, native.enabledRequests);
        expect(native.receipts, hasLength(1));
        final lifetime = native.receipts.single;
        expect(lifetime, isNotNull);
        final close = (lifetime: lifetime, account: _account);
        final admissions = (
          native.enabledRequests.length,
          native.receipts.length,
        );
        // Ungrouped retirement keeps this lifetime ineligible for grouped rearm.
        await preview.depart(_account).closed;
        expect(native.departureCloses, [close]);
        final beforeSignOut = native.departureCloses.length;

        final signOut = container.read(syncAuthProvider).signOut();
        final refused = expectLater(
          signOut,
          throwsA(
            isA<PlatformException>().having((e) => e.code, 'code', _refusal),
          ),
        );
        try {
          await Future.any([
            tokens.firstCancelled.future,
            native.departEntered.future,
          ]).timeout(_deadline);
          expect(tokens.counts, [(1, 1, 0)]);
          expect(old.isActive, isFalse);
          expect(native.departEntered.isCompleted, isFalse);
          expect(relay.firstPutReturned, isFalse);
          relay.releasePut.complete();
          await native.departEntered.future.timeout(_deadline);
          // Sign-out dispatches the preview close before calling departPush.
          expect(
            native.departureCloses.skip(beforeSignOut),
            [close],
            reason: 'Sign-out closes the already-retired preview lifetime',
          );
          expect(relay.firstPutReturned, isTrue);
          expect(old.isActive, isFalse);
          expect(tokens.counts, [(1, 1, 0)]);
          await old.waitForIdle().timeout(_deadline);
        } finally {
          if (!relay.releasePut.isCompleted) relay.releasePut.complete();
          native.refuseDeparture.complete();
          await refused;
        }
        expect(native.departCalls, 1);
        expect(sdkLogouts(), 0);
        expect(auth.currentSession, same(savedSession));
        expect(auth.currentUser?.id, _account);
        expect(
          container.read(localDataPartitionControllerProvider),
          same(partition),
        );
        expect(
          container.read(localDataIdentityProvider),
          partition.activeIdentity,
        );
        expect(tokens.counts, [(1, 1, 0)]);
        expect(relay.pushBodies, hasLength(1));
        expect(
          logs.lines,
          contains(contains('event=sync.auth_session.failed')),
        );
        debugPrintSynchronously('i9jjt drain and retained identity verified');

        final before = relay.enrollments;
        try {
          await _enroll(container);
        } on HermesManagementRepositoryException catch (error) {
          if (error.failure !=
              HermesManagementRepositoryFailure.departureFenced) {
            rethrow;
          }
          debugPrintSynchronously('i9jjt management departureFenced');
        }
        final delta = relay.enrollments - before;
        expect(delta, 1, reason: 'i9jjt retained enrollment POST');

        final beforeA = logs.lines.length;
        container.invalidate(hermesRelaySessionProvider);
        final fresh = (await container.read(
          hermesRelaySessionProvider.future,
        ))!;
        addTearDown(
          () => fresh.dispose(cause: HermesSocketRetireCause.lifecycle),
        );
        expect(fresh, isNot(same(old)));
        await fresh.waitForIdle().timeout(_deadline);
        final a = _pushBody(_credential('a'));
        expect(relay.pushBodies, [a, a]);
        expect(tokens.counts, [(1, 1, 0), (1, 0, 0)]);
        _expectPushRegistration(logs.lines.skip(beforeA), revision: 1);

        final b = _credential('b');
        final beforeB = logs.lines.length;
        await messenger.handlePlatformMessage(
          _events.name,
          const StandardMethodCodec().encodeSuccessEnvelope({
            'type': 'unifiedpush',
            'credential': b,
          }),
          null,
        );
        await fresh.waitForIdle().timeout(_deadline);
        expect(tokens.counts, [(1, 1, 0), (1, 0, 1)]);
        expect(relay.pushBodies, [a, a, _pushBody(b)]);
        _expectPushRegistration(logs.lines.skip(beforeB), revision: 2);
        expect(old.isActive, isFalse);
        expect(fresh.isActive, isTrue);

        final reads = marker.reads;
        preview.reconcile!.call();
        await Future<void>(() {});
        await container.pump();
        expect(marker.reads, greaterThan(reads));
        expect(marker.contents, 'on\nnone\n');
        expect(native.enabledRequests.length - admissions.$1, 0);
        expect(native.receipts.length - admissions.$2, 0);
      }, marker);
    },
    skip: platformDistribution == 'play'
        ? 'FOSS profile required. unbound_platform selects the push '
              'implementation at build time. From a resolved FOSS stage run\n'
              '$_fossCommand'
        : false,
  );

  test(
    'Play Android push has no disconnect lifecycle',
    () {
      expect(defaultTargetPlatform, TargetPlatform.android);
      expect(platformDistribution, 'play');
      expect(platformPush, isNot(isA<PushLifecyclePort>()));
    },
    skip: platformDistribution == 'foss' ? 'Play profile required' : false,
  );
}

void _expectPushRegistration(Iterable<String> lines, {required int revision}) {
  final terminal = RegExp(r' event=api\.hermes_push\.(?:ok|failed|timed_out) ');
  final outcomes = lines
      .where(
        (line) =>
            terminal.hasMatch(line) &&
            line.contains(' operation=push_register '),
      )
      .toList();
  final reason = 'Fresh push registration revision $revision must succeed once';
  expect(outcomes, hasLength(1), reason: reason);
  expect(
    outcomes.single,
    allOf(
      contains(' event=api.hermes_push.ok '),
      // LogRef.gateway encodes the fixture gateway ID `gateway-one` this way.
      contains(' gatewayRef=malformed '),
      contains(' revision=$revision '),
    ),
    reason: reason,
  );
}

Future<void> _enroll(ProviderContainer container) async {
  final operation = container
      .read(hermesManagementRemoteRepositoryProvider)!
      .beginOperation();
  try {
    expect((await operation.issueEnrollmentCode()).code, 'fixture-enrollment');
  } finally {
    operation.close();
  }
}

Future<(ProviderContainer, GoTrueClient, int Function())> _start(
  _RelayAdapter adapter,
  _ObservedTokens tokens,
  _PreviewMarker marker,
) async {
  SharedPreferences.setMockInitialValues({});
  FlutterSecureStorage.setMockInitialValues({});
  var logouts = 0;
  await Supabase.initialize(
    url: 'http://127.0.0.1:1',
    publishableKey: 'fixture',
    authOptions: const FlutterAuthClientOptions(
      autoRefreshToken: false,
      detectSessionInUri: false,
    ),
    httpClient: MockClient((request) async {
      if (request.url.path == '/auth/v1/logout') logouts++;
      return http.Response('{}', 200);
    }),
  );
  addTearDown(() => Supabase.instance.dispose());
  final sdk = Supabase.instance.client;
  DeviceSessionAvailability.forClient(sdk).unavailable = true;
  const user = User(
    id: _account,
    appMetadata: {},
    userMetadata: {},
    aud: 'authenticated',
    createdAt: '2026-01-01',
  );
  await sdk.auth.setInitialSession(
    jsonEncode(
      Session(
        accessToken: 'fixture-access',
        refreshToken: 'fixture-refresh',
        tokenType: 'bearer',
        user: user,
      ).toJson(),
    ),
  );
  final identity = LocalDataIdentity.authenticated(_account);
  final database = createTestDatabase();
  addTearDown(database.close);
  final baseUri = Uri.parse('https://relay.example.test');
  final dio = Dio()..httpClientAdapter = adapter;
  addTearDown(() => dio.close(force: true));
  final container = ProviderContainer(
    overrides: [
      databaseProvider.overrideWithValue(database),
      currentUserProvider.overrideWithValue(user),
      supabaseReadyProvider.overrideWithValue(true),
      hermesRelayBaseUriProvider.overrideWithValue(baseUri),
      hermesRelayClientProvider.overrideWithValue(
        HermesRelayClient(
          baseUri: baseUri,
          dio: dio,
          auth: SessionClientAuth(),
        ),
      ),
      hermesRelayLocalDeviceIdProvider.overrideWith(
        (_) async => hermesSendDeviceId,
      ),
      hermesPreviewVetoProvider.overrideWithValue(
        HermesPreviewVeto(
          resolveRoot: () async => _PreviewMarker.root,
          replace: marker.replace,
        ),
      ),
      hermesE2eGatewaysProvider.overrideWith((_) async => {}),
      hermesMessengerRepositoryProvider.overrideWithValue(
        DriftHermesMessengerRepository(database),
      ),
      hermesPushTokenSourceProvider.overrideWithValue(tokens),
      networkStatusProvider.overrideWithValue(NetworkStatus.online),
      syncIdentityGuardProvider.overrideWithValue(
        SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => sdk.auth.currentUser?.id,
        ),
      ),
    ],
  );
  addTearDown(container.dispose);
  addTearDown(() {
    if (!adapter.releasePut.isCompleted) adapter.releasePut.complete();
  });
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  await container
      .read(notificationContentVisibilityProvider.notifier)
      .setVisibility(NotificationContentVisibility.showContent);
  return (container, sdk.auth, () => logouts);
}

final class _ObservedTokens implements HermesPushTokenSource {
  final _source = HermesPlatformPushTokenSource(platformPush);
  final _listeners = <({int listens, int cancels, int deliveries})>[];
  final firstCancelled = Completer<void>();

  List<(int, int, int)> get counts => [
    for (final listener in _listeners)
      (listener.listens, listener.cancels, listener.deliveries),
  ];

  @override
  Future<HermesPushToken?> currentToken() => _source.currentToken();

  @override
  Stream<HermesPushToken?> get tokenChanges => Stream.multi((sink) {
    final index = _listeners.length;
    _listeners.add((listens: 1, cancels: 0, deliveries: 0));
    var deliveries = 0;
    final subscription = _source.tokenChanges.listen(
      (token) {
        _listeners[index] = (listens: 1, cancels: 0, deliveries: ++deliveries);
        sink.add(token);
      },
      onError: sink.addError,
      onDone: sink.close,
    );
    sink.onCancel = () async {
      await subscription.cancel();
      _listeners[index] = (listens: 1, cancels: 1, deliveries: deliveries);
      if (index == 0) firstCancelled.complete();
    };
  });
}

final class _Native {
  final departEntered = Completer<void>();
  final refuseDeparture = Completer<void>();
  final enabledRequests = <Object?>[];
  final receipts = <Object?>[];
  final departureCloses = <({Object? lifetime, Object? account})>[];
  int departCalls = 0;

  void install(TestDefaultBinaryMessenger messenger) {
    const fcmEvents = MethodChannel(hermesAndroidFcmEventChannelName);
    messenger.setMockMethodCallHandler(_methods, _handle);
    messenger.setMockMethodCallHandler(
      _connector,
      (call) async => switch (call.method) {
        'getDistributor' => 'org.example.distributor',
        'getDistributors' => ['org.example.distributor'],
        'registerApp' => null,
        _ => throw StateError('Unexpected UnifiedPush connector method'),
      },
    );
    for (final channel in [_events, fcmEvents]) {
      messenger.setMockMethodCallHandler(channel, (_) async => null);
    }
    addTearDown(() {
      for (final channel in [_methods, _connector, _events, fcmEvents]) {
        messenger.setMockMethodCallHandler(channel, null);
      }
    });
  }

  Future<Object?> _handle(MethodCall call) async {
    final arguments = call.arguments;
    switch (call.method) {
      case 'departPush':
        if (++departCalls == 1) departEntered.complete();
        await refuseDeparture.future;
        throw PlatformException(code: _refusal);
      case 'pushInstance':
        return 'fixture-instance';
      case 'currentPushRegistration':
        return _credential('a');
      case 'clearPreviewCredential':
        if (arguments is Map && arguments['departure'] == true) {
          departureCloses.add((
            lifetime: arguments['ownerLifetime'],
            account: arguments['account'],
          ));
        }
      case 'setE2ePreviewContext':
        if (arguments is! Map || !arguments.containsKey('terminal')) {
          return null;
        }
        if (arguments['enabled'] == true) {
          enabledRequests.add(arguments['ownerLifetime']);
          await Future<void>.value();
          receipts.add(arguments['ownerLifetime']);
        }
        return {
          for (final key in ['ownerLifetime', 'terminal', 'enabled'])
            key: arguments[key],
        };
    }
    return null;
  }
}

final class _PreviewMarker extends IOOverrides {
  static const root = '/fixture-preview';
  final enabled = Completer<void>();
  String contents = '';
  int reads = 0;

  Future<void> replace(String _, String next) async {
    contents = next;
    if (next == 'on\nnone\n' && !enabled.isCompleted) enabled.complete();
  }

  @override
  File createFile(String path) => path == '$root/hermes_preview_veto'
      ? _MarkerFile(this)
      : super.createFile(path);
}

final class _MarkerFile extends Fake implements File {
  _MarkerFile(this.marker);
  final _PreviewMarker marker;

  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    marker.reads++;
    return marker.contents;
  }
}

Map<String, String> _pushBody(String credential) => {
  'provider': 'unifiedpush',
  'token': credential,
};

final class _RelayAdapter implements HttpClientAdapter {
  final firstPut = Completer<void>();
  final releasePut = Completer<void>();
  final pushBodies = <Object?>[];
  int enrollments = 0;
  bool firstPutReturned = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    final endpoint = options.uri.pathSegments.last;
    switch ((options.method, endpoint)) {
      case ('POST', 'enrollment-tokens'):
        expect(options.uri.path, '/v1/relay/enrollment-tokens');
        enrollments++;
        return _json(201, {
          'enrollmentToken': 'fixture-enrollment',
          'expiresAt': 2000000000,
        });
      case ('GET', 'protocol'):
        return _json(200, {
          'protocolVersion': 2,
          'capabilities': [
            'typed_text_actions',
            'typed_text_events',
            'history_gaps',
          ],
          'actions': ['send_text'],
          'eventTypes': ['message_created', 'message_edited'],
        });
      case ('GET', 'gateways'):
        return _json(200, {
          'gateways': [
            {
              'gatewayId': 'gateway-one',
              'state': 'active',
              'connected': true,
              'createdAt': 1788244496000,
              'channelCount': 0,
              'deviceCount': 1,
              'queuedMessageCount': 0,
              'undeliveredEventCount': 0,
              'undeliveredBytes': 0,
            },
          ],
        });
      case ('GET', 'channels'):
        return _json(200, {'channels': []});
      case ('POST', 'devices'):
        return _json(201, {
          'protocolVersion': 2,
          'deviceId': hermesSendDeviceId,
          'createdAt': 1788244496000,
          'deviceGeneration': hermesSendDeviceGeneration,
        });
      case ('GET', 'events'):
        return _json(200, {
          'protocolVersion': 2,
          'kind': 'empty',
          'deviceGeneration': hermesSendDeviceGeneration,
          'events': [],
          'nextCursor': int.parse(options.uri.queryParameters['after']!),
        });
      case ('PUT', 'push-token'):
        expect(options.uri.pathSegments, [
          'v1',
          'relay',
          'gateways',
          'gateway-one',
          'devices',
          hermesSendDeviceId,
          'push-token',
        ]);
        pushBodies.add(options.data);
        if (pushBodies.length == 1) {
          firstPut.complete();
          await releasePut.future;
          firstPutReturned = true;
        }
        return ResponseBody.fromString('', 204);
      case ('POST', 'preview-credential'):
        return _json(200, {
          'credential': 'fixture-preview',
          'expiresAt': 4000000000000,
        });
      default:
        throw StateError(
          'Unexpected relay fixture request ${options.method} $endpoint',
        );
    }
  }

  @override
  void close({bool force = false}) {}

  ResponseBody _json(int status, Object body) => ResponseBody.fromString(
    jsonEncode(body),
    status,
    headers: {
      Headers.contentTypeHeader: [Headers.jsonContentType],
    },
  );
}
