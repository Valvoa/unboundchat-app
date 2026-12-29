// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import '../../../helpers/service_failure_logs.dart';

class _MemorySecretStore implements SupabaseAuthSecretStore {
  _MemorySecretStore([Map<String, String>? initial]) : values = {...?initial};

  final Map<String, String> values;
  bool failWrites = false;
  bool failDeletes = false;
  bool failReads = false;
  Completer<void>? heldDelete;

  @override
  Future<void> delete(String key) async {
    await heldDelete?.future;
    if (failDeletes) throw StateError('secure storage unavailable');
    values.remove(key);
  }

  @override
  Future<String?> read(String key) async {
    if (failReads) throw StateError('secure storage unavailable');
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    if (failWrites) throw StateError('secure storage unavailable');
    values[key] = value;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('failed session writes log safely and leave the queue usable', () async {
    final failureLogs = captureServiceFailureLogs();
    final secrets = _MemorySecretStore()..failWrites = true;
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: 'session-fixture',
      secretStore: secrets,
    );
    await storage.initialize();
    await expectLater(
      storage.persistSession('private-failure-content'),
      throwsStateError,
    );
    secrets.failWrites = false;
    await storage.persistSession('next-session');
    expect(await storage.accessToken(), 'next-session');
    expectServiceFailureLog(
      failureLogs,
      event: 'storage.auth_persistence.degraded',
      source: 'secure_supabase_auth_storage',
    );
  });

  const legacySessionKey = 'sb-project-auth-token';

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  test('Supabase auth options use one encrypted store and PKCE', () {
    final options = secureSupabaseAuthOptions(
      supabaseUrl: 'https://project.supabase.co',
    );
    final storage = options.localStorage as SecureSupabaseAuthStorage;

    expect(options.authFlowType, AuthFlowType.pkce);
    expect(options.pkceAsyncStorage, same(storage));
    expect(storage.legacySessionKey, legacySessionKey);
  });

  test(
    'initialization Retry repeats a failed secure read instead of caching it',
    () async {
      final logs = captureServiceFailureLogs();
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var failReads = true;
      var reads = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'read') {
          reads++;
          if (failReads) throw PlatformException(code: 'read_failed');
        }
        return null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      final storage = SecureSupabaseAuthStorage(
        legacySessionKey: legacySessionKey,
      );
      await expectLater(
        storage.initialize(),
        throwsA(isA<PlatformException>()),
      );
      final firstReads = reads;
      failReads = false;
      await storage.initialize();
      expect(reads, greaterThan(firstReads));
      expect(
        logs.any(
          (line) =>
              line.contains('event=storage.secure_storage_read.failed') &&
              line.contains('errorCode=secure_storage_read_failed') &&
              line.contains('errorType='),
        ),
        isTrue,
      );
    },
  );

  test('initialize migrates the plaintext session then removes it', () async {
    const session = '{"access_token":"session-secret"}';
    SharedPreferences.setMockInitialValues({legacySessionKey: session});
    final store = _MemorySecretStore();
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: legacySessionKey,
      secretStore: store,
    );

    await storage.initialize();

    expect(await storage.accessToken(), session);
    expect(store.values[SecureSupabaseAuthStorage.sessionStorageKey], session);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.containsKey(legacySessionKey), isFalse);
  });

  test(
    'failed encrypted migration retains the plaintext recovery copy',
    () async {
      const session = '{"access_token":"session-secret"}';
      SharedPreferences.setMockInitialValues({legacySessionKey: session});
      final store = _MemorySecretStore()..failWrites = true;
      final storage = SecureSupabaseAuthStorage(
        legacySessionKey: legacySessionKey,
        secretStore: store,
      );

      await expectLater(storage.initialize(), throwsStateError);

      final preferences = await SharedPreferences.getInstance();
      expect(preferences.getString(legacySessionKey), session);
      expect(store.values, isEmpty);
    },
  );

  test('encrypted session wins and purges a stale plaintext copy', () async {
    const encryptedSession = '{"access_token":"encrypted"}';
    SharedPreferences.setMockInitialValues({
      legacySessionKey: '{"access_token":"stale"}',
    });
    final store = _MemorySecretStore({
      SecureSupabaseAuthStorage.sessionStorageKey: encryptedSession,
    });
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: legacySessionKey,
      secretStore: store,
    );

    await storage.initialize();

    expect(await storage.accessToken(), encryptedSession);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.containsKey(legacySessionKey), isFalse);
  });

  test('PKCE verifier writes only to encrypted storage', () async {
    const verifierKey = 'supabase.auth.token-code-verifier';
    final store = _MemorySecretStore();
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: legacySessionKey,
      secretStore: store,
    );

    await storage.setItem(key: verifierKey, value: 'verifier-secret');

    expect(await storage.getItem(key: verifierKey), 'verifier-secret');
    expect(store.values.values, contains('verifier-secret'));
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.containsKey(verifierKey), isFalse);

    await storage.removeItem(key: verifierKey);
    expect(await storage.getItem(key: verifierKey), isNull);
  });

  test('PKCE verifier migrates lazily from SharedPreferences', () async {
    const verifierKey = 'supabase.auth.token-code-verifier';
    SharedPreferences.setMockInitialValues({verifierKey: 'legacy-verifier'});
    final store = _MemorySecretStore();
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: legacySessionKey,
      secretStore: store,
    );

    expect(await storage.getItem(key: verifierKey), 'legacy-verifier');

    expect(store.values.values, contains('legacy-verifier'));
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.containsKey(verifierKey), isFalse);
  });

  test('sign-out clears encrypted and legacy session copies', () async {
    SharedPreferences.setMockInitialValues({
      legacySessionKey: '{"access_token":"legacy"}',
    });
    final store = _MemorySecretStore({
      SecureSupabaseAuthStorage.sessionStorageKey:
          '{"access_token":"encrypted"}',
    });
    final storage = SecureSupabaseAuthStorage(
      legacySessionKey: legacySessionKey,
      secretStore: store,
    );

    await storage.removePersistedSession();

    expect(await storage.hasAccessToken(), isFalse);
    final preferences = await SharedPreferences.getInstance();
    expect(preferences.containsKey(legacySessionKey), isFalse);
  });

  group('removal confirmation', () {
    const encrypted = '{"access_token":"encrypted"}';
    late _MemorySecretStore store;
    late SecureSupabaseAuthStorage storage;

    setUp(() async {
      store = _MemorySecretStore({
        SecureSupabaseAuthStorage.sessionStorageKey: encrypted,
      });
      storage = SecureSupabaseAuthStorage(
        legacySessionKey: legacySessionKey,
        secretStore: store,
      );
      await storage.initialize();
    });

    test('completes only after a queued removal settles', () async {
      store.heldDelete = Completer<void>();
      final removal = storage.removePersistedSession();
      var confirmed = false;
      final confirmation = storage.confirmPersistedSessionRemoved().then(
        (_) => confirmed = true,
      );
      await Future<void>.delayed(Duration.zero);
      expect(confirmed, isFalse);
      expect(store.values, isNotEmpty);

      store.heldDelete!.complete();
      await removal;
      await confirmation;
      expect(confirmed, isTrue);
      expect(store.values, isEmpty);
    });

    test('reports a session retained under a claimed callback', () async {
      final prepared = await storage.prepareCallbackIntent(
        AuthCallbackKind.google,
        expectedUserId: 'origin',
        expiresAt: DateTime.now().add(const Duration(hours: 1)),
      );
      await storage.setItem(
        key: SecureAuthCallbackIntentStorage.verifierStorageKey,
        value: 'fixture-verifier',
      );
      await storage.claimCallbackIntent(
        await storage.armCallbackIntent(prepared),
      );

      // The removal settles as a quarantined candidate, not a deletion.
      await storage.removePersistedSession();

      await expectLater(
        storage.confirmPersistedSessionRemoved(),
        throwsStateError,
      );
      expect(
        store.values[SecureSupabaseAuthStorage.sessionStorageKey],
        encrypted,
      );
    });

    test('reports a failed removal and a failed proof read', () async {
      final failureLogs = captureServiceFailureLogs();
      store.failDeletes = true;
      await expectLater(storage.removePersistedSession(), throwsStateError);
      await expectLater(
        storage.confirmPersistedSessionRemoved(),
        throwsStateError,
      );
      expectServiceFailureLog(
        failureLogs,
        event: 'storage.auth_persistence.degraded',
        source: 'secure_supabase_auth_storage',
      );

      store.failDeletes = false;
      await storage.removePersistedSession();
      store.failReads = true;
      await expectLater(
        storage.confirmPersistedSessionRemoved(),
        throwsStateError,
      );
      store.failReads = false;
      await storage.confirmPersistedSessionRemoved();
    });

    test('reports a surviving plaintext copy', () async {
      await storage.removePersistedSession();
      await storage.confirmPersistedSessionRemoved();
      final preferences = await SharedPreferences.getInstance();
      await preferences.setString(legacySessionKey, 'plaintext');

      await expectLater(
        storage.confirmPersistedSessionRemoved(),
        throwsStateError,
      );
    });
  });
}
