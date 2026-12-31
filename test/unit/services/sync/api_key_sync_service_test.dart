// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';

MockSecureStorageService storageWithWitness() {
  final storage = MockSecureStorageService();
  String? witness;
  const key = 'synced_keys_witness_v1';
  when(() => storage.read(key)).thenAnswer((_) async => witness);
  when(() => storage.write(key, any())).thenAnswer((call) async {
    witness = call.positionalArguments.last as String;
  });
  return storage;
}

void main() {
  test(
    'unknown API key write preserves agreement and next push reads revision',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      const userId = 'bounded-keys';
      final identity = LocalDataIdentity.authenticated(userId);
      final client = FakeSyncServer.entitled().newClient(userId: userId);
      await client.writeProfile({'id': userId});
      final adapter = FakeSupabaseAdapter(client);
      final auth = MockSyncAuthService();
      when(() => auth.userId).thenReturn(userId);
      when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      final storage = storageWithWitness();
      when(
        () => storage.compareAndReplaceApiKeys(
          any(),
          any(),
          onAgreed: any(named: 'onAgreed'),
        ),
      ).thenAnswer((call) async {
        await (call.namedArguments[#onAgreed] as Future<void> Function()?)
            ?.call();
        return true;
      });
      when(
        () => storage.exportAllApiKeys(),
      ).thenAnswer((_) async => {'api_key_openrouter': 'test-secret'});
      final service = ApiKeySyncService(
        encryption: await initTestEncryption(),
        auth: auth,
        storage: storage,
        supabase: adapter,
        timeouts: const SyncTimeouts(
          read: Duration(milliseconds: 5),
          write: Duration(milliseconds: 5),
        ),
        ownershipGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
      );
      final prefs = await LocalDataPreferences.getInstance(identity);
      const key = 'api_key_sync_agreement_v1';
      adapter.beforeUpdate = (table) => Completer<void>().future;
      expect(
        await service.pushApiKeysWithResult().timeout(
          const Duration(seconds: 2),
        ),
        ApiKeyPushResult.unknown,
      );
      final pending = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
      expect(pending['pending'], isTrue);
      expect(pending['revision'], 0);
      expect(
        logs.where((l) => l.contains('event=${LogEvents.syncPushTimedOut.id}')),
        hasLength(1),
      );
      expect(
        logs.any((l) => l.contains('event=${LogEvents.syncPushFailed.id}')),
        isFalse,
      );
      final calls = <String>[];
      adapter.beforeSelect = (table) {
        calls.add('read');
      };
      adapter.beforeUpdate = (table) {
        calls.add('write');
      };
      expect(await service.pushApiKeysWithResult(), ApiKeyPushResult.conflict);
      expect(calls, ['read']);
      expect(
        await service.resolveConflict(
          service.conflict!,
          ApiKeyConflictChoice.local,
        ),
        ApiKeyPushResult.pushed,
      );
      expect(calls, ['read', 'read', 'write']);
      final agreed = jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
      expect(agreed['revision'], 1);
      expect(agreed['pending'], isNot(true));
      when(() => storage.exportAllApiKeys()).thenAnswer((_) async => {});
      adapter.beforeUpdate = (table) => Completer<void>().future;
      expect(
        await service.pushApiKeysWithResult().timeout(
          const Duration(seconds: 2),
        ),
        ApiKeyPushResult.unknown,
      );
      final pendingDelete =
          jsonDecode(prefs.getString(key)!) as Map<String, dynamic>;
      expect(pendingDelete['pending'], isTrue);
      expect(pendingDelete['revision'], agreed['revision']);
      adapter.beforeSelect = (table) => Completer<void>().future;
      expect(
        await service.hasCloudApiKeys().timeout(const Duration(seconds: 2)),
        isFalse,
      );
      expect(
        await service.pushApiKeysWithResult().timeout(
          const Duration(seconds: 2),
        ),
        ApiKeyPushResult.unknown,
      );
      expect(
        await service.pullApiKeys().timeout(const Duration(seconds: 2)),
        isFalse,
      );
    },
    timeout: const Timeout(Duration(seconds: 3)),
  );

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  test('agreement is account-prefixed and never uses legacy scope', () async {
    const userId = 'api-key-sync-account';
    final identity = LocalDataIdentity.authenticated(userId);
    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: userId);
    await client.writeProfile({'id': userId, 'reset_generation': 0});
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
    when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => true);
    final storage = storageWithWitness();
    when(
      () => storage.compareAndReplaceApiKeys(
        any(),
        any(),
        onAgreed: any(named: 'onAgreed'),
      ),
    ).thenAnswer((call) async {
      await (call.namedArguments[#onAgreed] as Future<void> Function()?)
          ?.call();
      return true;
    });
    when(
      () => storage.exportAllApiKeys(),
    ).thenAnswer((_) async => const {'api_key_openrouter': 'account-secret'});
    final encryption = await initTestEncryption();
    final service = ApiKeySyncService(
      encryption: encryption,
      auth: auth,
      storage: storage,
      supabase: FakeSupabaseAdapter(client),
      ownershipGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      ),
    );

    expect(await service.pushApiKeys(force: true), isTrue);

    final preferences = await SharedPreferences.getInstance();
    final scopedKey = localDataPreferenceKey(
      identity,
      'api_key_sync_agreement_v1',
    );
    expect(preferences.getString(scopedKey), isNotNull);
    expect(preferences.containsKey('api_key_sync_last_pushed_hash'), isFalse);
    expect(
      preferences.containsKey(
        'api_keys_last_pushed_hash.${identity.namespace}',
      ),
      isFalse,
    );
  });

  test('reset-generation rejection prevents API-key profile writes', () async {
    const userId = 'stale-api-key-sync-account';
    final identity = LocalDataIdentity.authenticated(userId);
    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: userId);
    await client.writeProfile({'id': userId, 'reset_generation': 0});
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
    when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => false);
    final storage = storageWithWitness();
    when(
      () => storage.compareAndReplaceApiKeys(
        any(),
        any(),
        onAgreed: any(named: 'onAgreed'),
      ),
    ).thenAnswer((call) async {
      await (call.namedArguments[#onAgreed] as Future<void> Function()?)
          ?.call();
      return true;
    });
    when(
      () => storage.exportAllApiKeys(),
    ).thenAnswer((_) async => const {'api_key_openrouter': 'must-not-upload'});
    final service = ApiKeySyncService(
      encryption: await initTestEncryption(),
      auth: auth,
      storage: storage,
      supabase: FakeSupabaseAdapter(client),
      ownershipGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      ),
    );

    expect(await service.pushApiKeys(force: true), isFalse);
    expect((await client.readProfile())!['encrypted_api_keys'], isNull);
    verifyNever(() => storage.exportAllApiKeys());
  });

  test(
    'push result distinguishes export failure from unchanged skip',
    () async {
      const userId = 'api-key-push-outcome-account';
      final identity = LocalDataIdentity.authenticated(userId);
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: userId);
      await client.writeProfile({'id': userId, 'reset_generation': 0});
      final auth = MockSyncAuthService();
      when(() => auth.userId).thenReturn(userId);
      when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      final storage = storageWithWitness();
      when(
        () => storage.compareAndReplaceApiKeys(
          any(),
          any(),
          onAgreed: any(named: 'onAgreed'),
        ),
      ).thenAnswer((call) async {
        await (call.namedArguments[#onAgreed] as Future<void> Function()?)
            ?.call();
        return true;
      });
      when(
        () => storage.exportAllApiKeys(),
      ).thenThrow(StateError('secure storage unavailable'));
      final service = ApiKeySyncService(
        encryption: await initTestEncryption(),
        auth: auth,
        storage: storage,
        supabase: FakeSupabaseAdapter(client),
        ownershipGuard: SyncIdentityGuard(
          identity: identity,
          currentSupabaseUserId: () => userId,
        ),
      );

      expect(await service.pushApiKeysWithResult(), ApiKeyPushResult.failed);

      when(
        () => storage.exportAllApiKeys(),
      ).thenAnswer((_) async => const {'api_key_openrouter': 'stable-secret'});
      expect(
        await service.pushApiKeysWithResult(force: true),
        ApiKeyPushResult.pushed,
      );
      expect(await service.pushApiKeysWithResult(), ApiKeyPushResult.unchanged);
    },
  );

  test('v3 API-key writes advance a replay-resistant revision', () async {
    const userId = 'versioned-api-key-account';
    final identity = LocalDataIdentity.authenticated(userId);
    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: userId);
    await client.writeProfile({'id': userId, 'reset_generation': 0});
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    when(() => auth.isSyncEnabled()).thenAnswer((_) async => true);
    when(() => auth.getStoredResetGeneration()).thenAnswer((_) async => 0);
    when(
      () => auth.ensureCurrentResetGeneration(),
    ).thenAnswer((_) async => true);
    var localKeys = const {'api_key_openrouter': 'old-secret'};
    final storage = storageWithWitness();
    when(
      () => storage.compareAndReplaceApiKeys(
        any(),
        any(),
        onAgreed: any(named: 'onAgreed'),
      ),
    ).thenAnswer((call) async {
      await (call.namedArguments[#onAgreed] as Future<void> Function()?)
          ?.call();
      return true;
    });
    when(() => storage.exportAllApiKeys()).thenAnswer((_) async => localKeys);
    final encryption = await initTestEncryption();
    encryption.setArgon2idWritesEnabled(true);
    encryption.setAadWritesEnabled(true);
    final service = ApiKeySyncService(
      encryption: encryption,
      auth: auth,
      storage: storage,
      supabase: FakeSupabaseAdapter(client),
      ownershipGuard: SyncIdentityGuard(
        identity: identity,
        currentSupabaseUserId: () => userId,
      ),
    );

    expect(await service.pushApiKeys(force: true), isTrue);
    final oldProfile = (await client.readProfile())!;
    final oldEnvelope = EncryptedSyncData(
      encryptedContent: oldProfile['encrypted_api_keys'] as String,
      nonce: oldProfile['api_keys_nonce'] as String,
    );
    expect(oldProfile['api_keys_revision'], 1);

    localKeys = const {'api_key_openrouter': 'new-secret'};
    expect(await service.pushApiKeys(force: true), isTrue);
    final currentProfile = (await client.readProfile())!;
    expect(currentProfile['api_keys_revision'], 2);
    await expectLater(
      encryption.decryptApiKeys(
        oldEnvelope,
        context: SyncCiphertextContext(
          ownerUserId: userId,
          recordType: 'user_sync_profiles.encrypted_api_keys',
          recordId: userId,
          revision: 2,
        ),
      ),
      throwsA(isA<SyncEncryptionException>()),
    );
  });
}
