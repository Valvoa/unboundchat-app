// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/deep_link/deep_link_service.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';

final class _Secrets implements SupabaseAuthSecretStore {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

final class _PausedStorage extends SecureSupabaseAuthStorage {
  _PausedStorage(_Secrets secrets)
    : super(legacySessionKey: 'fixture-bootstrap', secretStore: secrets);
  final entered = Completer<void>();
  final release = Completer<void>();
  Future<void>? _paused;
  bool failInitialization = false;
  bool completedInitialization = false;
  @override
  Future<void> initialize() => _paused ??= _initializePaused();
  Future<void> _initializePaused() async {
    entered.complete();
    await release.future;
    if (failInitialization) {
      throw StateError('fixture-private-initialization-canary');
    }
    await super.initialize();
    completedInitialization = true;
  }
}

String _candidateSession() {
  // GoTrue derives expiresAt from the access-token payload, not expires_at in
  // response JSON. A fixed synthetic payload keeps initial/refresh snapshots
  // byte-identical independent of wall-clock scheduling. No real credential.
  const expiresAt = 4102444800;
  String encode(Map<String, dynamic> value) =>
      base64Url.encode(utf8.encode(jsonEncode(value))).replaceAll('=', '');
  final access =
      '${encode({'alg': 'HS256', 'typ': 'JWT'})}.'
      '${encode({'sub': 'candidate', 'exp': expiresAt})}.fixture-signature';
  final session = Session.fromJson({
    'access_token': access,
    'refresh_token': 'fixture-refresh',
    'token_type': 'bearer',
    'expires_in': 3600,
    'expires_at': expiresAt,
    'user': {
      'id': 'candidate',
      'aud': 'authenticated',
      'role': 'authenticated',
      'created_at': '2026-10-02T00:00:00Z',
      'app_metadata': <String, dynamic>{},
      'user_metadata': <String, dynamic>{},
    },
  });
  if (session == null) throw StateError('Missing fixture session');
  return jsonEncode(session.toJson());
}

Future<void> _seedRecovery(_Secrets secrets, String session) async {
  final storage = SecureSupabaseAuthStorage(
    legacySessionKey: 'fixture-bootstrap',
    secretStore: secrets,
  );
  final prepared = await storage.prepareCallbackIntent(
    AuthCallbackKind.passwordRecovery,
    expectedUserId: 'origin',
    expiresAt: DateTime.now().add(const Duration(hours: 1)),
  );
  await storage.setItem(
    key: SecureAuthCallbackIntentStorage.verifierStorageKey,
    value: 'fixture-verifier/passwordRecovery',
  );
  final ready = await storage.armCallbackIntent(prepared);
  final claimed = await storage.claimCallbackIntent(ready);
  await storage.completeRecoveryIntent(
    claimed,
    userId: 'candidate',
    serializedSession: session,
    isCurrent: () => true,
  );
}

final class _Fixture {
  final secrets = _Secrets();
  late final storage = _PausedStorage(secrets);
  final requests = <http.Request>[];
  String? identicalRefreshResponse;
  late final http.Client httpClient = MockClient((request) async {
    requests.add(request);
    final refresh = identicalRefreshResponse;
    if (refresh != null &&
        request.method == 'POST' &&
        request.url.path == '/auth/v1/token' &&
        request.url.queryParameters['grant_type'] == 'refresh_token') {
      expect(
        (jsonDecode(request.body) as Map<String, dynamic>)['refresh_token'],
        'fixture-refresh',
      );
      return http.Response(
        refresh,
        200,
        headers: {'content-type': 'application/json'},
      );
    }
    throw StateError('Unexpected fixture HTTP operation');
  });
  // AppLinks is broadcast; closing a never-listened single-subscription stream
  // waits forever and obscures already-joined bootstrap failure assertions.
  final links = StreamController<Uri>.broadcast();
  late final DeepLinkService deepLinks = DeepLinkService(
    initialLink: () async => null,
    incomingLinks: links.stream,
    registerScheme: () async {},
  );
  OwnedAuthCallbacks? callbacks;
  bool partitionReady = false;
  int readyCalls = 0;

  void configure(
    SupabaseClient client,
    SecureSupabaseAuthStorage actualStorage,
  ) {
    expect(actualStorage, same(storage));
    expect(Supabase.instance.client, same(client));
    expect(storage.completedInitialization, isFalse);
    readyCalls++;
    final owner = OwnedAuthCallbacks(
      storage: storage,
      currentUserId: () => partitionReady ? 'candidate' : null,
      clock: storage.authCallbackNow,
      currentSessionDigest: () {
        final session = client.auth.currentSession;
        return session == null
            ? null
            : sha256
                  .convert(utf8.encode(jsonEncode(session.toJson())))
                  .toString();
      },
      hasRecoveryAdoptionProof: (id) =>
          partitionReady &&
          id == 'candidate' &&
          client.auth.currentUser?.id == id,
      coldRecoveryHandler: (_, _) async =>
          throw StateError('No token exchange expected'),
    );
    callbacks = owner;
    deepLinks.configureAuthCallbacks(
      owner,
      authEvents: client.auth.onAuthStateChange,
    );
  }

  Future<SupabaseClient> initialize({SecureAuthReadyCallback? observer}) =>
      initializeSecureSupabaseAuth(
        url: 'https://fixture.invalid',
        publishableKey: 'fixture-public-key',
        storage: storage,
        httpClient: httpClient,
        onAuthReady: observer ?? configure,
      );

  AnalyticsService analytics() => AnalyticsService(
    emitRemotely: false,
    authStorageFactory: () => storage,
    secureAuthBootstrap: ({required storage, required onAuthReady}) =>
        initializeSecureSupabaseAuth(
          url: 'https://fixture.invalid',
          publishableKey: 'fixture-public-key',
          storage: storage,
          httpClient: httpClient,
          onAuthReady: onAuthReady,
        ),
  );

  Future<void> close() async {
    if (!storage.release.isCompleted) storage.release.complete();
    await deepLinks.dispose();
    await links.close();
    httpClient.close();
  }
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);

Future<void> _disposeSdk() async {
  try {
    if (Supabase.instance.isInitialized) await Supabase.instance.dispose();
  } on AssertionError {
    // Public getter asserts before the first initialization; no SDK was owned.
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() async {
    await _disposeSdk();
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(_disposeSdk);

  for (final key in [
    'fake-header.fake-legacy-payload.fake-signature',
    'sb_publishable_fake_test_key',
  ]) {
    for (final signedIn in [false, true]) {
      test('SDK dispatch headers for $key signedIn=$signedIn', () async {
        final secrets = _Secrets();
        final storage = SecureSupabaseAuthStorage(
          legacySessionKey: 'fake-key-transport',
          secretStore: secrets,
        );
        final session = Session.fromJson(
          jsonDecode(_candidateSession()) as Map<String, dynamic>,
        )!;
        if (signedIn) await storage.persistSession(_candidateSession());
        final requests = <http.Request>[];
        final transport = MockClient((request) async {
          requests.add(request);
          return http.Response(
            request.url.path.endsWith('/user')
                ? jsonEncode(session.user.toJson())
                : request.url.path.startsWith('/auth/')
                ? '{}'
                : '[]',
            200,
            request: request,
            headers: {'content-type': 'application/json'},
          );
        });
        addTearDown(transport.close);
        final client = await initializeSecureSupabaseAuth(
          url: 'https://fake.invalid',
          publishableKey: key,
          storage: storage,
          httpClient: transport,
        );
        await client.auth.resetPasswordForEmail('fake@example.invalid');
        await client.from('fake_table').select();
        await client.rpc('fake_rpc');
        await client.functions.invoke('fake-function');
        await client.storage.from('fake-bucket').list();
        expect(requests, hasLength(5));
        for (final request in requests) {
          expect(request.headers['apikey'], key, reason: request.url.path);
          expect(
            request.headers['authorization'],
            signedIn && !request.url.path.startsWith('/auth/')
                ? 'Bearer ${session.accessToken}'
                : key.startsWith('sb_publishable_')
                ? null
                : 'Bearer $key',
            reason: request.url.path,
          );
        }
        // Explicit user authority is preserved even without a stored session.
        await client.auth.getUser(session.accessToken);
        expect(
          requests.last.headers['authorization'],
          'Bearer ${session.accessToken}',
        );
      });
    }
  }

  test(
    'real SDK exposes public client and event observer while secure initialization is held',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.close);
      final original = _candidateSession();
      await _seedRecovery(fixture.secrets, original);
      var bootstrapCompleted = false;
      final bootstrap = fixture.initialize().then((client) {
        bootstrapCompleted = true;
        return client;
      });
      await fixture.storage.entered.future;
      expect(fixture.readyCalls, 1);
      expect(bootstrapCompleted, isFalse);
      expect(fixture.callbacks?.recoveryAuthority, isNull);
      fixture.storage.release.complete();
      final client = await bootstrap;
      expect(client.auth.currentUser?.id, 'candidate');
      expect(jsonEncode(client.auth.currentSession!.toJson()), original);
      // The SDK's genuine initialSession replay must preserve a proved form.
      fixture.partitionReady = true;
      await fixture.deepLinks.initialize();
      expect(fixture.callbacks?.recoveryState, OwnedAuthRecoveryState.ready);
      expect(
        (await fixture.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.recoveryReady,
      );
      expect(fixture.requests, isEmpty);
    },
  );

  test(
    'actual identical-session refresh during held SDK bootstrap retires cold form before partition',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.close);
      final original = _candidateSession();
      fixture.identicalRefreshResponse = original;
      await _seedRecovery(fixture.secrets, original);
      var bootstrapCompleted = false;
      final bootstrap = fixture.initialize().then((client) {
        bootstrapCompleted = true;
        return client;
      });
      await fixture.storage.entered.future;
      final client = Supabase.instance.client;
      // Public SDK operations emit the real initialSession and tokenRefreshed
      // events while local-storage initialization is still held. The synthetic
      // refresh HTTP response intentionally preserves every session byte.
      await client.auth.setInitialSession(original);
      await client.auth.refreshSession();
      expect(client.auth.currentSession?.expiresAt, 4102444800);
      await _turn();
      expect(bootstrapCompleted, isFalse);
      expect(fixture.partitionReady, isFalse);
      expect(fixture.callbacks?.recoveryAuthority, isNull);
      expect(jsonEncode(client.auth.currentSession!.toJson()), original);
      fixture.storage.release.complete();
      expect(await bootstrap, same(client));
      fixture.partitionReady = true;
      await fixture.deepLinks.initialize();
      expect(fixture.callbacks?.recoveryAuthority, isNull);
      expect(await fixture.storage.readCallbackIntent(), isNull);
      expect(await fixture.storage.accessToken(), original);
      expect(fixture.requests, hasLength(1));
      expect(fixture.requests.single.method, 'POST');
      expect(fixture.requests.single.url.path, '/auth/v1/token');
      expect(
        fixture.requests.single.url.queryParameters['grant_type'],
        'refresh_token',
      );
    },
  );

  test(
    'throwing ready hook joins actual initialization before reporting failure',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.close);
      var settled = false;
      final bootstrap = fixture
          .initialize(
            observer: (client, storage) {
              fixture.configure(client, storage);
              throw StateError('fixture-private-observer-canary');
            },
          )
          .whenComplete(() => settled = true);
      final refused = expectLater(
        bootstrap,
        throwsA(
          isA<SecureAuthBootstrapFailure>()
              .having(
                (failure) => failure.reason,
                'reason',
                SecureAuthBootstrapFailureReason.observer,
              )
              .having(
                (failure) => failure.preservesFailureStacks,
                'stacks',
                isTrue,
              )
              .having(
                (failure) => failure.toString(),
                'safe outcome',
                isNot(contains('canary')),
              ),
        ),
      );
      await fixture.storage.entered.future;
      await _turn();
      expect(settled, isFalse);
      fixture.storage.release.complete();
      await refused;
      expect(fixture.storage.completedInitialization, isTrue);
    },
  );

  test(
    'real initialization and observer failures retain both joined causes',
    () async {
      final fixture = _Fixture();
      fixture.storage.failInitialization = true;
      addTearDown(fixture.close);
      var settled = false;
      final bootstrap = fixture
          .initialize(
            observer: (_, _) {
              throw StateError('fixture-private-observer-canary');
            },
          )
          .whenComplete(() => settled = true);
      final refused = expectLater(
        bootstrap,
        throwsA(
          isA<SecureAuthBootstrapFailure>()
              .having(
                (failure) => failure.reason,
                'reason',
                SecureAuthBootstrapFailureReason.initializationAndObserver,
              )
              .having((failure) => failure.failureCount, 'causes', 2)
              .having(
                (failure) => failure.preservesFailureStacks,
                'stacks',
                isTrue,
              )
              .having(
                (failure) => failure.toString(),
                'safe outcome',
                isNot(contains('canary')),
              ),
        ),
      );
      await fixture.storage.entered.future;
      expect(settled, isFalse);
      fixture.storage.release.complete();
      await refused;
    },
  );

  test(
    'Analytics failure joins configured owner cleanup and retains cleanup failure',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.close);
      final cleanupEntered = Completer<void>();
      final cleanupRelease = Completer<void>();
      var cleanupCompleted = false;
      var settled = false;
      final analytics = fixture.analytics();
      final bootstrap = analytics
          .bootstrapAuth(
            onAuthReady: (client, storage) {
              fixture.configure(client, storage);
              throw StateError('fixture-private-bootstrap-canary');
            },
            onAuthFailure: () async {
              cleanupEntered.complete();
              await cleanupRelease.future;
              await fixture.deepLinks.dispose();
              cleanupCompleted = true;
              throw StateError('fixture-private-cleanup-canary');
            },
          )
          .whenComplete(() => settled = true);
      final refused = expectLater(
        bootstrap,
        throwsA(
          isA<SecureAuthBootstrapFailure>()
              .having(
                (failure) => failure.reason,
                'reason',
                SecureAuthBootstrapFailureReason.cleanup,
              )
              .having((failure) => failure.failureCount, 'causes', 2)
              .having(
                (failure) => failure.preservesFailureStacks,
                'stacks',
                isTrue,
              )
              .having(
                (failure) => failure.toString(),
                'safe outcome',
                isNot(contains('canary')),
              ),
        ),
      );
      await fixture.storage.entered.future;
      expect(settled, isFalse);
      fixture.storage.release.complete();
      await cleanupEntered.future;
      expect(settled, isFalse);
      expect(cleanupCompleted, isFalse);
      cleanupRelease.complete();
      await refused;
      expect(cleanupCompleted, isTrue);
    },
  );

  test(
    'cached ordinary bootstrap refuses late observer instead of silently ignoring it',
    () async {
      final analytics = AnalyticsService(authBootstrap: () async => null);
      final original = analytics.bootstrapAuth();
      expect(analytics.bootstrapAuth(), same(original));
      await original;
      var observerCalls = 0;
      await expectLater(
        analytics.bootstrapAuth(
          onAuthReady: (_, _) {
            observerCalls++;
          },
        ),
        throwsA(
          isA<SecureAuthBootstrapFailure>().having(
            (failure) => failure.reason,
            'reason',
            SecureAuthBootstrapFailureReason.lateObserver,
          ),
        ),
      );
      expect(observerCalls, 0);
      expect(analytics.bootstrapAuth(), same(original));
    },
  );

  test(
    'unknown initialized SDK store is refused without replacing its owner',
    () async {
      final fixture = _Fixture();
      addTearDown(fixture.close);
      final initial = fixture.initialize();
      await fixture.storage.entered.future;
      fixture.storage.release.complete();
      final original = await initial;
      final other = _PausedStorage(_Secrets());
      var observerCalls = 0;
      await expectLater(
        initializeSecureSupabaseAuth(
          url: 'https://fixture.invalid',
          publishableKey: 'fixture-public-key',
          storage: other,
          httpClient: fixture.httpClient,
          onAuthReady: (_, _) {
            observerCalls++;
          },
        ),
        throwsA(
          isA<SecureAuthBootstrapFailure>().having(
            (failure) => failure.reason,
            'reason',
            SecureAuthBootstrapFailureReason.alreadyInitialized,
          ),
        ),
      );
      expect(observerCalls, 0);
      expect(other.entered.isCompleted, isFalse);
      expect(Supabase.instance.client, same(original));
    },
  );

  // gotrue 2.26.0 refresh contract through the registered public-key
  // transport: endpoint, body, SDK error shape, sign-out and recorded class.
  for (final row in [
    (
      name: 'typed refresh_token_not_found',
      status: 400,
      body:
          '{"code":"refresh_token_not_found","msg":"Invalid Refresh Token: Refresh Token Not Found"}',
      versioned: true,
      error: isA<AuthApiException>()
          .having((x) => x.statusCode, 'status', '400')
          .having((x) => x.code, 'code', 'refresh_token_not_found'),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.revoked,
    ),
    (
      // The still-valid session survives this answer inside the SDK.
      name: 'typed refresh_token_already_used',
      status: 400,
      body:
          '{"code":"refresh_token_already_used","msg":"Invalid Refresh Token: Already Used"}',
      versioned: true,
      error: null,
      signsOut: false,
      recorded: SupabaseRefreshAnswer.revoked,
    ),
    (
      name: 'legacy error_code without an API version',
      status: 400,
      body:
          '{"error_code":"refresh_token_not_found","msg":"Invalid Refresh Token: Refresh Token Not Found"}',
      versioned: false,
      error: isA<AuthApiException>().having(
        (x) => x.code,
        'code',
        'refresh_token_not_found',
      ),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.revoked,
    ),
    (
      name: 'code without an API version',
      status: 400,
      body: '{"code":"refresh_token_not_found","msg":"Invalid Refresh Token"}',
      versioned: false,
      error: isA<AuthApiException>().having((x) => x.code, 'code', isNull),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.rejected,
    ),
    (
      name: '429 rate limit',
      status: 429,
      body:
          '{"code":"over_request_rate_limit","msg":"Request rate limit reached"}',
      versioned: true,
      error: isA<AuthApiException>()
          .having((x) => x.statusCode, 'status', '429')
          .having((x) => x.code, 'code', 'over_request_rate_limit'),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.rateLimited,
    ),
    (
      name: 'empty error body',
      status: 400,
      body: '',
      versioned: true,
      error: isA<AuthUnknownException>(),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.unreadable,
    ),
    (
      name: 'undecodable error body',
      status: 400,
      body: 'fixture gateway page',
      versioned: true,
      error: isA<AuthUnknownException>(),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.unreadable,
    ),
    (
      name: 'success without a session',
      status: 200,
      body: '{}',
      versioned: true,
      error: isA<AuthSessionMissingException>(),
      signsOut: true,
      recorded: SupabaseRefreshAnswer.accepted,
    ),
  ]) {
    test('SDK refresh contract: ${row.name}', () async {
      final storage = SecureSupabaseAuthStorage(
        legacySessionKey: 'fixture-refresh-contract',
        secretStore: _Secrets(),
      );
      await storage.persistSession(_candidateSession());
      final requests = <http.Request>[];
      final inner = MockClient((request) async {
        requests.add(request);
        return http.Response(
          row.body,
          row.status,
          request: request,
          headers: {
            'content-type': 'application/json',
            if (row.versioned) 'x-supabase-api-version': '2024-01-01',
          },
        );
      });
      addTearDown(inner.close);
      final client = await initializeSecureSupabaseAuth(
        url: 'https://fixture.invalid',
        publishableKey: 'fixture-public-key',
        storage: storage,
        httpClient: inner,
      );
      expect(client.auth.currentSession?.refreshToken, 'fixture-refresh');
      expect(supabaseRefreshAnswer(client, 'fixture-refresh'), isNull);
      // Supabase.initialize recovers the stored session after it returns;
      // GoTrue discards a refresh outcome that races that recovery.
      final restored = client.auth.currentSession;
      for (
        var turn = 0;
        turn < 1000 && identical(client.auth.currentSession, restored);
        turn++
      ) {
        await _turn();
      }
      expect(client.auth.currentSession, isNot(same(restored)));
      final signOuts = <SignOutReason?>[];
      final authErrors = <Object>[];
      final observed = client.auth.onAuthStateChange.listen((state) {
        if (state.event == AuthChangeEvent.signedOut) {
          signOuts.add(state.signOutReason);
        }
      }, onError: authErrors.add);
      addTearDown(observed.cancel);

      final refreshing = client.auth.refreshSession();
      final error = row.error;
      if (error == null) {
        expect((await refreshing).session?.refreshToken, 'fixture-refresh');
      } else {
        await expectLater(refreshing, throwsA(error));
      }
      await _turn();

      final request = requests.single;
      expect(request.method, 'POST');
      expect(request.url.path, '/auth/v1/token');
      expect(request.url.queryParameters, {'grant_type': 'refresh_token'});
      expect(request.headers['x-supabase-api-version'], '2024-01-01');
      expect(request.body, '{"refresh_token":"fixture-refresh"}');
      expect(signOuts, [if (row.signsOut) SignOutReason.sessionExpired]);
      expect(authErrors, isEmpty);
      expect(supabaseRefreshAnswer(client, 'fixture-refresh'), row.recorded);
      expect(supabaseRefreshAnswer(client, 'fixture-other'), isNull);
    });
  }

  test(
    'refresh answers reach the caller unchanged and only refresh POSTs record',
    () async {
      final storage = SecureSupabaseAuthStorage(
        legacySessionKey: 'fixture-refresh-transport',
        secretStore: _Secrets(),
      );
      late http.Response next;
      final inner = MockClient((_) async => next);
      addTearDown(inner.close);
      final client = await initializeSecureSupabaseAuth(
        url: 'https://fixture.invalid',
        publishableKey: 'fixture-public-key',
        storage: storage,
        httpClient: inner,
      );
      final transport = requireSupabaseAuthTransport(client);
      final refresh = Uri.parse(
        'https://fixture.invalid/auth/v1/token?grant_type=refresh_token',
      );
      const json = {'content-type': 'application/json'};
      for (final (token, answer, recorded) in [
        (
          'fixture-a',
          http.Response('upstream unavailable', 503),
          SupabaseRefreshAnswer.unavailable,
        ),
        // Bytes the declared charset cannot decode still pass through.
        (
          'fixture-b',
          http.Response.bytes([0xff, 0xfe], 400, headers: json),
          SupabaseRefreshAnswer.unreadable,
        ),
        (
          'fixture-c',
          http.Response.bytes(
            [0x7b, 0x7d],
            400,
            headers: {'content-type': 'not a media type'},
          ),
          SupabaseRefreshAnswer.unreadable,
        ),
        (
          'fixture-d',
          http.Response(
            '{"code":"refresh_token_not_found"}',
            400,
            headers: {...json, 'x-supabase-api-version': '2024-01-01'},
          ),
          SupabaseRefreshAnswer.revoked,
        ),
        // A proven revocation stays proven for its token.
        (
          'fixture-d',
          http.Response('{"code":"over_request_rate_limit"}', 429),
          SupabaseRefreshAnswer.revoked,
        ),
      ]) {
        next = answer;
        final carried = await transport.post(
          refresh,
          headers: json,
          body: jsonEncode({'refresh_token': token}),
        );
        expect(carried.statusCode, answer.statusCode);
        expect(carried.bodyBytes, answer.bodyBytes);
        expect(carried.headers, answer.headers);
        expect(supabaseRefreshAnswer(client, token), recorded);
      }
      next = http.Response(
        '{"code":"refresh_token_not_found"}',
        400,
        headers: {...json, 'x-supabase-api-version': '2024-01-01'},
      );
      final body = jsonEncode({'refresh_token': 'fixture-e'});
      await transport.post(
        Uri.parse('https://fixture.invalid/auth/v1/logout'),
        body: body,
      );
      await transport.post(
        Uri.parse('https://fixture.invalid/auth/v1/token?grant_type=password'),
        body: body,
      );
      await transport.post(refresh, body: utf8.encode(body));
      expect(supabaseRefreshAnswer(client, 'fixture-e'), isNull);
      expect(
        () => transport.observePostAnswers((_, _, _) {}),
        throwsStateError,
      );
    },
  );
}
