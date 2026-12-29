// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';
// ignore: depend_on_referenced_packages
import 'package:shared_preferences_platform_interface/shared_preferences_platform_interface.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';

const _canonicalKey = SecureSupabaseAuthStorage.sessionStorageKey;
const _candidateKey = SecureAuthCallbackIntentStorage.candidateStorageKey;
const _journalKey = SecureAuthCallbackIntentStorage.intentStorageKey;
const _verifierKey = SecureAuthCallbackIntentStorage.verifierStorageKey;
const _pendingKey = '$_candidateKey.save-pending.v1';
const _legacyKey = 'fixture-legacy-session';
const _encryptedVerifierKey =
    'unboundchat.supabase.auth.pkce.v1.c3VwYWJhc2UuYXV0aC50b2tlbi1jb2RlLXZlcmlmaWVy';
const _ownedVerifier = 'fixture-verifier/passwordRecovery';
const _origin = 'fixture-origin-session';
const _candidate = 'fixture-candidate-session';
const _newer = 'fixture-unrelated-newer-session';

final class _HeldSecretStore implements SupabaseAuthSecretStore {
  final values = <String, String>{_canonicalKey: _origin};
  void Function(String key)? beforeRead;
  Future<void> Function(String key, String value)? beforeWrite;
  Future<void> Function(String key)? beforeDelete;
  Future<void> Function(String key)? afterMutation;
  String? failedDelete;
  int mutationAttempts = 0;

  @override
  Future<String?> read(String key) async {
    beforeRead?.call(key);
    return values[key];
  }

  @override
  Future<void> write(String key, String value) async {
    mutationAttempts++;
    await beforeWrite?.call(key, value);
    values[key] = value;
    await afterMutation?.call(key);
  }

  @override
  Future<void> delete(String key) async {
    mutationAttempts++;
    await beforeDelete?.call(key);
    if (key == failedDelete) throw StateError('fixture delete unavailable');
    values.remove(key);
    await afterMutation?.call(key);
  }
}

final class _LegacyPreferences extends InMemorySharedPreferencesStore {
  _LegacyPreferences() : super.empty();

  Future<bool> Function(String key)? allowRemove;
  Future<void> Function(String key)? afterRemove;
  bool failReload = false;

  @override
  Future<Map<String, Object>> getAll() async {
    if (failReload) throw StateError('fixture preferences reload unavailable');
    return super.getAll();
  }

  @override
  Future<bool> remove(String key) async {
    if (await allowRemove?.call(key) == false) return false;
    final removed = await super.remove(key);
    await afterRemove?.call(key);
    return removed;
  }

  Future<void> seed(String key, String value) =>
      setValue('String', 'flutter.$key', value).then<void>((_) {});
}

_LegacyPreferences _platformPreferences() {
  final previous = SharedPreferencesStorePlatform.instance;
  final platform = _LegacyPreferences();
  SharedPreferencesStorePlatform.instance = platform;
  addTearDown(() => SharedPreferencesStorePlatform.instance = previous);
  return platform;
}

final class _Harness {
  _Harness() {
    storage = freshStorage();
  }
  final secrets = _HeldSecretStore();
  late final SecureSupabaseAuthStorage storage;
  DateTime now = DateTime.utc(2026, 10, 2);
  SecureSupabaseAuthStorage freshStorage() => SecureSupabaseAuthStorage(
    legacySessionKey: _legacyKey,
    secretStore: secrets,
    clock: () => now,
  );
  Future<AuthCallbackIntent> ready({
    AuthCallbackKind kind = AuthCallbackKind.google,
  }) async {
    final prepared = await storage.prepareCallbackIntent(
      kind,
      expectedUserId: 'origin',
      expiresAt: now.add(const Duration(hours: 1)),
    );
    await storage.setItem(
      key: _verifierKey,
      value: kind == AuthCallbackKind.passwordRecovery
          ? 'fixture-verifier/passwordRecovery'
          : 'fixture-verifier',
    );
    return storage.armCallbackIntent(prepared);
  }

  Future<AuthCallbackIntent> claimed() async =>
      storage.claimCallbackIntent(await ready());
}

Future<void> _turn() => Future<void>.delayed(Duration.zero);

String _sdkSession(String user, {int revision = 0, int refreshRevision = 0}) {
  String segment(Map<String, Object> json) =>
      base64Url.encode(utf8.encode(jsonEncode(json))).replaceAll('=', '');
  final access = [
    segment({'alg': 'HS256', 'typ': 'JWT'}),
    segment({'sub': user, 'exp': 4102444800}),
    'fixture-signature',
  ].join('.');
  final session = Session.fromJson({
    'access_token': access,
    'token_type': 'bearer',
    'expires_in': 3600,
    'refresh_token': 'fixture-refresh-$user-$refreshRevision',
    'user': {
      'id': user,
      'aud': 'authenticated',
      'user_metadata': {'revision': revision},
    },
  })!;
  return jsonEncode(session.toJson());
}

Future<AuthCallbackIntent> _recoveryReady(_Harness h, String session) async {
  final exchange = await h.storage.claimCallbackIntent(
    await h.ready(kind: AuthCallbackKind.passwordRecovery),
  );
  return h.storage.completeRecoveryIntent(
    exchange,
    userId: 'recovery',
    serializedSession: session,
    isCurrent: () => true,
  );
}

Future<AuthCallbackIntent> _beginSave(_Harness h, String session) async =>
    h.storage.beginRecoveryPasswordUpdate(
      await _recoveryReady(h, session),
      isCurrent: () => true,
    );

Map<String, dynamic> _readRecord(_Harness h, String key) =>
    jsonDecode(h.secrets.values[key]!) as Map<String, dynamic>;

String _digest(String raw) => sha256.convert(utf8.encode(raw)).toString();

void _expectRetired(_Harness h) {
  expect(h.secrets.values.containsKey(_journalKey), isFalse);
  expect(h.secrets.values.containsKey(_pendingKey), isFalse);
  expect(h.secrets.values.containsKey(_candidateKey), isFalse);
}

List<String> _captureLogs() {
  final logs = <String>[];
  AppLogger.instance.installSessionSink(logs.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return logs;
}

Iterable<String> _storageDiagnostics(Iterable<String> logs) =>
    logs.where((line) => line.contains('event=storage.auth_persistence.'));

Future<void> _expectStableBoot(
  _Harness h,
  String? expected,
  List<String> logs, {
  AuthCallbackPhase? phase,
}) async {
  final before = logs.length;
  final second = h.freshStorage();
  expect(await second.accessToken() == expected, isTrue);
  expect((await second.readCallbackIntent())?.phase, phase);
  expect(_storageDiagnostics(logs.skip(before)), isEmpty);
}

Future<SupabaseClient> _configuredSdk(_Harness h, String other) async {
  final transport = MockClient(
    (request) async => http.Response(
      request.url.path.endsWith('/logout') ? '{}' : other,
      200,
      request: request,
      headers: {'content-type': 'application/json'},
    ),
  );
  addTearDown(transport.close);
  final client = await initializeSecureSupabaseAuth(
    url: 'https://fixture.invalid',
    publishableKey: 'fixture-public-key',
    storage: h.storage,
    httpClient: transport,
  );
  addTearDown(() => Supabase.instance.dispose());
  await _turn();
  await h.storage.readCallbackIntent();
  return client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('malformed version two still migrates legacy before refusing', () async {
    final h = _Harness();
    SharedPreferences.setMockInitialValues({_legacyKey: _candidate});
    h.secrets.values
      ..remove(_canonicalKey)
      ..[_journalKey] = '{"version":2,"phase":"claimed"}'
      ..[_candidateKey] = _newer;
    await expectLater(
      h.storage.initialize(),
      throwsA(isA<AuthCallbackStorageUnavailable>()),
    );
    expect(h.secrets.values[_canonicalKey], _candidate);
    expect(h.secrets.values[_candidateKey], _newer);
    expect(
      (await SharedPreferences.getInstance()).containsKey(_legacyKey),
      isFalse,
    );
  });

  test('a valid reordered Save journal still replays pending', () async {
    final h = _Harness();
    final recovery = _sdkSession('recovery');
    final other = _sdkSession('other');
    await _beginSave(h, recovery);
    await h.storage.persistSession(other);
    final journal = _readRecord(h, _journalKey);
    h.secrets.values[_journalKey] = jsonEncode({
      for (final key in journal.keys.toList().reversed) key: journal[key],
    });

    final logs = _captureLogs();
    expect(await h.freshStorage().accessToken() == other, isTrue);
    _expectRetired(h);
    expect(_storageDiagnostics(logs), isEmpty);
    await _expectStableBoot(h, other, logs);
  });

  for (final (clear, matching) in [
    (false, true),
    (true, true),
    (false, false),
  ]) {
    test(
      'version two keeps raw quarantine (clear=$clear, matching=$matching)',
      () async {
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final other = _sdkSession('other');
        await _beginSave(h, recovery);
        final old = _readRecord(h, _journalKey)
          ..['version'] = 2
          ..remove('plannedSessionDigest');
        h.secrets.values[_journalKey] = jsonEncode(old);
        h.secrets.values[_candidateKey] = clear ? 'null' : other;
        if (!matching) h.secrets.values[_canonicalKey] = _newer;
        if (matching) {
          expect(await h.freshStorage().accessToken() == recovery, isTrue);
          _expectRetired(h);
        } else {
          await expectLater(
            h.freshStorage().initialize(),
            throwsA(isA<AuthCallbackStorageUnavailable>()),
          );
          expect(h.secrets.values[_candidateKey] == other, isTrue);
          expect(h.secrets.values[_canonicalKey] == _newer, isTrue);
        }
      },
    );
  }

  for (final throwing in [false, true]) {
    test(
      'configured sign-out joins retirement when legacy purge throws=$throwing',
      () async {
        final platform = _platformPreferences();
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final ready = await _recoveryReady(h, recovery);
        final client = await _configuredSdk(h, _sdkSession('other'));
        final claim = await h.storage.beginRecoveryPasswordUpdate(
          ready,
          isCurrent: () => true,
        );
        await h.storage.commitProvedCallbackSession(
          claim,
          serializedSession: recovery,
          isCurrent: () => true,
        );
        final committed = (await h.storage.readCallbackIntent())!;
        await platform.seed(_legacyKey, recovery);
        final entered = Completer<void>();
        final release = Completer<void>();
        platform.allowRemove = (key) async {
          if (key != 'flutter.$_legacyKey') return true;
          entered.complete();
          await release.future;
          if (throwing) throw StateError('fixture legacy purge unavailable');
          return false;
        };
        final retirement = expectLater(
          h.storage.retireCallbackIntent(committed),
          throwsStateError,
        );
        await entered.future;
        try {
          await client.auth.signOut();
          await _turn();
          expect(h.secrets.values.containsKey(_journalKey), isTrue);
        } finally {
          release.complete();
        }
        await retirement;
        await expectLater(
          h.storage.readCallbackIntent(),
          throwsA(isA<AuthCallbackStorageUnavailable>()),
        );
        expect(h.secrets.values[_canonicalKey] == recovery, isTrue);
        expect(
          (await platform.getAll()).containsKey('flutter.$_legacyKey'),
          isTrue,
        );
        expect(_readRecord(h, _pendingKey)['disposition'], 'clear');

        platform.allowRemove = null;
        final first = h.freshStorage();
        expect(await first.hasAccessToken(), isFalse);
        expect(await first.accessToken(), isNull);
        expect(
          (await platform.getAll()).containsKey('flutter.$_legacyKey'),
          isFalse,
        );
        _expectRetired(h);
        expect(await h.freshStorage().accessToken(), isNull);
      },
    );
  }

  test(
    'clear queued behind a successful retirement deletes legacy before canonical',
    () async {
      final platform = _platformPreferences();
      final h = _Harness();
      final recovery = _sdkSession('recovery');
      final ready = await _recoveryReady(h, recovery);
      final client = await _configuredSdk(h, _sdkSession('other'));
      final claim = await h.storage.beginRecoveryPasswordUpdate(
        ready,
        isCurrent: () => true,
      );
      await h.storage.commitProvedCallbackSession(
        claim,
        serializedSession: recovery,
        isCurrent: () => true,
      );
      final committed = (await h.storage.readCallbackIntent())!;
      await platform.seed(_legacyKey, recovery);
      final entered = Completer<void>();
      final release = Completer<void>();
      h.secrets.beforeDelete = (key) async {
        if (key == _journalKey) {
          expect(
            (await platform.getAll()).containsKey('flutter.$_legacyKey'),
            isFalse,
          );
          entered.complete();
          await release.future;
          await platform.seed(_legacyKey, recovery);
        }
        if (key == _canonicalKey) {
          expect(
            (await platform.getAll()).containsKey('flutter.$_legacyKey'),
            isFalse,
          );
        }
      };
      final retiring = h.storage.retireCallbackIntent(committed);
      await entered.future;
      try {
        await client.auth.signOut();
        await _turn();
      } finally {
        release.complete();
      }
      await retiring;
      expect(await h.storage.readCallbackIntent(), isNull);
      expect(await h.freshStorage().accessToken(), isNull);
      _expectRetired(h);
    },
  );

  test('a later sign-out clears canonical after Save retirement', () async {
    final platform = _platformPreferences();
    final h = _Harness();
    final recovery = _sdkSession('recovery');
    final claim = await _beginSave(h, recovery);
    await h.storage.commitProvedCallbackSession(
      claim,
      serializedSession: recovery,
      isCurrent: () => true,
    );
    await h.storage.retireCallbackIntent(
      (await h.storage.readCallbackIntent())!,
    );
    expect(
      (await platform.getAll()).containsKey('flutter.$_legacyKey'),
      isFalse,
    );

    platform.failReload = true;
    await h.storage.removePersistedSession();
    expect(h.secrets.values.containsKey(_canonicalKey), isFalse);
    platform.failReload = false;
    expect(await h.freshStorage().accessToken(), isNull);
    await _expectStableBoot(h, null, _captureLogs());
  });

  for (final (name, boundary) in [
    ('encrypted verifier', _encryptedVerifierKey),
    ('raw candidate', _candidateKey),
    ('journal', _journalKey),
  ]) {
    test('warm Save retirement restarts after deleting $name', () async {
      final h = _Harness();
      final logs = _captureLogs();
      final platform = _platformPreferences();
      final recovery = _sdkSession('recovery');
      final updated = _sdkSession('recovery', revision: 1);
      final claim = await _beginSave(h, recovery);
      await h.storage.commitProvedCallbackSession(
        claim,
        serializedSession: updated,
        isCurrent: () => true,
      );
      final committed = (await h.storage.readCallbackIntent())!;
      await h.storage.persistSession(recovery);
      await platform.seed(_legacyKey, recovery);
      await platform.seed(_verifierKey, _ownedVerifier);
      h.secrets.afterMutation = (key) async {
        if (key == boundary) {
          throw StateError('fixture retirement interruption');
        }
      };
      await expectLater(
        h.storage.retireCallbackIntent(committed),
        throwsStateError,
      );
      h.secrets.afterMutation = null;
      expect(await h.freshStorage().accessToken() == updated, isTrue);
      expect(
        (await platform.getAll()).containsKey('flutter.$_legacyKey'),
        isFalse,
      );
      _expectRetired(h);
      await _expectStableBoot(h, updated, logs);
    });
  }

  for (final (clear, echo) in [
    (false, false),
    (true, false),
    (false, true),
    (true, true),
  ]) {
    final disposition = clear ? 'sign-out' : 'replacement';
    test('configured SDK $disposition survives restart (echo=$echo)', () async {
      final h = _Harness();
      final recovery = _sdkSession('recovery');
      final updated = _sdkSession('recovery', revision: 1);
      final other = _sdkSession('other');
      final ready = await _recoveryReady(h, recovery);
      final client = await _configuredSdk(h, other);
      final claim = await h.storage.beginRecoveryPasswordUpdate(
        ready,
        isCurrent: () => true,
      );
      final persistenceOrder = <String>[];
      h.secrets.afterMutation = (key) async {
        if (key == _pendingKey) persistenceOrder.add('pending write');
        if (key == _candidateKey && h.secrets.values[key] == updated) {
          persistenceOrder.add('updated snapshot write');
        }
      };
      h.secrets.beforeRead = (key) {
        if (key == _pendingKey &&
            h.secrets.values.containsKey(key) &&
            h.secrets.values[_candidateKey] == updated) {
          persistenceOrder.add('commit pending read');
        }
      };
      Future<void> emitSupersession() async {
        if (clear) {
          await client.auth.signOut();
        } else {
          await client.auth.signInWithPassword(
            email: 'other@fixture.invalid',
            password: 'fixture-password',
          );
        }
      }

      await emitSupersession();
      if (echo) {
        final burst = [
          for (var revision = 2; revision < 7; revision++)
            client.auth.setInitialSession(
              _sdkSession('recovery', revision: revision),
            ),
        ];
        await client.auth.setInitialSession(updated);
        final commit = h.storage.commitProvedCallbackSession(
          claim,
          serializedSession: updated,
          isCurrent: () => true,
        );
        await expectLater(
          commit,
          throwsA(isA<AuthCallbackStorageUnavailable>()),
        );
        await Future.wait(burst);
      } else {
        await _turn();
      }
      expect(
        (await h.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
      expect(await h.storage.accessToken() == recovery, isTrue);
      if (echo) {
        expect(persistenceOrder, [
          'pending write',
          'updated snapshot write',
          'commit pending read',
        ]);
      }
      final restarted = h.freshStorage();
      expect(await restarted.accessToken() == (clear ? null : other), isTrue);
      expect(await restarted.readCallbackIntent(), isNull);
    });
  }

  for (final (name, committed, clear, subsequent, winner) in [
    ('fresh recovery sign-in during claim', false, false, [1], 1),
    ('fresh recovery sign-in after commit', true, false, [1], 1),
    ('fresh recovery sign-in after clear', false, true, [1], 1),
    ('Save update echo after replacement', false, false, [0], -1),
    ('latest of two fresh recovery sign-ins', false, false, [1, 2], 2),
    ('refresh of the fresh recovery sign-in', false, false, [1, 3], 3),
  ]) {
    test('$name determines the expected cold session', () async {
      final h = _Harness();
      final recovery = _sdkSession('recovery');
      final updated = _sdkSession('recovery', revision: 1);
      final other = _sdkSession('other');
      String fresh(int revision) => _sdkSession(
        'recovery',
        revision: revision == 3 ? 1 : revision,
        refreshRevision: revision,
      );
      final claim = await _beginSave(h, recovery);
      final logs = _captureLogs();
      if (committed) {
        await h.storage.commitProvedCallbackSession(
          claim,
          serializedSession: updated,
          isCurrent: () => true,
        );
      }
      if (clear) {
        await h.storage.removePersistedSession();
      } else {
        await h.storage.persistSession(other);
      }
      for (final revision in subsequent) {
        await h.storage.persistSession(
          revision == 0 ? updated : fresh(revision),
        );
      }

      final expected = winner == -1 ? other : fresh(winner);
      expect(await h.freshStorage().accessToken() == expected, isTrue);
      _expectRetired(h);
      expect(_storageDiagnostics(logs), isEmpty);
      await _expectStableBoot(h, expected, logs);
      for (final snapshot in [
        recovery,
        ...subsequent.where((r) => r > 0).map(fresh),
      ]) {
        final refresh = Session.fromJson(
          jsonDecode(snapshot) as Map<String, dynamic>,
        )!.refreshToken!;
        expect(logs.any((line) => line.contains(refresh)), isFalse);
      }
    });
  }

  test(
    'an unsuperseded recovery refresh stays quarantined before commit',
    () async {
      final h = _Harness();
      final recovery = _sdkSession('recovery');
      final updated = _sdkSession('recovery', revision: 1);
      final claim = await _beginSave(h, recovery);
      final logs = _captureLogs();
      await h.storage.persistSession(
        _sdkSession('recovery', refreshRevision: 1),
      );
      expect(h.secrets.values.containsKey(_pendingKey), isFalse);
      await h.storage.commitProvedCallbackSession(
        claim,
        serializedSession: updated,
        isCurrent: () => true,
      );
      expect(await h.freshStorage().accessToken() == updated, isTrue);
      _expectRetired(h);
      expect(_storageDiagnostics(logs), isEmpty);
      await _expectStableBoot(h, updated, logs);
    },
  );

  test(
    'a late exact startup snapshot leaves the replacement in storage',
    () async {
      final h = _Harness();
      final recovery = _sdkSession('recovery');
      final other = _sdkSession('other');
      await _beginSave(h, recovery);
      final logs = _captureLogs();
      await h.storage.persistSession(other);
      final pending = h.secrets.values[_pendingKey];
      await h.storage.persistSession(recovery);
      expect(h.secrets.values[_pendingKey] == pending, isTrue);
      expect(await h.freshStorage().accessToken() == other, isTrue);
      _expectRetired(h);
      expect(_storageDiagnostics(logs), isEmpty);
      await _expectStableBoot(h, other, logs);
    },
  );

  for (final (committed, clear, lands) in [
    for (final committed in [false, true])
      for (final clear in [false, true])
        for (final lands in [false, true]) (committed, clear, lands),
  ]) {
    test(
      'pending overwrite uses the last durable event (committed=$committed, clear=$clear, lands=$lands)',
      () async {
        final platform = _platformPreferences();
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final updated = _sdkSession('recovery', revision: 1);
        final other = _sdkSession('other');
        final claim = await _beginSave(h, recovery);
        if (committed) {
          await h.storage.commitProvedCallbackSession(
            claim,
            serializedSession: updated,
            isCurrent: () => true,
          );
        }
        if (clear) {
          await h.storage.persistSession(other);
        } else {
          await h.storage.removePersistedSession();
        }
        final pending = h.secrets.values[_pendingKey];
        await h.storage.persistSession(updated);
        await h.storage.persistSession('null');
        expect(h.secrets.values[_pendingKey] == pending, isTrue);
        if (lands) {
          h.secrets.afterMutation = (key) async {
            if (key == _pendingKey) throw StateError('fixture landed write');
          };
        } else {
          h.secrets.beforeWrite = (key, value) async {
            if (key == _pendingKey) {
              throw StateError('fixture interrupted write');
            }
          };
        }
        await expectLater(
          clear
              ? h.storage.removePersistedSession()
              : h.storage.persistSession(other),
          throwsStateError,
        );
        h.secrets
          ..beforeWrite = null
          ..afterMutation = null;
        await h.storage.persistSession(recovery);
        await expectLater(
          h.storage.readCallbackIntent(),
          throwsA(isA<AuthCallbackStorageUnavailable>()),
        );
        h.now = h.now.add(const Duration(hours: 2));
        final expected = clear == lands ? null : other;
        if (expected == null) await platform.seed(_legacyKey, recovery);
        final logs = _captureLogs();
        expect(await h.freshStorage().accessToken() == expected, isTrue);
        if (expected == null) {
          expect(h.secrets.values.containsKey(_canonicalKey), isFalse);
          expect(
            (await platform.getAll()).containsKey('flutter.$_legacyKey'),
            isFalse,
          );
        }
        _expectRetired(h);
        expect(_storageDiagnostics(logs), isEmpty);
        await _expectStableBoot(h, expected, logs);
      },
    );
  }

  for (final (stopKey, landed) in [
    for (final key in [_candidateKey, _pendingKey, _journalKey])
      for (final landed in [false, true]) (key, landed),
  ]) {
    test(
      'Save admission resumes from an interrupted cleanup or marker (${stopKey.split('.').last}, landed=$landed)',
      () async {
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final ready = await _recoveryReady(h, recovery);
        h.secrets.values[_pendingKey] = 'fixture-orphan';
        h.secrets.values[_candidateKey] = _newer;
        void interrupt(String key) {
          if (key == stopKey) {
            throw StateError('fixture admission interruption');
          }
        }

        if (landed) {
          h.secrets.afterMutation = (key) async => interrupt(key);
        } else {
          h.secrets.beforeDelete = (key) async => interrupt(key);
          h.secrets.beforeWrite = (key, value) async => interrupt(key);
        }
        await expectLater(
          h.storage.beginRecoveryPasswordUpdate(ready, isCurrent: () => true),
          throwsStateError,
        );
        h.secrets
          ..beforeDelete = null
          ..beforeWrite = null
          ..afterMutation = null;
        final logs = _captureLogs();
        final boot = h.freshStorage();
        expect(await boot.accessToken() == recovery, isTrue);
        final heldMarker = landed && stopKey == _journalKey;
        expect(
          (await boot.readCallbackIntent())?.phase,
          heldMarker ? null : AuthCallbackPhase.recoveryReady,
        );
        expect(h.secrets.values.containsKey(_candidateKey), isFalse);
        if (heldMarker) _expectRetired(h);
        expect(_storageDiagnostics(logs), isEmpty);
        await _expectStableBoot(
          h,
          recovery,
          logs,
          phase: heldMarker ? null : AuthCallbackPhase.recoveryReady,
        );
      },
    );
  }

  for (final (landed, clear) in [
    for (final landed in [false, true])
      for (final clear in [false, true]) (landed, clear),
  ]) {
    test(
      'first pending write interrupted (landed=$landed, clear=$clear)',
      () async {
        final platform = _platformPreferences();
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final other = _sdkSession('other');
        await _beginSave(h, recovery);
        await h.storage.persistSession(_sdkSession('recovery', revision: 1));
        void interrupt(String key) {
          if (key == _pendingKey) throw StateError('fixture pending write');
        }

        if (landed) {
          h.secrets.afterMutation = (key) async => interrupt(key);
        } else {
          h.secrets.beforeWrite = (key, value) async => interrupt(key);
        }
        await expectLater(
          clear
              ? h.storage.removePersistedSession()
              : h.storage.persistSession(other),
          throwsStateError,
        );
        h.secrets
          ..beforeWrite = null
          ..afterMutation = null;
        final expected = !landed ? recovery : (clear ? null : other);
        if (expected == null) await platform.seed(_legacyKey, recovery);
        final logs = _captureLogs();
        expect(await h.freshStorage().accessToken() == expected, isTrue);
        if (expected == null) {
          expect(h.secrets.values.containsKey(_canonicalKey), isFalse);
          expect(
            (await platform.getAll()).containsKey('flutter.$_legacyKey'),
            isFalse,
          );
        }
        _expectRetired(h);
        expect(_storageDiagnostics(logs), isEmpty);
        await _expectStableBoot(h, expected, logs);
      },
    );
  }

  for (final clear in [false, true]) {
    test(
      'cold replay resumes each durable cleanup prefix (clear=$clear)',
      () async {
        final h = _Harness();
        final logs = _captureLogs();
        final platform = _platformPreferences();
        final recovery = _sdkSession('recovery');
        final other = _sdkSession('other');
        await _beginSave(h, recovery);
        if (clear) {
          await h.storage.removePersistedSession();
        } else {
          await h.storage.persistSession(other);
        }
        await h.storage.persistSession(_newer);
        await platform.seed(_legacyKey, recovery);
        await platform.seed(_verifierKey, _ownedVerifier);
        final checkpoints =
            <String, (Map<String, String>, Map<String, Object>)>{};
        Future<void> checkpoint(String label) async {
          checkpoints[label] = (
            Map.of(h.secrets.values),
            await platform.getAll(),
          );
        }

        await checkpoint('before replay');
        platform.afterRemove = checkpoint;
        h.secrets.afterMutation = checkpoint;
        final expected = clear ? null : other;
        expect(await h.freshStorage().accessToken() == expected, isTrue);
        expect(checkpoints.keys, [
          'before replay',
          if (clear) 'flutter.$_legacyKey',
          _canonicalKey,
          if (!clear) 'flutter.$_legacyKey',
          'flutter.$_verifierKey',
          _encryptedVerifierKey,
          _candidateKey,
          _journalKey,
          _pendingKey,
        ]);
        platform.afterRemove = null;
        h.secrets.afterMutation = null;
        for (final (key, (secrets, legacy)) in checkpoints.entries.map(
          (e) => (e.key, e.value),
        )) {
          h.secrets.values
            ..clear()
            ..addAll(secrets);
          final current = await platform.getAll();
          for (final removed in current.keys) {
            await platform.remove(removed);
          }
          for (final entry in legacy.entries) {
            await platform.setValue('String', entry.key, entry.value);
          }
          final boot = h.freshStorage();
          expect(
            await boot.accessToken() == expected,
            isTrue,
            reason: 'cleanup prefix $key',
          );
          expect(await boot.hasAccessToken(), !clear);
          expect(
            (await platform.getAll()).containsKey('flutter.$_legacyKey'),
            isFalse,
          );
          _expectRetired(h);
          await _expectStableBoot(h, expected, logs);
        }
      },
    );
  }

  for (final committed in [false, true]) {
    test(
      'pending event refuses Save settlement without write debt (committed=$committed)',
      () async {
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final other = _sdkSession('other');
        final claim = await _beginSave(h, recovery);
        Future<void> commit() => h.storage.commitProvedCallbackSession(
          claim,
          serializedSession: recovery,
          isCurrent: () => true,
        );
        if (committed) await commit();
        final current = (await h.storage.readCallbackIntent())!;
        await h.storage.persistSession(other);
        final journal = h.secrets.values[_journalKey];
        final pending = h.secrets.values[_pendingKey];
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await expectLater(
          committed ? h.storage.retireCallbackIntent(current) : commit(),
          throwsA(isA<AuthCallbackStorageUnavailable>()),
        );
        expect(
          (await h.storage.readCallbackIntent())?.instance,
          claim.instance,
        );
        expect(h.secrets.values[_journalKey] == journal, isTrue);
        expect(h.secrets.values[_pendingKey] == pending, isTrue);
        expect(
          logs.where(
            (line) => line.contains('event=storage.auth_persistence.'),
          ),
          isEmpty,
        );
        expect(await h.freshStorage().accessToken() == other, isTrue);
      },
    );
  }

  test('pending storage write cannot settle earlier write debt', () async {
    final h = _Harness();
    final recovery = _sdkSession('recovery');
    final other = _sdkSession('other');
    await _beginSave(h, recovery);
    h.secrets.beforeWrite = (key, value) async {
      if (key == _candidateKey) {
        throw StateError('fixture raw write unavailable');
      }
    };
    await expectLater(h.storage.persistSession(_newer), throwsStateError);
    h.secrets.beforeWrite = null;
    await h.storage.persistSession(other);
    await expectLater(
      h.storage.readCallbackIntent(),
      throwsA(isA<AuthCallbackStorageUnavailable>()),
    );
    expect(await h.freshStorage().accessToken() == other, isTrue);
  });

  test(
    'orphan deletion degradation lets the later canonical session survive',
    () async {
      final h = _Harness();
      final recovery = _sdkSession('recovery');
      final other = _sdkSession('other');
      final later = _sdkSession('later');
      await _beginSave(h, recovery);
      await h.storage.persistSession(other);
      h.secrets.failedDelete = _pendingKey;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final first = h.freshStorage();
      expect(await first.accessToken() == other, isTrue);
      expect(await first.readCallbackIntent(), isNull);
      expect(
        logs.singleWhere(
          (line) => line.contains('event=storage.auth_persistence.degraded'),
        ),
        contains('name=discard_orphaned_save_pending'),
      );
      await first.persistSession(later);
      h.secrets.failedDelete = null;
      expect(await h.freshStorage().accessToken() == later, isTrue);
      _expectRetired(h);
    },
  );

  for (final clear in [false, true]) {
    test(
      'interrupted escape resumes signed out (pending clear=$clear)',
      () async {
        final platform = _platformPreferences();
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        await _beginSave(h, recovery);
        if (clear) {
          await h.storage.removePersistedSession();
        } else {
          await h.storage.persistSession(_sdkSession('other'));
        }
        final foreign = _sdkSession('unrelated');
        h.secrets.values[_canonicalKey] = foreign;
        await platform.seed(_legacyKey, recovery);
        final logs = _captureLogs();
        h.secrets.afterMutation = (key) async {
          if (key == _canonicalKey) {
            throw StateError('fixture interruption after canonical delete');
          }
        };
        await expectLater(h.freshStorage().accessToken(), throwsStateError);
        expect(h.secrets.values.containsKey(_canonicalKey), isFalse);
        expect(
          (await platform.getAll()).containsKey('flutter.$_legacyKey'),
          isFalse,
        );
        expect(_storageDiagnostics(logs), isEmpty);

        h.secrets.afterMutation = null;
        expect(await h.freshStorage().accessToken(), isNull);
        expect(
          _storageDiagnostics(logs).single,
          contains('reason=unprovable_save'),
        );
        _expectRetired(h);
        await _expectStableBoot(h, null, logs);
      },
    );
  }

  test('escape resumes after the original journal is retired', () async {
    final h = _Harness();
    await _beginSave(h, _sdkSession('recovery'));
    await h.storage.removePersistedSession();
    h.secrets.values[_canonicalKey] = _sdkSession('unrelated');
    final logs = _captureLogs();
    h.secrets.afterMutation = (key) async {
      if (!h.secrets.values.containsKey(_journalKey)) {
        throw StateError('fixture interruption with journal retired');
      }
    };
    await expectLater(h.freshStorage().accessToken(), throwsStateError);
    expect(h.secrets.values.containsKey(_journalKey), isFalse);
    expect(h.secrets.values.containsKey(_canonicalKey), isFalse);
    expect(_storageDiagnostics(logs), isEmpty);

    h.secrets.afterMutation = null;
    expect(await h.freshStorage().accessToken(), isNull);
    expect(
      _storageDiagnostics(logs).single,
      contains('reason=unprovable_save'),
    );
    _expectRetired(h);
    await _expectStableBoot(h, null, logs);
  });

  test('escape reports one terminal if pending deletion fails', () async {
    final h = _Harness();
    final recovery = _sdkSession('recovery');
    await _beginSave(h, recovery);
    await h.storage.persistSession(_sdkSession('other'));
    h.secrets.values[_canonicalKey] = _sdkSession('unrelated');
    h.secrets.failedDelete = _pendingKey;
    final logs = _captureLogs();
    expect(await h.freshStorage().accessToken(), isNull);
    expect(
      _storageDiagnostics(logs).single,
      contains('reason=unprovable_save'),
    );
    expect(h.secrets.values.containsKey(_journalKey), isFalse);
    expect(h.secrets.values.containsKey(_pendingKey), isTrue);
    h.secrets.failedDelete = null;
    await _expectStableBoot(h, null, logs);
    _expectRetired(h);
  });

  test(
    'persistent replay I/O keeps the original failure and pending clear',
    () async {
      final h = _Harness();
      final platform = _platformPreferences();
      final recovery = _sdkSession('recovery');
      await _beginSave(h, recovery);
      await h.storage.removePersistedSession();
      await platform.seed(_legacyKey, recovery);
      final firstFailure = StateError('fixture first purge failure');
      var attempts = 0;
      platform.allowRemove = (key) async {
        if (++attempts == 1) throw firstFailure;
        return false;
      };
      await expectLater(
        h.freshStorage().accessToken(),
        throwsA(same(firstFailure)),
      );
      expect(attempts, 3);
      expect(h.secrets.values[_canonicalKey] == recovery, isTrue);
      expect(h.secrets.values.containsKey(_journalKey), isTrue);
      expect(h.secrets.values.containsKey(_pendingKey), isTrue);
      platform.allowRemove = null;
      expect(await h.freshStorage().accessToken(), isNull);
      _expectRetired(h);
    },
  );

  for (final failingKey in [
    _pendingKey,
    _canonicalKey,
    _encryptedVerifierKey,
    _candidateKey,
    _journalKey,
  ]) {
    test(
      'cold replay re-reads landed effects after transient I/O (${failingKey.split('.').last})',
      () async {
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final other = _sdkSession('other');
        await _beginSave(h, recovery);
        await h.storage.persistSession(other);
        var failed = false;
        h.secrets.afterMutation = (key) async {
          if (key == failingKey && !failed) {
            failed = true;
            throw StateError('fixture post-mutation I/O failure');
          }
        };
        final boot = h.freshStorage();
        expect(await boot.accessToken() == other, isTrue);
        expect(failed, isTrue);
        _expectRetired(h);
      },
    );
  }

  for (final (boundary, laterClear) in [
    ('plan', null),
    ('plan', false),
    ('canonical', null),
    ('canonical', false),
    ('canonical', true),
    ('legacy', null),
    ('committed', null),
  ]) {
    test(
      'Save promotion restart at $boundary (later clear=$laterClear)',
      () async {
        final platform = _platformPreferences();
        final h = _Harness();
        final recovery = _sdkSession('recovery');
        final updated = _sdkSession('recovery', revision: 1);
        final other = _sdkSession('other');
        final claim = await _beginSave(h, recovery);
        await platform.seed(_legacyKey, recovery);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        h.secrets.afterMutation = (key) async {
          if ((key == _canonicalKey && boundary == 'canonical') ||
              (key == _journalKey &&
                  _readRecord(h, _journalKey)['phase'] ==
                      (boundary == 'plan' ? 'claimed' : boundary))) {
            throw StateError('fixture promotion interruption');
          }
        };
        platform.afterRemove = (key) async {
          if (key == 'flutter.$_legacyKey' && boundary == 'legacy') {
            throw StateError('fixture interruption after legacy purge');
          }
        };
        await expectLater(
          h.storage.commitProvedCallbackSession(
            claim,
            serializedSession: updated,
            isCurrent: () => true,
          ),
          throwsStateError,
        );
        h.secrets.afterMutation = null;
        platform.afterRemove = null;
        if (laterClear == true) {
          await h.storage.removePersistedSession();
        } else if (laterClear == false) {
          await h.storage.persistSession(other);
        }
        logs.clear();
        final expected = switch (laterClear) {
          true => null,
          false => other,
          null => boundary == 'plan' ? recovery : updated,
        };
        expect(await h.freshStorage().accessToken() == expected, isTrue);
        expect(
          (await platform.getAll()).containsKey('flutter.$_legacyKey'),
          isFalse,
        );
        _expectRetired(h);
        final rolledForward =
            laterClear == null &&
            (boundary == 'canonical' || boundary == 'legacy');
        expect(
          logs.where((line) => line.contains('name=reconcile_recovery_save')),
          hasLength(rolledForward ? 1 : 0),
        );
        if (rolledForward) {
          expect(
            logs.singleWhere(
              (line) => line.contains('name=reconcile_recovery_save'),
            ),
            contains('reason=interrupted_promotion'),
          );
        }
        logs.clear();
        expect(await h.freshStorage().accessToken() == expected, isTrue);
        expect(
          logs.where((line) => line.contains('name=reconcile_recovery_save')),
          isEmpty,
        );
      },
    );
  }

  for (final fault in [
    'malformed journal',
    'journal version',
    'journal schema',
    'journal overflowing unknown field',
    'journal duplicate',
    'journal kind',
    'journal phase',
    'pending JSON',
    'pending overflowing unknown field',
    'pending size',
    'pending version',
    'pending duplicate',
    'pending checksum',
    'pending instance',
    'pending tag',
    'pending payload',
    'same-user replacement',
    'malformed replacement',
    'unexplained canonical',
    'missing canonical',
    'prior canonical under committed update',
    'foreign encrypted verifier',
    'foreign legacy verifier',
  ]) {
    test(
      'cold Save escape clears both sessions and retires evidence for $fault',
      () async {
        final h = _Harness();
        final platform = _platformPreferences();
        final recovery = _sdkSession('recovery');
        final claim = await _beginSave(h, recovery);
        if (fault == 'prior canonical under committed update') {
          await h.storage.commitProvedCallbackSession(
            claim,
            serializedSession: _sdkSession('recovery', revision: 1),
            isCurrent: () => true,
          );
          h.secrets.values[_canonicalKey] = recovery;
        }
        await h.storage.persistSession(_sdkSession('other'));
        await h.storage.persistSession(_newer);
        await platform.seed(_legacyKey, recovery);
        const unrelated = 'unrelated-key';
        const foreign = 'fixture-foreign-verifier';
        h.secrets.values[unrelated] = 'unrelated-value';
        await platform.seed(unrelated, 'unrelated-value');
        final journal = _readRecord(h, _journalKey);
        final pending = _readRecord(h, _pendingKey)..remove('digest');
        switch (fault) {
          case 'journal version':
            journal['version'] = 7;
          case 'journal schema':
            journal.remove('plannedSessionDigest');
          case 'journal kind':
            journal['kind'] = 'google';
          case 'journal phase':
            journal['phase'] = 'ready';
          case 'pending version':
            pending['version'] = 2;
          case 'pending instance':
            pending['saveInstance'] = 'x' * 43;
          case 'pending tag':
            pending['disposition'] = 'refresh';
          case 'pending payload':
            pending['disposition'] = 'clear';
          case 'same-user replacement':
            pending['session'] = recovery;
          case 'malformed replacement':
            pending['session'] = _newer;
          case 'unexplained canonical':
            h.secrets.values[_canonicalKey] = _sdkSession('unrelated');
          case 'missing canonical':
            h.secrets.values.remove(_canonicalKey);
          case 'foreign encrypted verifier':
            h.secrets.values[_encryptedVerifierKey] = foreign;
          case 'foreign legacy verifier':
            await platform.seed(_verifierKey, foreign);
        }
        h.secrets.values[_journalKey] = switch (fault) {
          'malformed journal' => '{',
          'journal overflowing unknown field' => jsonEncode(
            journal..remove('plannedSessionDigest'),
          ).replaceFirst(RegExp(r'}$'), ',"unknown":1e9999}'),
          'journal duplicate' =>
            '{"version":3,${jsonEncode(journal).substring(1)}',
          _ => jsonEncode(journal),
        };
        final digest = _digest(jsonEncode(pending));
        h.secrets.values[_pendingKey] = switch (fault) {
          'pending JSON' => '{',
          'pending overflowing unknown field' => jsonEncode(
            pending,
          ).replaceFirst(RegExp(r'}$'), ',"unknown":1e9999}'),
          'pending size' => 'x' * (192 * 1024 + 1),
          'pending duplicate' =>
            '{"version":1,${jsonEncode({...pending, 'digest': digest}).substring(1)}',
          'pending checksum' => jsonEncode({...pending, 'digest': '0' * 64}),
          _ => jsonEncode({...pending, 'digest': digest}),
        };

        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final first = h.freshStorage();
        expect(await first.hasAccessToken(), isFalse);
        expect(await first.accessToken(), isNull);
        expect(h.secrets.values.containsKey(_canonicalKey), isFalse);
        final legacy = await platform.getAll();
        expect(legacy.containsKey('flutter.$_legacyKey'), isFalse);
        expect(legacy['flutter.$unrelated'], 'unrelated-value');
        expect(h.secrets.values[unrelated], 'unrelated-value');
        if (fault == 'foreign encrypted verifier') {
          expect(h.secrets.values[_encryptedVerifierKey] == foreign, isTrue);
        }
        if (fault == 'foreign legacy verifier') {
          expect(legacy['flutter.$_verifierKey'] == foreign, isTrue);
        }
        _expectRetired(h);
        final terminal = logs.singleWhere(
          (line) => line.contains('event=storage.auth_persistence.degraded'),
        );
        expect(terminal, contains('name=reconcile_recovery_save'));
        expect(terminal, contains('reason=unprovable_save'));
        expect(terminal, isNot(contains('fixture-')));
        logs.clear();
        expect(await h.freshStorage().accessToken(), isNull);
        expect(
          logs.where(
            (line) => line.contains('event=storage.auth_persistence.'),
          ),
          isEmpty,
        );
        expect(
          (await _beginSave(h, recovery)).phase,
          AuthCallbackPhase.claimed,
        );
      },
    );
  }

  test(
    'transient journal read failure allows a healthy same-process retry',
    () async {
      final h = _Harness();
      await h.storage.initialize();
      final mutationsAfterInitialization = h.secrets.mutationAttempts;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final failure = StateError('fixture journal read unavailable');
      h.secrets.beforeRead = (key) {
        if (key == _journalKey) {
          h.secrets.beforeRead = null;
          throw failure;
        }
      };

      await expectLater(h.storage.readCallbackIntent(), throwsA(same(failure)));
      final retry = await h.storage.readCallbackIntent().then<Object?>(
        (intent) => intent,
        onError: (Object error, StackTrace _) => error,
      );
      expect(retry, isNull);
      expect(h.secrets.mutationAttempts, mutationsAfterInitialization);
      expect(
        logs.join('\n'),
        isNot(contains('event=storage.auth_persistence.')),
      );
    },
  );

  test(
    'journal read retains persistence debt from failed initialization',
    () async {
      final h = _Harness();
      h.secrets.values[_candidateKey] = _candidate;
      h.secrets.failedDelete = _candidateKey;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      await expectLater(h.storage.readCallbackIntent(), throwsStateError);
      expect(
        logs.join('\n'),
        contains('event=storage.auth_persistence.degraded'),
      );
      expect(h.secrets.values[_candidateKey], _candidate);

      h.secrets.failedDelete = null;
      await h.storage.initialize();
      expect(h.secrets.values[_candidateKey], isNull);
      await expectLater(
        h.storage.readCallbackIntent(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await h.storage.persistSession(_newer);
      expect(await h.storage.readCallbackIntent(), isNull);
    },
  );

  for (final remove in [false, true]) {
    test(
      'SDK ${remove ? "remove" : "persist"} reserves ordering before pending initialization',
      () async {
        final h = _Harness();
        final claimed = await h.storage.claimCallbackIntent(
          await h.ready(kind: AuthCallbackKind.passwordRecovery),
        );
        await h.storage.completeRecoveryIntent(
          claimed,
          userId: 'origin',
          serializedSession: _origin,
          isCurrent: () => true,
        );
        final entered = Completer<void>();
        final release = Completer<void>();
        final restored = SecureSupabaseAuthStorage(
          legacySessionKey: 'fixture-legacy-session',
          secretStore: h.secrets,
          clock: () => h.now,
          legacyPreferences: () async {
            entered.complete();
            await release.future;
            return SharedPreferences.getInstance();
          },
        );
        final mutating = remove
            ? restored.removePersistedSession()
            : restored.persistSession(_newer);
        await entered.future;
        final reading = restored.readCallbackIntent();
        release.complete();
        await mutating;
        expect(await reading, isNull);
        expect(await restored.accessToken(), remove ? null : _newer);
      },
    );
  }

  test(
    'SDK candidate and local sign-out are quarantined until app proof',
    () async {
      final h = _Harness();
      await h.claimed();
      await h.storage.persistSession(_candidate);
      expect(await h.storage.accessToken(), _origin);
      expect(h.secrets.values[_candidateKey], _candidate);
      await h.storage.removePersistedSession();
      expect(await h.storage.accessToken(), _origin);
      expect(h.secrets.values[_candidateKey], 'null');
      expect(
        (await h.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.claimed,
      );
    },
  );

  test(
    'claimed crash discards candidate without rewriting last proved session',
    () async {
      final h = _Harness();
      await h.claimed();
      await h.storage.persistSession(_candidate);
      final restarted = h.freshStorage();
      await restarted.initialize();
      expect(await restarted.accessToken(), _origin);
      expect(await restarted.readCallbackIntent(), isNull);
      expect(h.secrets.values.containsKey(_candidateKey), isFalse);
      expect(await restarted.getItem(key: _verifierKey), isNull);
    },
  );

  test(
    'startup never overwrites a newer canonical session with old origin',
    () async {
      final h = _Harness();
      await h.claimed();
      // Represents another already-proved canonical write before process death.
      h.secrets.values[_canonicalKey] = _newer;
      h.secrets.values[_candidateKey] = _candidate;
      final restarted = h.freshStorage();
      await expectLater(
        restarted.initialize(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _newer);
      expect(h.secrets.values.containsKey(_journalKey), isTrue);
      expect(h.secrets.values[_candidateKey], _candidate);
    },
  );

  test(
    'proved commit survives a crash before Google journal retirement',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      await h.storage.persistSession(_candidate);
      await h.storage.commitProvedCallbackSession(
        intent,
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      expect(
        (await h.storage.readCallbackIntent())?.phase,
        AuthCallbackPhase.committed,
      );
      final restarted = h.freshStorage();
      expect(await restarted.accessToken(), _candidate);
      expect(await restarted.readCallbackIntent(), isNull);
    },
  );

  test(
    'expired recovery retires authority and preserves proved canonical',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      await h.storage.completeRecoveryIntent(
        claimed,
        userId: 'candidate',
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      h.now = h.now.add(const Duration(hours: 2));
      final restarted = h.freshStorage();
      expect(await restarted.accessToken(), _candidate);
      expect(await restarted.readCallbackIntent(), isNull);
    },
  );

  test(
    'ready recovery keeps its originating verifier on a cold restart',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final restarted = h.freshStorage();
      expect((await restarted.readCallbackIntent())?.instance, ready.instance);
      expect(
        await restarted.getItem(key: _verifierKey),
        'fixture-verifier/passwordRecovery',
      );
      expect(await restarted.accessToken(), _origin);
    },
  );

  test(
    'held SDK candidate write joins before explicit proved canonical write',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      final entered = Completer<void>();
      final release = Completer<void>();
      h.secrets.beforeWrite = (key, value) async {
        if (key == _candidateKey) {
          entered.complete();
          await release.future;
        }
      };
      final sdkWrite = h.storage.persistSession(_candidate);
      await entered.future;
      var committed = false;
      final commit = h.storage
          .commitProvedCallbackSession(
            intent,
            serializedSession: _candidate,
            isCurrent: () => true,
          )
          .then((_) {
            committed = true;
          });
      await _turn();
      expect(committed, isFalse);
      expect(h.secrets.values[_canonicalKey], _origin);
      release.complete();
      await sdkWrite;
      await commit;
      expect(h.secrets.values[_canonicalKey], _candidate);
    },
  );

  test(
    'canceled held commit joins before exact owned rollback restores origin',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      final entered = Completer<void>();
      final release = Completer<void>();
      var current = true;
      h.secrets.beforeWrite = (key, value) async {
        if (key == _canonicalKey && value == _candidate) {
          entered.complete();
          await release.future;
        }
      };
      final commit = h.storage.commitProvedCallbackSession(
        intent,
        serializedSession: _candidate,
        isCurrent: () => current,
      );
      final refused = expectLater(
        commit,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await entered.future;
      current = false;
      var rolledBack = false;
      final rollback = h.storage
          .discardCallbackCandidate(
            intent,
            expectedProvedCandidate: _candidate,
            isCurrent: () => true,
          )
          .then((_) {
            rolledBack = true;
          });
      await _turn();
      expect(rolledBack, isFalse);
      expect(h.secrets.values[_canonicalKey], _origin);
      release.complete();
      await refused;
      await rollback;
      expect(await h.storage.accessToken(), _origin);
      await h.storage.retireCallbackIntent(intent);
      expect(await h.storage.readCallbackIntent(), isNull);
    },
  );

  test(
    'foreign canonical cannot be committed or restored by older callback',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      h.secrets.values[_canonicalKey] = _newer;
      await expectLater(
        h.storage.commitProvedCallbackSession(
          intent,
          serializedSession: _candidate,
          isCurrent: () => true,
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await expectLater(
        h.storage.discardCallbackCandidate(
          intent,
          expectedProvedCandidate: _candidate,
          isCurrent: () => true,
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _newer);
      await expectLater(
        h.storage.readCallbackIntent(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(
        (jsonDecode(h.secrets.values[_journalKey]!) as Map)['instance'],
        intent.instance,
      );
    },
  );

  test(
    'origin refresh during held claim refuses dispatch and survives restart',
    () async {
      final h = _Harness();
      final ready = await h.ready();
      final entered = Completer<void>();
      final release = Completer<void>();
      h.secrets.beforeWrite = (key, value) async {
        if (key == _journalKey &&
            (jsonDecode(value) as Map)['phase'] == 'claimed') {
          entered.complete();
          await release.future;
        }
      };
      final claim = h.storage.claimCallbackIntent(ready);
      final refused = expectLater(
        claim,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await entered.future;
      await h.storage.persistSession(_newer);
      expect(h.secrets.values[_canonicalKey], _newer);
      release.complete();
      await refused;
      await expectLater(
        h.freshStorage().initialize(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _newer);
    },
  );

  test(
    'quarantine write success does not erase earlier persistence failure debt',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      h.secrets.beforeWrite = (key, value) async {
        if (key == _candidateKey) {
          throw StateError('fixture candidate write failed');
        }
      };
      await expectLater(h.storage.persistSession(_candidate), throwsStateError);
      h.secrets.beforeWrite = null;
      await h.storage.persistSession(_candidate);
      await expectLater(
        h.storage.retireCallbackIntent(intent),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _origin);
      // An actual successful proved canonical write can settle this debt.
      await h.storage.commitProvedCallbackSession(
        intent,
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      await h.storage.retireCallbackIntent(intent);
      expect(await h.storage.accessToken(), _candidate);
    },
  );

  test(
    'failed normal write returns its error but next actual write can recover',
    () async {
      final h = _Harness();
      h.secrets.beforeWrite = (key, value) async {
        if (key == _canonicalKey) {
          throw StateError('fixture canonical write failed');
        }
      };
      await expectLater(h.storage.persistSession(_candidate), throwsStateError);
      h.secrets.beforeWrite = null;
      await expectLater(
        h.ready(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await h.storage.persistSession(_newer);
      final ready = await h.ready();
      expect(ready.previousSession, _newer);
    },
  );

  test(
    'candidate storage enforces bounded session bytes without canonical effects',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      await expectLater(
        h.storage.persistSession('x' * (64 * 1024 + 1)),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await expectLater(
        h.storage.commitProvedCallbackSession(
          intent,
          serializedSession: 'x' * (64 * 1024 + 1),
          isCurrent: () => true,
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _origin);
      expect(h.secrets.values.containsKey(_candidateKey), isFalse);
    },
  );

  test(
    'failed startup candidate cleanup refuses adoption and retains journal',
    () async {
      final h = _Harness();
      await h.claimed();
      await h.storage.persistSession(_candidate);
      h.secrets.failedDelete = _candidateKey;
      await expectLater(h.freshStorage().initialize(), throwsStateError);
      expect(h.secrets.values[_canonicalKey], _origin);
      expect(h.secrets.values.containsKey(_journalKey), isTrue);
      expect(h.secrets.values[_candidateKey], _candidate);
    },
  );
  test(
    'crash after canceled held canonical write refuses unmarked promotion',
    () async {
      final h = _Harness();
      final intent = await h.claimed();
      final entered = Completer<void>();
      final release = Completer<void>();
      var current = true;
      h.secrets.beforeWrite = (key, value) async {
        if (key == _canonicalKey && value == _candidate) {
          entered.complete();
          await release.future;
        }
      };
      final commit = h.storage.commitProvedCallbackSession(
        intent,
        serializedSession: _candidate,
        isCurrent: () => current,
      );
      final refused = expectLater(
        commit,
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await entered.future;
      current = false;
      release.complete();
      await refused;
      // Simulate process death before any service rollback or journal retirement.
      await expectLater(
        h.freshStorage().initialize(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _candidate);
      expect(
        (jsonDecode(h.secrets.values[_journalKey]!) as Map)['phase'],
        'claimed',
      );
    },
  );

  test(
    'committed recovery intermediate retains account but grants no reset form',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      await h.storage.commitProvedCallbackSession(
        claimed,
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      final restarted = h.freshStorage();
      expect(await restarted.accessToken(), _candidate);
      expect(await restarted.readCallbackIntent(), isNull);
      expect(await restarted.getItem(key: _verifierKey), isNull);
      await restarted.prepareCallbackIntent(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: 'candidate',
        expiresAt: h.now.add(const Duration(hours: 1)),
      );
    },
  );

  test(
    'recovery refresh and A to B to A cannot regain durable form authority',
    () async {
      for (final signOut in [false, true]) {
        final h = _Harness();
        final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
        final claimed = await h.storage.claimCallbackIntent(ready);
        await h.storage.completeRecoveryIntent(
          claimed,
          userId: 'candidate',
          serializedSession: _candidate,
          isCurrent: () => true,
        );
        if (signOut) {
          await h.storage.removePersistedSession();
        } else {
          await h.storage.persistSession(_newer);
        }
        await h.storage.persistSession(_candidate);
        final restarted = h.freshStorage();
        expect(await restarted.accessToken(), _candidate);
        expect(await restarted.readCallbackIntent(), isNull);
      }
    },
  );

  test(
    'exact SDK initial-session replay preserves durably proved recovery',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      await h.storage.completeRecoveryIntent(
        claimed,
        userId: 'candidate',
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      final restarted = h.freshStorage();
      await restarted.persistSession(_candidate);
      expect(
        (await restarted.readCallbackIntent())?.phase,
        AuthCallbackPhase.recoveryReady,
      );
    },
  );

  test(
    'password PUT quarantine snapshots proved recovery and preserves it on crash',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      final recovery = await h.storage.completeRecoveryIntent(
        claimed,
        userId: 'candidate',
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      final update = await h.storage.beginRecoveryPasswordUpdate(
        recovery,
        isCurrent: () => true,
      );
      expect(update.phase, AuthCallbackPhase.claimed);
      expect(update.previousSession, _candidate);
      await h.storage.persistSession(_newer);
      final restarted = h.freshStorage();
      expect(await restarted.accessToken(), _candidate);
      expect(await restarted.readCallbackIntent(), isNull);
    },
  );

  test(
    'escape-heavy session is refused before an unreadable journal is written',
    () async {
      final h = _Harness();
      h.secrets.values[_canonicalKey] = String.fromCharCode(92) * 50000;
      final canonical = h.secrets.values[_canonicalKey];
      await expectLater(
        h.ready(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], canonical);
      expect(h.secrets.values.containsKey(_journalKey), isFalse);
    },
  );

  test(
    'cold cleanup refuses a mismatched foreign verifier without deleting it',
    () async {
      final h = _Harness();
      await h.claimed();
      await h.storage.setItem(
        key: _verifierKey,
        value: 'fixture-foreign-verifier',
      );
      await expectLater(
        h.freshStorage().initialize(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values.values, contains('fixture-foreign-verifier'));
      expect(h.secrets.values.containsKey(_journalKey), isTrue);
      expect(h.secrets.values[_canonicalKey], _origin);
    },
  );

  test(
    'journal read joins the actual held SDK write before returning proof',
    () async {
      final h = _Harness();
      final claimed = await h.claimed();
      final entered = Completer<void>();
      final release = Completer<void>();
      h.secrets.beforeWrite = (key, value) async {
        if (key == _candidateKey) {
          entered.complete();
          await release.future;
        }
      };
      final writing = h.storage.persistSession(_candidate);
      await entered.future;
      var readCompleted = false;
      final reading = h.storage.readCallbackIntent().then((intent) {
        readCompleted = true;
        return intent;
      });
      await _turn();
      expect(readCompleted, isFalse);
      release.complete();
      await writing;
      expect((await reading)?.instance, claimed.instance);
      expect(h.secrets.values[_candidateKey], _candidate);
      expect(h.secrets.values[_canonicalKey], _origin);
    },
  );

  test(
    'auth event retires only the exact proved ready form and preserves account',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      await h.storage.completeRecoveryIntent(
        claimed,
        userId: 'candidate',
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      expect(
        await h.storage.retireRecoveryReadyAfterAuthEvent(),
        ready.instance,
      );
      expect(await h.storage.readCallbackIntent(), isNull);
      expect(await h.storage.accessToken(), _candidate);
      expect(await h.storage.getItem(key: _verifierKey), isNull);
      expect(await h.storage.retireRecoveryReadyAfterAuthEvent(), isNull);
    },
  );

  test(
    'exchange signed-in event cannot erase its claim or later proved form',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      final eventRetirement = h.storage.retireRecoveryReadyAfterAuthEvent();
      final promotion = h.storage.completeRecoveryIntent(
        claimed,
        userId: 'candidate',
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      expect(await eventRetirement, isNull);
      await promotion;
      final published = await h.storage.readCallbackIntent();
      expect(published?.instance, ready.instance);
      expect(published?.phase, AuthCallbackPhase.recoveryReady);
      expect(await h.storage.accessToken(), _candidate);
    },
  );

  test(
    'auth-event cleanup refuses an unrelated verifier without erasing proof',
    () async {
      final h = _Harness();
      final ready = await h.ready(kind: AuthCallbackKind.passwordRecovery);
      final claimed = await h.storage.claimCallbackIntent(ready);
      await h.storage.completeRecoveryIntent(
        claimed,
        userId: 'candidate',
        serializedSession: _candidate,
        isCurrent: () => true,
      );
      final journal = h.secrets.values[_journalKey];
      await h.storage.setItem(
        key: _verifierKey,
        value: 'fixture-foreign-verifier',
      );
      await expectLater(
        h.storage.retireRecoveryReadyAfterAuthEvent(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_journalKey], journal);
      expect(h.secrets.values[_canonicalKey], _candidate);
      expect(
        await h.storage.getItem(key: _verifierKey),
        'fixture-foreign-verifier',
      );
    },
  );

  test(
    'auth-event journal read failure leaves no debt once reads recover',
    () async {
      final h = _Harness();
      await h.storage.initialize();
      final mutationsBefore = h.secrets.mutationAttempts;
      final logs = _captureLogs();
      final failure = StateError('fixture journal read unavailable');
      h.secrets.beforeRead = (key) {
        if (key == _journalKey) {
          h.secrets.beforeRead = null;
          throw failure;
        }
      };

      await expectLater(
        h.storage.retireRecoveryReadyAfterAuthEvent(),
        throwsA(same(failure)),
      );
      expect(await h.storage.readCallbackIntent(), isNull);
      expect(h.secrets.mutationAttempts, mutationsBefore);
      expect(_storageDiagnostics(logs), isEmpty);
      final prepared = await h.storage.prepareCallbackIntent(
        AuthCallbackKind.passwordRecovery,
        expectedUserId: 'origin',
        expiresAt: h.now.add(const Duration(hours: 1)),
      );
      expect(prepared.phase, AuthCallbackPhase.preparing);
    },
  );

  test(
    'auth-event journal read failure keeps a ready form for a healthy retry',
    () async {
      final h = _Harness();
      final ready = await _recoveryReady(h, _candidate);
      final journal = h.secrets.values[_journalKey];
      final candidate = h.secrets.values[_candidateKey];
      final mutationsBefore = h.secrets.mutationAttempts;
      final logs = _captureLogs();
      final failure = StateError('fixture journal read unavailable');
      h.secrets.beforeRead = (key) {
        if (key == _journalKey) {
          h.secrets.beforeRead = null;
          throw failure;
        }
      };

      await expectLater(
        h.storage.retireRecoveryReadyAfterAuthEvent(),
        throwsA(same(failure)),
      );
      expect(h.secrets.mutationAttempts, mutationsBefore);
      expect(_storageDiagnostics(logs), isEmpty);
      expect(h.secrets.values[_journalKey], journal);
      expect(h.secrets.values[_candidateKey], candidate);
      await expectLater(
        h.storage.prepareCallbackIntent(
          AuthCallbackKind.passwordRecovery,
          expectedUserId: 'origin',
          expiresAt: h.now.add(const Duration(hours: 1)),
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );

      expect(
        await h.storage.retireRecoveryReadyAfterAuthEvent(),
        ready.instance,
      );
      expect(h.secrets.values.containsKey(_journalKey), isFalse);
      expect(await h.storage.readCallbackIntent(), isNull);
    },
  );

  test(
    'auth-event failed journal delete keeps callback reads refused',
    () async {
      final h = _Harness();
      await _recoveryReady(h, _candidate);
      final logs = _captureLogs();
      h.secrets.failedDelete = _journalKey;

      await expectLater(
        h.storage.retireRecoveryReadyAfterAuthEvent(),
        throwsStateError,
      );
      expect(
        logs.join('\n'),
        contains('event=storage.auth_persistence.degraded'),
      );

      h.secrets.failedDelete = null;
      await expectLater(
        h.storage.readCallbackIntent(),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await expectLater(
        h.storage.prepareCallbackIntent(
          AuthCallbackKind.passwordRecovery,
          expectedUserId: 'origin',
          expiresAt: h.now.add(const Duration(hours: 1)),
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      await h.storage.persistSession(_newer);
      expect(await h.storage.readCallbackIntent(), isNull);
    },
  );

  test(
    'oversized normal SDK session refuses before changing canonical account',
    () async {
      final h = _Harness();
      await h.storage.initialize();
      await expectLater(
        h.storage.persistSession('x' * (64 * 1024 + 1)),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      expect(h.secrets.values[_canonicalKey], _origin);
      expect(h.secrets.values.containsKey(_candidateKey), isFalse);
    },
  );

  group('rejected recovery claim release', () {
    Future<AuthCallbackIntent> claimedRecovery(_Harness h) async =>
        h.storage.claimCallbackIntent(
          await h.ready(kind: AuthCallbackKind.passwordRecovery),
        );

    test(
      'returns the same request to ready with its expiry and verifier',
      () async {
        final h = _Harness();
        final claimed = await claimedRecovery(h);
        final verifier = h.secrets.values[_encryptedVerifierKey];

        final ready = await h.storage.releaseRejectedRecoveryClaim(
          claimed,
          isCurrent: () => true,
        );

        final stored = await h.storage.readCallbackIntent();
        expect(stored?.phase, AuthCallbackPhase.ready);
        expect(stored?.instance, claimed.instance);
        // The journal stores the deadline as epoch milliseconds.
        expect(
          stored?.expiresAt.millisecondsSinceEpoch,
          claimed.expiresAt.millisecondsSinceEpoch,
        );
        expect(stored?.previousSession, claimed.previousSession);
        expect(stored?.verifierDigest, claimed.verifierDigest);
        expect(ready.phase, AuthCallbackPhase.ready);
        expect(h.secrets.values[_encryptedVerifierKey], verifier);
        expect(h.secrets.values[_canonicalKey], _origin);

        // The verifier digest check inside the claim passes again.
        final again = await h.storage.claimCallbackIntent(ready);
        expect(again.phase, AuthCallbackPhase.claimed);
        expect(again.instance, claimed.instance);
        expect(
          again.expiresAt.millisecondsSinceEpoch,
          claimed.expiresAt.millisecondsSinceEpoch,
        );
      },
    );

    final refusals = <String, Future<AuthCallbackIntent> Function(_Harness h)>{
      'the phase is not claimed': (h) =>
          h.ready(kind: AuthCallbackKind.passwordRecovery),
      'the instance differs': (h) async {
        await claimedRecovery(h);
        return claimedRecovery(_Harness());
      },
      'the stored session changed': (h) async {
        final claimed = await claimedRecovery(h);
        h.secrets.values[_canonicalKey] = _newer;
        return claimed;
      },
      'the request expired': (h) async {
        final claimed = await claimedRecovery(h);
        h.now = claimed.expiresAt;
        return claimed;
      },
      'the verifier changed': (h) async {
        final claimed = await claimedRecovery(h);
        await h.storage.setItem(
          key: _verifierKey,
          value: 'fixture-foreign-verifier',
        );
        return claimed;
      },
      'the SDK wrote a session under the claim': (h) async {
        final claimed = await claimedRecovery(h);
        await h.storage.persistSession(_candidate);
        expect(h.secrets.values[_candidateKey], _candidate);
        return claimed;
      },
      'the claim is a Google sign-in': (h) => h.claimed(),
    };
    for (final entry in refusals.entries) {
      test('is refused when ${entry.key}', () async {
        final h = _Harness();
        final claimed = await entry.value(h);
        final journal = h.secrets.values[_journalKey];
        final candidate = h.secrets.values[_candidateKey];

        await expectLater(
          h.storage.releaseRejectedRecoveryClaim(
            claimed,
            isCurrent: () => true,
          ),
          throwsA(isA<AuthCallbackStorageUnavailable>()),
        );

        expect(h.secrets.values[_journalKey], journal);
        expect(h.secrets.values[_candidateKey], candidate);
      });
    }

    test('is refused when the caller is no longer current', () async {
      final h = _Harness();
      final claimed = await claimedRecovery(h);
      final journal = h.secrets.values[_journalKey];

      await expectLater(
        h.storage.releaseRejectedRecoveryClaim(claimed, isCurrent: () => false),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );

      expect(h.secrets.values[_journalKey], journal);
    });

    test('an operation ending during the write puts the claim back', () async {
      final h = _Harness();
      final claimed = await claimedRecovery(h);
      final journal = h.secrets.values[_journalKey];
      var current = true;
      h.secrets.beforeWrite = (key, value) async {
        if (key == _journalKey) current = false;
      };

      await expectLater(
        h.storage.releaseRejectedRecoveryClaim(
          claimed,
          isCurrent: () => current,
        ),
        throwsA(isA<AuthCallbackStorageUnavailable>()),
      );
      h.secrets.beforeWrite = null;

      expect(h.secrets.values[_journalKey], journal);
    });

    test(
      'a failed release write stays claimed and startup retires it as before',
      () async {
        final h = _Harness();
        final claimed = await claimedRecovery(h);
        final journal = h.secrets.values[_journalKey];
        h.secrets.beforeWrite = (key, value) async {
          if (key == _journalKey) {
            throw StateError('fixture journal write unavailable');
          }
        };

        await expectLater(
          h.storage.releaseRejectedRecoveryClaim(
            claimed,
            isCurrent: () => true,
          ),
          throwsStateError,
        );
        h.secrets.beforeWrite = null;

        expect(h.secrets.values[_journalKey], journal);
        final restarted = h.freshStorage();
        expect(await restarted.readCallbackIntent(), isNull);
        expect(await restarted.getItem(key: _verifierKey), isNull);
        expect(await restarted.accessToken(), _origin);
      },
    );
  });
}
