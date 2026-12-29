// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/data/providers/settings_privacy_controller.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/services/agent/browser/agent_browser_session_service.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/services/sync/auth_departure_coordinator.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/account_storage.dart';
import '../../../helpers/fake_departure_auth.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/password_recovery_sdk_fixture.dart';
import '../../../helpers/memory_identity_persistence.dart';
import '../../../helpers/mock_secure_storage_service.dart';
import '../../../helpers/mock_settings_sync_controller.dart';
import '../../../helpers/recording_browser_profile_engine.dart';
import '../../../helpers/recording_partition_hooks.dart';
import '../../../helpers/settings_account_authority.dart';
import '../../../helpers/silent_error_log_capture.dart';

Future<void> _pumpDeparture(WidgetTester tester, Future<void> operation) async {
  var settled = false;
  final joined = operation.whenComplete(() => settled = true);
  // Pump event delivery, including stream cancellation, without real time.
  for (var turn = 0; !settled && turn < 1000; turn++) {
    await tester.pump();
    // SDK stream cancellation can complete in the parent zone.
    await tester.runAsync(() async {});
  }
  expect(settled, isTrue, reason: 'departure event delivery must settle');
  await joined;
}

class _Harness {
  _Harness({
    Map<String, String>? disk,
    String? userId = 'owner',
    AuthDepartureCoordinator? coordinator,
    Future<void> Function(AuthDepartureLease?)? prepare,
    Future<bool> Function(String?)? cutover,
  }) {
    values = disk ?? {};
    storage = accountStorage(
      values,
      userId == null
          ? const LocalDataIdentity.guest()
          : LocalDataIdentity.authenticated(userId),
      beforeDelete: (key) {
        if (key == failOnDelete) throw StateError('storage deletion failed');
      },
    );
    final backend = FakeSyncServer.entitled().newClient(
      userId: userId ?? 'guest',
    );
    client = AuthOverrideSupabaseAdapter(
      backend,
      (delegate) => auth = RecordingDepartureAuth(delegate, events),
    );
    client.auth;
    when(
      () => auth.remote.signOut(any(), scope: SignOutScope.global),
    ).thenAnswer((_) async => events.add('remote'));
    service = SyncAuthService(
      supabaseClient: client,
      secureStorage: storage,
      accountReplacementCoordinator: coordinator,
      prepareAuthDeparture: prepare,
      timeouts: const SyncTimeouts(write: Duration(seconds: 30)),
      switchLocalDataIdentity:
          cutover ??
          (id) async {
            expectSync(id, isNull);
            expectSync(auth.currentSession, isNull);
            events.add('guest');
            return true;
          },
    );
    addTearDown(service.dispose);
    logs.install();
    addTearDown(logs.clear);
  }
  final events = <String>[];
  final logs = SilentErrorLogCapture();
  late final MockSecureStorageService storage;
  late final Map<String, String> values;
  String? failOnDelete;
  late final AuthOverrideSupabaseAdapter client;
  late final RecordingDepartureAuth auth;
  late final SyncAuthService service;

  Future<void> seed() async {
    await storage.write('sync_enabled', 'true');
    await storage.write('sync_encryption_salt', 'salt');
    await storage.write('sync_pending_encryption_identity', 'pending');
    await storage.write(
      'sync_key_material_v2',
      jsonEncode({
        'version': 3,
        'kdf': 'ARGON2ID',
        'current_key': base64Encode(List<int>.filled(32, 7)),
        'salt': base64Encode(List<int>.filled(32, 9)),
        'memory_kib': 19456,
        'iterations': 2,
        'parallelism': 1,
        'key_length': 32,
      }),
    );
  }

  Future<void> depart(String entry) => switch (entry) {
    'device' => service.signOut(),
    'global' => service.signOutAllDevices(),
    'revoked' => service.handleRevokedSession(),
    _ => service.handleCloudAccountWiped(),
  };
}

// The SDK is real; only native secrets and HTTP are replaced. The persistence
// listener mirrors supabase_flutter's _onAuthStateChange ordering.

class _SdkFixture {
  final secrets = RecoverySdkSecrets();
  final logoutEntered = Completer<void>();
  final releaseLogout = Completer<void>();
  bool failPkceRemoval = false;
  bool failSessionRemoval = false;
  bool holdLogout = false;
  bool failLogout = false;
  int signedOutEvents = 0;
  late final SecureSupabaseAuthStorage persistence;
  late final GoTrueClient auth;
  late final AuthOverrideSupabaseAdapter client;
  Future<void> persisted = Future<void>.value();

  Future<void> start() async {
    secrets.beforeDelete = (key) async {
      if (failPkceRemoval && key.contains('.pkce.')) {
        throw StateError('PKCE removal unavailable');
      }
      if (failSessionRemoval &&
          key == SecureSupabaseAuthStorage.sessionStorageKey) {
        throw StateError('session removal unavailable');
      }
    };
    persistence = SecureSupabaseAuthStorage(
      legacySessionKey: 'sdk-fixture',
      secretStore: secrets,
    );
    await persistence.initialize();
    auth = GoTrueClient(
      url: 'http://localhost/auth/v1',
      autoRefreshToken: false,
      asyncStorage: persistence,
      httpClient: MockClient((request) async {
        expect(request.url.path, '/auth/v1/logout');
        // Global revocation precedes local logout and must not be held.
        if (request.url.queryParameters['scope'] == 'global') {
          return http.Response('{}', 200);
        }
        if (!logoutEntered.isCompleted) logoutEntered.complete();
        if (holdLogout) await releaseLogout.future;
        if (failLogout) throw StateError('offline logout');
        return http.Response('{}', 200);
      }),
    );
    final subscription = auth.onAuthStateChange.listen((state) {
      if (state.session != null) {
        persisted = persistence.persistSession(
          jsonEncode(state.session!.toJson()),
        );
      } else if (state.event == AuthChangeEvent.signedOut) {
        signedOutEvents++;
        final removal = persistence.removePersistedSession();
        // supabase_flutter reports a failed removal and continues.
        persisted = failSessionRemoval
            ? removal.catchError((Object _) {})
            : removal;
      }
    });
    addTearDown(() async {
      await subscription.cancel();
      auth.dispose();
    });
    await auth.setInitialSession(
      jsonEncode(
        Session(
          accessToken: 'synthetic-access',
          refreshToken: 'synthetic-refresh',
          tokenType: 'bearer',
          user: const User(
            id: 'owner',
            appMetadata: {},
            userMetadata: {},
            aud: 'authenticated',
            createdAt: '',
          ),
        ).toJson(),
      ),
    );
    await persisted;
    client = AuthOverrideSupabaseAdapter(
      FakeSyncServer.entitled().newClient(userId: 'owner'),
      (_) => auth,
    );
  }
}

Future<void> _depart(SyncAuthService service, String entry) => switch (entry) {
  'device' => service.signOut(),
  'global' => service.signOutAllDevices(),
  'revoked' => service.handleRevokedSession(),
  _ => service.handleCloudAccountWiped(),
};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  // An explicit sign-out now erases the departing account's device keys
  // itself, through the platform secure-storage plugin.
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  test('departure observation errors are logged without escaping', () async {
    final h = _Harness();
    await h.seed();
    final changes = StreamController<AuthState>.broadcast(sync: true);
    addTearDown(changes.close);
    h.auth.observedEvents = changes.stream;
    h.auth.onSignOut = () => changes.addError(StateError('observation failed'));
    await h.service.signOut();
    expect(h.values, isEmpty);
    expect(
      h.logs.lines.join('\n'),
      allOf(
        contains('event=sync.auth_observation.degraded'),
        contains('operation=departure_session_observation'),
        contains('errorCode=operation_invalid_state'),
      ),
    );
  });
  for (final entry in ['device', 'global', 'revoked', 'wiped']) {
    test('$entry real SDK waits for production follower Guest rebuild', () async {
      SharedPreferences.setMockInitialValues({});
      final sdk = _SdkFixture()..holdLogout = true;
      await sdk.start();
      final seed = _Harness();
      await seed.seed();
      final coordinator = AuthDepartureCoordinator();
      late RecordingPartitionHooks hooks;
      var disposed = false;
      final engine = RecordingBrowserProfileEngine();
      final container = ProviderContainer(
        overrides: [
          agentBrowserSessionServiceProvider.overrideWithValue(
            AgentBrowserSessionService(engine: engine),
          ),
          localDataIdentityPersistenceProvider.overrideWithValue(
            MemoryIdentityPersistence(),
          ),
          localDataPartitionHooksProvider.overrideWith(
            (ref) => hooks = RecordingPartitionHooks(ref),
          ),
          syncAuthProvider.overrideWith((ref) {
            final service = SyncAuthService(
              supabaseClient: sdk.client,
              secureStorage: seed.storage,
              accountReplacementCoordinator: coordinator,
              useDesktopGoogleSignIn: true,
            );
            ref.onDispose(() {
              disposed = true;
              unawaited(service.dispose());
            });
            return service;
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('owner'));
      final partition = container.read(
        localDataPartitionControllerProvider.notifier,
      );
      coordinator.followAuthenticatedIdentity(partition, sdk.auth);
      final service = container.read(syncAuthProvider);
      final departure = _depart(service, entry);
      await sdk.logoutEntered.future.timeout(const Duration(seconds: 30));
      await hooks.rebuilt.future.timeout(const Duration(seconds: 30));
      await container.pump();
      expect(disposed, isTrue);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
      expect(
        container.read(localDataPartitionControllerProvider).activeIdentity,
        const LocalDataIdentity.guest(),
      );
      expect(engine.erasures, 1);
      expect(engine.domains, isEmpty);
      sdk.releaseLogout.complete();
      await departure;
      expect(engine.erasures, 1);
      expect(seed.values, isEmpty);
      expect(
        seed.logs.lines.join('\n'),
        contains(
          'event=sync.${entry == 'wiped' ? 'cloud_account' : 'auth_session'}.ok',
        ),
      );
    });

    for (final pkceFailure in [true, false]) {
      test(
        '$entry real SDK ${pkceFailure ? 'PKCE failure retains restart session' : 'offline logout completes cleanup'}',
        () async {
          SharedPreferences.setMockInitialValues({});
          final sdk = _SdkFixture()..failLogout = !pkceFailure;
          await sdk.start();
          sdk.failPkceRemoval = pkceFailure;
          final seed = _Harness();
          await seed.seed();
          final original = Map<String, String>.of(seed.values);
          var guest = false;
          final service = SyncAuthService(
            supabaseClient: sdk.client,
            secureStorage: seed.storage,
            useDesktopGoogleSignIn: true,
            switchLocalDataIdentity: (_) async {
              guest = true;
              return true;
            },
          );
          addTearDown(service.dispose);
          if (pkceFailure && entry != 'revoked') {
            await expectLater(_depart(service, entry), throwsStateError);
          } else {
            await _depart(service, entry);
          }
          await sdk.persisted;
          expect(sdk.auth.currentSession, isNull);
          expect(sdk.signedOutEvents, pkceFailure ? 0 : 1);
          expect(guest, !pkceFailure);
          expect(seed.values, pkceFailure ? original : isEmpty);
          expect(
            seed.logs.lines.join('\n'),
            allOf(
              contains('event=sync.auth_session.failed'),
              contains('stage=sdk_sign_out'),
              contains(
                pkceFailure
                    ? 'errorCode=operation_invalid_state'
                    : 'errorCode=auth_failed',
              ),
            ),
          );
          if (pkceFailure) {
            if (entry == 'revoked') {
              expect(service.currentState, SyncAuthState.error);
            }
            // GoTrue cleared memory before the PKCE failure. A normal next start
            // restores the durable session, with its account's flags/key intact.
            final restarted = GoTrueClient(autoRefreshToken: false);
            addTearDown(restarted.dispose);
            await restarted.setInitialSession(
              (await sdk.persistence.accessToken())!,
            );
            expect(restarted.currentUser?.id, 'owner');
            final restoredService = SyncAuthService(
              supabaseClient: AuthOverrideSupabaseAdapter(
                FakeSyncServer.entitled().newClient(userId: 'owner'),
                (_) => restarted,
              ),
              secureStorage: seed.storage,
            );
            addTearDown(restoredService.dispose);
            expect(restoredService.isAuthenticated, isTrue);
            expect(restoredService.currentState, SyncAuthState.authenticated);
            expect(await restoredService.isSyncEnabled(), isTrue);
            final encryptionProvider =
                NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
                  () => SyncEncryptionService(secureStorage: seed.storage),
                );
            final container = ProviderContainer();
            addTearDown(container.dispose);
            await container.read(encryptionProvider.notifier).tryRestoreKey();
            expect(
              container.read(encryptionProvider.notifier).isInitialized,
              isTrue,
            );
            // Restore the same durable session as startup does, then retry.
            sdk.failPkceRemoval = false;
            await sdk.auth.setInitialSession(
              (await sdk.persistence.accessToken())!,
            );
            await sdk.persisted;
            await _depart(service, entry);
            await sdk.persisted;
            expect(await sdk.persistence.hasAccessToken(), isFalse);
            expect(seed.values, isEmpty);
          } else {
            expect(await sdk.persistence.hasAccessToken(), isFalse);
          }
        },
      );
    }
  }

  for (final entry in ['device', 'global', 'revoked', 'wiped']) {
    test(
      '$entry failed durable session removal retains flags and key',
      () async {
        SharedPreferences.setMockInitialValues({});
        final sdk = _SdkFixture();
        await sdk.start();
        sdk.failSessionRemoval = true;
        final seed = _Harness();
        await seed.seed();
        final original = Map<String, String>.of(seed.values);
        var guest = false;
        final service = SyncAuthService(
          supabaseClient: sdk.client,
          secureStorage: seed.storage,
          authCallbackStorage: sdk.persistence,
          useDesktopGoogleSignIn: true,
          switchLocalDataIdentity: (_) async {
            guest = true;
            return true;
          },
        );
        addTearDown(service.dispose);
        if (entry == 'revoked') {
          await _depart(service, entry);
          expect(service.currentState, SyncAuthState.error);
        } else {
          await expectLater(_depart(service, entry), throwsStateError);
        }
        await sdk.persisted;
        // The SDK signalled signedOut and cleared memory, yet the durable
        // session survived: a restart would restore the departing account.
        expect(sdk.signedOutEvents, 1);
        expect(sdk.auth.currentSession, isNull);
        expect(await sdk.persistence.hasAccessToken(), isTrue);
        expect(guest, isFalse);
        expect(seed.values, original);
        expect(
          seed.logs.lines.join('\n'),
          allOf(
            contains('event=sync.auth_session.failed'),
            contains('stage=durable_session_removal'),
            contains('sessionRemoved=false'),
            contains('errorCode=operation_invalid_state'),
          ),
        );
        // Restore the same durable session as startup does, then retry.
        sdk.failSessionRemoval = false;
        await sdk.auth.setInitialSession(
          (await sdk.persistence.accessToken())!,
        );
        await sdk.persisted;
        await _depart(service, entry);
        await sdk.persisted;
        expect(await sdk.persistence.hasAccessToken(), isFalse);
        expect(guest, isTrue);
        expect(seed.values, isEmpty);
      },
    );
  }

  for (final entry in ['device', 'global', 'revoked', 'wiped']) {
    for (final removeFirst in [false, true]) {
      test('$entry SDK failure session removed=$removeFirst', () async {
        final events = <String>[];
        final values = <String, String>{
          'sync_enabled': 'true',
          'sync_encryption_salt': 'salt',
          'sync_pending_encryption_identity': 'pending',
          'sync_derived_key': 'key',
          'sync_key_salt': 'key-salt',
          'sync_key_material_v2': 'material',
        };
        final original = Map<String, String>.of(values);
        final storage = MockSecureStorageService();
        // A mocked store is no account partition: Guest, no key erasure.
        when(
          () => storage.localDataIdentity,
        ).thenReturn(const LocalDataIdentity.guest());
        when(
          () => storage.read(any()),
        ).thenAnswer((i) async => values[i.positionalArguments.first]);
        when(() => storage.delete(any())).thenAnswer((i) async {
          events.add('delete');
          values.remove(i.positionalArguments.first);
        });
        late RecordingDepartureAuth auth;
        final client = AuthOverrideSupabaseAdapter(
          FakeSyncServer.entitled().newClient(userId: 'owner'),
          (delegate) => auth = RecordingDepartureAuth(delegate, events),
        );
        client.auth;
        auth.fail = true;
        auth.removeFirst = removeFirst;
        when(
          () => auth.remote.signOut(any(), scope: SignOutScope.global),
        ).thenAnswer((_) async => events.add('remote'));
        final service = SyncAuthService(
          supabaseClient: client,
          secureStorage: storage,
          switchLocalDataIdentity: (id) async {
            expectSync(id, isNull);
            expectSync(auth.currentSession, isNull);
            expect(values, original);
            events.add('guest');
            return true;
          },
        );
        addTearDown(service.dispose);
        final logs = SilentErrorLogCapture()..install();
        addTearDown(logs.clear);
        Future<void> depart() => switch (entry) {
          'device' => service.signOut(),
          'global' => service.signOutAllDevices(),
          'revoked' => service.handleRevokedSession(),
          _ => service.handleCloudAccountWiped(),
        };
        if (removeFirst || entry == 'revoked') {
          await depart();
        } else {
          await expectLater(depart(), throwsStateError);
        }
        expect(
          logs.lines.join('\n'),
          allOf(
            contains('event=sync.auth_session.failed'),
            contains('stage=sdk_sign_out'),
            contains('sessionRemoved=$removeFirst'),
            contains('errorCode=operation_invalid_state'),
          ),
        );
        if (removeFirst) {
          expect(service.currentState, SyncAuthState.unauthenticated);
          expect(auth.currentSession, isNull);
          expect(events, contains('guest'));
          expect(values, isEmpty);
          expect(events.indexOf('sdk'), lessThan(events.indexOf('guest')));
          if (entry == 'global') {
            expect(events.indexOf('remote'), lessThan(events.indexOf('sdk')));
          }
          expect(events.indexOf('guest'), lessThan(events.indexOf('delete')));
        } else {
          if (entry == 'revoked') {
            expect(service.currentState, SyncAuthState.error);
          }
          expect(auth.currentSession, isNotNull);
          expect(values, original);
          expect(events, isNot(contains('guest')));
          auth.fail = false;
          await depart();
          expect(auth.currentSession, isNull);
          expect(values, isEmpty);
        }
      });
    }
  }

  for (final entry in ['device', 'global', 'revoked', 'wiped']) {
    test('$entry lease failure preserves all data and allows retry', () async {
      var fail = true;
      final coordinator = AuthDepartureCoordinator();
      await coordinator.bind(
        owner: Object(),
        prepare: () async {},
        fence: () {
          if (fail) throw StateError('lease failed');
        },
      );
      final h = _Harness(coordinator: coordinator);
      await h.seed();
      final original = Map<String, String>.of(h.values);
      await expectLater(h.depart(entry), throwsStateError);
      expect(h.auth.currentSession, isNotNull);
      expect(h.values, original);
      expect(h.events, isEmpty);
      expect(
        h.logs.lines.join('\n'),
        allOf(
          contains('event=sync.auth_session.failed'),
          contains('stage=departure_lease'),
          contains('errorCode=operation_invalid_state'),
        ),
      );
      fail = false;
      await h.depart(entry);
      expect(h.auth.currentSession, isNull);
      expect(h.values, isEmpty);
    });
  }

  for (final entry in ['device', 'global', 'wiped']) {
    test(
      '$entry preparation failure preserves key and flags for retry',
      () async {
        var fail = true;
        final h = _Harness(
          prepare: (_) async {
            if (fail) throw StateError('drain failed');
          },
        );
        await h.seed();
        final original = Map<String, String>.of(h.values);
        await expectLater(h.depart(entry), throwsStateError);
        expect(h.auth.currentSession, isNotNull);
        expect(h.values, original);
        expect(h.events, isEmpty);
        expect(
          h.logs.lines.join('\n'),
          contains('errorCode=operation_invalid_state'),
        );
        fail = false;
        await h.depart(entry);
        expect(h.values, isEmpty);
      },
    );
  }

  for (final timeout in [false, true]) {
    testWidgets(
      'global revocation ${timeout ? 'timeout' : 'refusal'} changes nothing locally',
      (tester) async {
        final h = _Harness();
        await h.seed();
        final original = Map<String, String>.of(h.values);
        final delayed = Completer<void>();
        when(
          () => h.auth.remote.signOut(any(), scope: SignOutScope.global),
        ).thenAnswer(
          (_) => timeout ? delayed.future : Future.error(StateError('refused')),
        );
        final verdict = expectLater(
          h.service.signOutAllDevices(),
          timeout ? throwsA(isA<Exception>()) : throwsStateError,
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 30));
        // A late server success cannot authorize local continuation.
        delayed.complete();
        await tester.pump();
        await _pumpDeparture(tester, verdict);
        expect(h.auth.currentSession, isNotNull);
        expect(h.values, original);
        expect(h.events, isEmpty);
        expect(
          h.logs.lines.join('\n'),
          allOf(
            contains('operation=global_revocation'),
            contains(
              timeout
                  ? 'event=sync.authentication.timed_out'
                  : 'event=performance.bounded_operation.failed',
            ),
          ),
        );
        expect(h.auth.currentSession, isNotNull);
        expect(h.values, original);
        when(
          () => h.auth.remote.signOut(any(), scope: SignOutScope.global),
        ).thenAnswer((_) async => h.events.add('remote'));
        final retry = h.service.signOutAllDevices();
        await tester.pump();
        await _pumpDeparture(tester, retry);
        expect(h.events, ['remote', 'sdk', 'guest']);
        expect(h.values, isEmpty);
      },
    );
  }

  for (final entry in ['device', 'global', 'revoked', 'wiped']) {
    for (final removed in [false, true]) {
      testWidgets('$entry SDK timeout with session removed=$removed', (
        tester,
      ) async {
        final h = _Harness();
        await h.seed();
        final original = Map<String, String>.of(h.values);
        h.auth.fail = true;
        h.auth.removeFirst = removed;
        h.auth.pending = Completer<void>();
        final verdict = expectLater(
          h.depart(entry),
          removed || entry == 'revoked' ? completes : throwsA(isA<Exception>()),
        );
        await tester.pump();
        await tester.pump(const Duration(seconds: 30));
        h.auth.pending!.complete();
        await tester.pump();
        await _pumpDeparture(tester, verdict);
        expect(h.auth.currentSession == null, removed);
        expect(h.values, removed ? isEmpty : original);
        expect(
          h.logs.lines.join('\n'),
          allOf(
            contains('event=sync.authentication.timed_out'),
            contains('stage=sdk_sign_out'),
            contains('sessionRemoved=$removed'),
          ),
        );
      });
    }
  }

  for (final entry in ['device', 'global']) {
    test(
      '$entry final storage failure is reported after Guest cutover',
      () async {
        final h = _Harness();
        await h.seed();
        h.failOnDelete = 'sync_key_material_v2';
        await expectLater(h.depart(entry), throwsStateError);
        expect(h.auth.currentSession, isNull);
        expect(h.events, [if (entry == 'global') 'remote', 'sdk', 'guest']);
        expect(await h.storage.read('sync_enabled'), isNull);
        expect(await h.storage.read('sync_key_material_v2'), isNotNull);
        expect(
          h.logs.lines.join('\n'),
          allOf(
            contains('event=sync.auth_session.failed'),
            contains('scope=$entry'),
            contains('errorCode=operation_invalid_state'),
          ),
        );
      },
    );
  }

  test('privacy finalization failure retains the encryption key', () async {
    final settings = MockSettingsSyncController();
    final authority = TestAccountAuthority();
    when(settings.captureAccountOperationAuthority).thenReturn(authority);
    when(() => settings.wipeAllRemoteData()).thenAnswer(
      (_) async => const SettingsWipeRemoteResult(
        success: true,
        conversationsDeleted: 0,
        messagesDeleted: 0,
        attachmentsDeleted: 0,
      ),
    );
    when(settings.clearAllSyncIds).thenAnswer((_) async {});
    when(
      () => settings.signOutAllDevices(authority: authority),
    ).thenThrow(StateError('departure failed'));
    var keyPresent = true;
    when(settings.clearEncryptionKey).thenAnswer((_) async {
      keyPresent = false;
    });
    final container = ProviderContainer(
      overrides: [settingsSyncControllerProvider.overrideWithValue(settings)],
    );
    addTearDown(container.dispose);
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await expectLater(
      container
          .read(settingsPrivacyControllerProvider.notifier)
          .wipeCloudData(),
      throwsStateError,
    );
    expect(keyPresent, isTrue);
    verifyNever(settings.clearEncryptionKey);
    expect(
      logs.lines.join('\n'),
      allOf(
        contains('event=sync.cloud_wipe.failed'),
        contains('errorCode=operation_invalid_state'),
      ),
    );
  });

  test(
    'accepted interruption limit: same account restores; Guest and another inherit nothing',
    () async {
      final disk = <String, String>{};
      final h = _Harness(
        disk: disk,
        cutover: (_) async => throw StateError('process stopped'),
      );
      await h.seed();
      final original = Map<String, String>.of(disk);
      await expectLater(h.service.signOut(), throwsStateError);
      expect(h.auth.currentSession, isNull);
      expect(disk, original);
      expect(
        h.logs.lines.join('\n'),
        contains('event=sync.auth_session.failed'),
      );
      for (final user in ['owner', 'another', null]) {
        final restarted = _Harness(disk: disk, userId: user);
        if (user == null) await restarted.auth.delegate.signOut();
        expect(await restarted.service.isSyncEnabled(), user == 'owner');
        expect(
          await restarted.storage.read('sync_enabled'),
          user == 'owner' ? 'true' : isNull,
        );
        expect(
          await restarted.storage.read('sync_encryption_salt'),
          user == 'owner' ? 'salt' : isNull,
        );
        final provider =
            NotifierProvider<SyncEncryptionService, SyncEncryptionState>(
              () => SyncEncryptionService(secureStorage: restarted.storage),
            );
        final container = ProviderContainer();
        addTearDown(container.dispose);
        final encryption = container.read(provider.notifier);
        await encryption.tryRestoreKey();
        expect(encryption.isInitialized, user == 'owner');
        expect(
          await restarted.storage.read('sync_pending_encryption_identity'),
          user == 'owner' ? 'pending' : isNull,
        );
      }
    },
  );
}
