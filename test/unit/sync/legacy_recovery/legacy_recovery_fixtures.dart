// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart' show BooleanExpressionOperators;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/test_data_builders.dart';

const recoveryOwner = '00000000-0000-4000-8000-000000000001';
const recoveryChatSyncId = '00000000-0000-4000-8000-000000000002';
const recoveryChatTitle = 'Recovery fixture chat';
const recoveryMessageBody = 'SENTINEL-BODY-7f3a';
const recoverySalt = 'SENTINEL-SALT-7f3a';
const bootstrapRpc = 'bootstrap_sync_ciphertext_session_v3';
const pendingResetRpc = 'is_own_sync_encryption_reset_pending';
const profileTable = 'user_sync_profiles';

Future<int> seedRecoveryChat(AppDatabase db) async {
  final chat = await insertTestConversation(
    db,
    title: recoveryChatTitle,
    syncId: recoveryChatSyncId,
  );
  await insertTestMessage(
    db,
    conversationId: chat.id,
    content: recoveryMessageBody,
  );
  return chat.id;
}

Future<Conversation> readRecoveryChat(AppDatabase db, int id) => (db.select(
  db.conversations,
)..where((row) => row.id.equals(id))).getSingle();

Future<List<Message>> readVisibleRecoveryMessages(AppDatabase db, int id) =>
    (db.select(db.messages)..where(
          (row) => row.conversationId.equals(id) & row.isDeleted.equals(false),
        ))
        .get();

SyncIdentityGuard recoveryOwnership(SupabaseClient adapter) =>
    SyncIdentityGuard(
      identity: LocalDataIdentity.authenticated(recoveryOwner),
      currentSupabaseUserId: () => adapter.auth.currentUser?.id,
    );

Future<void> seedActiveRecoveryProfile(FakeSyncServerClient client) =>
    client.writeProfile({
      'id': recoveryOwner,
      'encryption_salt': recoverySalt,
      'is_deleted': false,
    });

class RecoveryAuthFixture {
  RecoveryAuthFixture({bool recordHttpRequests = false, FakeSyncServer? server})
    : server = server ?? FakeSyncServer.entitled() {
    SharedPreferences.setMockInitialValues({});
    late final SupabaseClient supabase;
    if (recordHttpRequests) {
      final recording = _recordHttpRequests(client, calls);
      supabase = recording;
      addTearDown(recording.dispose);
    } else {
      final recording = _RecordingAdapter(client, calls);
      adapter = recording;
      adapter.beforeRpc = (rpc) => calls.add('rpc:$rpc');
      adapter.beforeSelect = (table) => calls.add('select:$table');
      supabase = recording;
      addTearDown(recording.disposeAuth);
    }
    when(
      () => storage.localDataIdentity,
    ).thenReturn(LocalDataIdentity.authenticated(recoveryOwner));
    when(() => storage.read(any())).thenAnswer(
      (call) async => secrets[call.positionalArguments.single as String],
    );
    when(() => storage.delete(any())).thenAnswer((call) async {
      final key = call.positionalArguments.single as String;
      deletedKeys.add(key);
      secrets.remove(key);
    });
    service = SyncAuthService(
      supabaseClient: supabase,
      secureStorage: storage,
      ownershipGuard: recoveryOwnership(supabase),
      deviceSessionProbe: () async => true,
      deviceRegistration: () async {},
      bootstrapClock: () => DateTime.fromMillisecondsSinceEpoch(0, isUtc: true),
      prepareAuthDeparture: (_) async {
        localEffects.add('prepare departure');
      },
      switchLocalDataIdentity: (userId) async {
        expect(userId, anyOf(isNull, recoveryOwner));
        activeIdentity = userId;
        final effect = userId == null ? 'activate Guest' : 'activate owner';
        calls.add('local:$effect');
        localEffects.add(effect);
        return true;
      },
      deleteLocalAccountAndActivateGuest:
          ({
            required expectedIdentity,
            required isCurrent,
            required canRetry,
            required deleteRemoteAccount,
            required confirmedRemoteIntent,
            required clearAuthStorage,
            required finalizeDeletion,
          }) async {
            localEffects.add('erase account partition');
            return false;
          },
    );
    addTearDown(service.dispose);
  }

  final FakeSyncServer server;
  late final client = server.newClient(userId: recoveryOwner);
  final storage = MockSecureStorageService();
  final calls = <String>[];
  final localEffects = <String>[];
  final deletedKeys = <String>[];
  final secrets = <String, String>{};
  late final FakeSupabaseAdapter adapter;
  late final SyncAuthService service;
  String? activeIdentity = recoveryOwner;

  Future<SyncAuthResult> signIn() => service.signInWithEmail(
    email: 'fixture@example.invalid',
    password: 'SENTINEL-PASSWORD-7f3a',
  );
}

SupabaseClient _recordHttpRequests(
  FakeSyncServerClient client,
  List<String> calls,
) => SupabaseClient(
  'https://fixture.invalid',
  'SENTINEL-SDK-KEY-7f3a',
  authOptions: const AuthClientOptions(autoRefreshToken: false),
  httpClient: MockClient((request) async {
    final route = '${request.method} ${request.url.path}';
    calls.add(route);
    final Object? body;
    switch (route) {
      case 'POST /auth/v1/token':
        expect(request.url.queryParameters['grant_type'], 'password');
        body = {
          'access_token': 'SENTINEL-ACCESS-7f3a',
          'refresh_token': 'SENTINEL-REFRESH-7f3a',
          'token_type': 'bearer',
          'expires_in': 3600,
          'user': {
            'id': recoveryOwner,
            'aud': 'authenticated',
            'created_at': DateTime.fromMillisecondsSinceEpoch(
              0,
              isUtc: true,
            ).toIso8601String(),
          },
        };
      case 'POST /rest/v1/rpc/$bootstrapRpc':
        body = true;
      case 'POST /rest/v1/rpc/$pendingResetRpc':
        body = client.isEncryptionResetPending;
      case 'GET /rest/v1/$profileTable':
        final profile = await client.readProfile();
        body = [?profile];
      default:
        return http.Response(
          '{"message":"Unexpected fixture request"}',
          404,
          request: request,
        );
    }
    return http.Response(
      jsonEncode(body),
      200,
      headers: {'content-type': 'application/json'},
      request: request,
    );
  }),
);

class _RecordingAdapter extends FakeSupabaseAdapter {
  _RecordingAdapter(super.client, List<String> calls) {
    _recordedAuth = _RecordingAuth(super.auth, calls);
  }

  late final _RecordingAuth _recordedAuth;

  @override
  GoTrueClient get auth => _recordedAuth;

  void disposeAuth() => super.auth.dispose();
}

class _RecordingAuth extends Mock implements GoTrueClient {
  _RecordingAuth(this.delegate, this.calls);

  final GoTrueClient delegate;
  final List<String> calls;
  bool _signedIn = false;

  @override
  User? get currentUser => _signedIn ? delegate.currentUser : null;

  @override
  Session? get currentSession => _signedIn ? delegate.currentSession : null;

  @override
  Stream<AuthState> get onAuthStateChange => delegate.onAuthStateChange;

  @override
  Future<AuthResponse> signInWithPassword({
    String? email,
    String? phone,
    required String password,
    String? captchaToken,
  }) async {
    calls.add('auth:signInWithPassword');
    final response = await delegate.signInWithPassword(
      email: email,
      password: password,
    );
    _signedIn = true;
    return response;
  }

  @override
  Future<void> signOut({SignOutScope scope = SignOutScope.local}) async {
    calls.add('auth:signOut:${scope.name}');
    await delegate.signOut(scope: scope);
  }
}

/// Use the real storage owner and substitute only the platform keyring.
SecureStorageService recoveryPlatformStorage() {
  SecureStorageReadCache.clearAll();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  final values = <String, String>{};
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(channel, (call) async {
    final key = call.arguments['key'] as String;
    final captured = values[key];
    switch (call.method) {
      case 'read':
        return captured;
      case 'write':
        values[key] = call.arguments['value'] as String;
        return null;
      case 'delete':
        values.remove(key);
        return null;
      default:
        throw MissingPluginException(call.method);
    }
  });
  addTearDown(() {
    messenger.setMockMethodCallHandler(channel, null);
    SecureStorageReadCache.clearAll();
  });
  return SecureStorageService(
    localDataIdentity: LocalDataIdentity.authenticated(recoveryOwner),
  );
}
