// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_public_key.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/deep_link/owned_auth_callbacks.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';

import 'mock_services.dart';

final class RecoverySdkSecrets implements SupabaseAuthSecretStore {
  final values = <String, String>{};
  Future<void> Function(String key, String value)? beforeWrite;
  Future<void> Function(String key)? beforeRead;
  Future<void> Function(String key)? beforeDelete;
  @override
  Future<String?> read(String key) async {
    final captured = values[key];
    await beforeRead?.call(key);
    return captured;
  }

  @override
  Future<void> write(String key, String value) async {
    await beforeWrite?.call(key, value);
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    await beforeDelete?.call(key);
    values.remove(key);
  }
}

Map<String, dynamic> _user(String id) => {
  'id': id,
  'aud': 'authenticated',
  'role': 'authenticated',
  'email': '$id@fixture.invalid',
  'created_at': '2026-10-02T00:00:00Z',
  'app_metadata': <String, dynamic>{},
  'user_metadata': <String, dynamic>{},
};
Map<String, dynamic> _session(String id) => {
  'access_token': 'fixture-access-$id',
  'refresh_token': 'fixture-refresh-$id',
  'token_type': 'bearer',
  'expires_in': 3600,
  'user': _user(id),
};

final class RecoverySdkFixture {
  final secrets = RecoverySdkSecrets();
  final departures = AuthDepartureCoordinator();
  final requests = <http.Request>[];
  final launched = Completer<void>();
  final tokenEntered = Completer<void>.sync();
  final recoverEntered = Completer<void>();
  final profileEntered = Completer<void>();
  final updateEntered = Completer<void>();
  late final SecureSupabaseAuthStorage storage;
  late final SupabaseClient client;
  late final OwnedAuthCallbacks callbacks;
  late SyncAuthService service;
  StreamSubscription<AuthState>? persistence;
  StreamSubscription<AuthState>? callbackEvents;
  final retirementFailures = <Object>[];
  final pendingWrites = <Future<void>>{};
  String? partition = 'origin';
  bool partitionReady = true;
  bool failProfile = false;
  bool changeUpdatedUserSnapshot = false;
  DateTime now = DateTime.now();
  Object? recoverError;
  int recoverStatus = 200;
  String? tokenErrorCode;
  int tokenErrorStatus = 400;
  Future<void>? tokenRelease;
  Future<void>? recoverRelease;
  Future<void>? profileRelease;
  Future<void>? updateRelease;
  http.Response Function()? updateResponse;
  Future<bool> Function(Uri)? launch;
  String? googleCodeChallenge;
  Future<bool> Function(String?, bool Function())? activate;

  int get exchanges =>
      requests.where((r) => r.url.path == '/auth/v1/token').length;
  int get passwordUpdates => requests
      .where((r) => r.url.path == '/auth/v1/user' && r.method == 'PUT')
      .length;

  Uri callbackUri(String address) {
    final redirect = requests
        .where((r) => r.url.path == '/auth/v1/recover')
        .lastOrNull
        ?.url
        .queryParameters['redirect_to'];
    final uri = Uri.parse(address);
    if (redirect == null) return uri;
    final state = Uri.parse(redirect).queryParameters['state'];
    return uri.replace(query: '${uri.query}&state=$state');
  }

  Future<void> initialize({bool signedOut = false}) async {
    storage = SecureSupabaseAuthStorage(
      legacySessionKey: 'fixture-auth',
      secretStore: secrets,
      clock: () => now,
    );
    await storage.initialize();
    final transport = SupabasePublicKeyClient(
      SupabasePublicKey('fixture-anon'),
      MockClient((request) async {
        requests.add(request);
        final path = request.url.path;
        if (path == '/auth/v1/token') {
          if (request.url.queryParameters['grant_type'] == 'refresh_token') {
            final refreshed = _session('candidate');
            refreshed['refresh_token'] = 'fixture-refresh-candidate-rotated';
            return _json(request, refreshed);
          }
          expect(request.url.queryParameters['grant_type'], 'pkce');
          final body = jsonDecode(request.body) as Map<String, dynamic>;
          expect(body['code_verifier'], isA<String>());
          final challenge = base64UrlEncode(
            sha256.convert(ascii.encode(body['code_verifier'] as String)).bytes,
          ).replaceAll('=', '');
          expect(
            challenge,
            googleCodeChallenge ??
                (jsonDecode(
                      requests
                          .lastWhere((r) => r.url.path == '/auth/v1/recover')
                          .body,
                    )
                    as Map)['code_challenge'],
          );
          if (!tokenEntered.isCompleted) tokenEntered.complete();
          await tokenRelease;
          final rejection = tokenErrorCode;
          if (rejection != null) {
            return _json(request, {
              'code': rejection,
              'error_code': rejection,
              'msg': 'Fixture link is no longer valid',
            }, status: tokenErrorStatus);
          }
          return _json(request, _session('candidate'));
        }
        if (path == '/auth/v1/recover') {
          final failure = recoverError;
          if (failure != null) throw failure;
          if (!recoverEntered.isCompleted) recoverEntered.complete();
          await recoverRelease;
          return _json(request, {
            if (recoverStatus == 429)
              'error_code': 'over_email_send_rate_limit',
            if (recoverStatus >= 400) 'msg': 'Fixture reset request rejected',
          }, status: recoverStatus);
        }
        if (path == '/auth/v1/user' && request.method == 'PUT') {
          if (!updateEntered.isCompleted) updateEntered.complete();
          await updateRelease;
          final override = updateResponse;
          if (override != null) return override();
          final updated = _user('candidate');
          if (changeUpdatedUserSnapshot) {
            updated['user_metadata'] = {'fixture_password_revision': 1};
          }
          return _json(request, updated);
        }
        if (path == '/auth/v1/logout') {
          return _json(request, <String, dynamic>{});
        }
        if (path == '/rest/v1/rpc/bootstrap_sync_ciphertext_session_v4') {
          return _json(request, 'ok');
        }
        if (path == '/rest/v1/rpc/is_own_sync_encryption_reset_pending') {
          return _json(request, false);
        }
        if (path == '/rest/v1/user_sync_profiles') {
          if (!profileEntered.isCompleted) profileEntered.complete();
          await profileRelease;
          if (failProfile) {
            return _json(request, {
              'message': 'fixture-profile-unavailable',
            }, status: 503);
          }
          return _json(request, {
            'id': 'candidate',
            'encryption_salt': 'fixture-salt',
            'is_deleted': false,
            'reset_generation': 0,
          });
        }
        throw StateError(
          'Unexpected fixture SDK operation ${request.method} $path',
        );
      }),
    );
    client = SupabaseClient(
      'https://fixture.invalid',
      'fixture-anon',
      authOptions: AuthClientOptions(
        autoRefreshToken: false,
        authFlowType: AuthFlowType.pkce,
        pkceAsyncStorage: storage,
      ),
      httpClient: transport,
    );
    registerSupabaseAuthTransport(client, transport);
    if (signedOut) {
      partition = null;
    } else {
      await client.auth.setInitialSession(jsonEncode(_session('origin')));
      final prior = client.auth.currentSession;
      if (prior == null) throw StateError('Fixture origin missing');
      await storage.persistSession(jsonEncode(prior.toJson()));
    }
    persistence = client.auth.onAuthStateChange.listen((state) {
      final session = state.session;
      final work = session == null
          ? storage.removePersistedSession()
          : storage.persistSession(jsonEncode(session.toJson()));
      pendingWrites.add(work);
      unawaited(
        work.whenComplete(() {
          pendingWrites.remove(work);
        }),
      );
    });
    callbacks = OwnedAuthCallbacks(
      storage: storage,
      currentUserId: () => partition,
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
          partition == id &&
          client.auth.currentUser?.id == id,
      coldRecoveryHandler: (intent, code) =>
          service.handleOwnedPasswordRecovery(intent, code),
    );
    callbackEvents = client.auth.onAuthStateChange.listen((state) {
      if (state.event == AuthChangeEvent.tokenRefreshed ||
          state.event == AuthChangeEvent.signedOut ||
          state.event == AuthChangeEvent.signedIn) {
        unawaited(
          callbacks.invalidateRecoveryAuthority().catchError((Object error) {
            retirementFailures.add(error);
          }),
        );
      }
    });
    service = buildService();
  }

  SyncAuthService buildService() {
    final local = MockSecureStorageService();
    final values = <String, String>{};
    // A mocked store is no account partition: sign-out departs Guest here and
    // erases no device keys.
    when(
      () => local.localDataIdentity,
    ).thenReturn(const LocalDataIdentity.guest());
    when(
      () => local.read(any()),
    ).thenAnswer((i) async => values[i.positionalArguments.first]);
    when(() => local.write(any(), any())).thenAnswer((i) async {
      values[i.positionalArguments.first as String] =
          i.positionalArguments[1] as String;
    });
    when(() => local.delete(any())).thenAnswer((i) async {
      values.remove(i.positionalArguments.first);
    });
    return SyncAuthService(
      supabaseClient: client,
      secureStorage: local,
      ownedAuthCallbacks: callbacks,
      authCallbackStorage: storage,
      authCallbackClock: storage.authCallbackNow,
      accountReplacementCoordinator: departures,
      prepareReversibleAuthDeparture: departures.prepareReversible,
      useDesktopGoogleSignIn: true,
      deviceSessionProbe: () async => true,
      deviceRegistration: () async {},
      launchAuthBrowser: (uri) async {
        if (!launched.isCompleted) launched.complete();
        return launch == null ? true : launch!(uri);
      },
      activateLocalDataIdentityWithAuthority: (id, {required isCurrent}) async {
        if (!isCurrent()) return false;
        final custom = activate;
        if (custom != null) return custom(id, isCurrent);
        partition = id;
        return isCurrent();
      },
    );
  }

  /// Establishes the exact PKCE/session proof using only the injected MockClient.
  Future<void> ready() async {
    expect(
      await service.sendPasswordResetEmail('fixture@fixture.invalid'),
      isTrue,
    );
    expect(
      await callbacks.observe(
        callbackUri('unboundchat://auth-callback?code=fixture-form'),
      ),
      OwnedAuthCallbackDisposition.recoveryReady,
    );
  }

  Future<void> replaceWithForeignSession() => client.auth
      .setInitialSession(jsonEncode(_session('foreign')))
      .then<void>((_) {});

  Future<void> close() async {
    await service.dispose();
    await callbackEvents?.cancel();
    await callbacks.dispose();
    expect(retirementFailures, isEmpty);
    await persistence?.cancel();
    await Future.wait(pendingWrites.toList(growable: false));
    await client.dispose();
  }
}

http.Response _json(http.Request request, Object? value, {int status = 200}) =>
    http.Response(
      jsonEncode(value),
      status,
      headers: {'content-type': 'application/json'},
      request: request,
    );
