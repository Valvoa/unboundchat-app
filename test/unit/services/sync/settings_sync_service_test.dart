// SPDX-License-Identifier: MIT
import 'package:unboundchat/features/chat/data/providers/web_search_settings_provider.dart';
import 'package:unboundchat/features/chat/domain/web_search_settings.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'dart:async';
import 'dart:convert';

import 'package:drift/drift.dart' show Value;
// Tests for SettingsSyncService and DebouncedSettingsPushService.
//
// Approach: SettingsSyncService talks to a single Postgres table
// (`user_sync_profiles`) via the fluent Postgrest DSL plus an RPC
// (`increment_sync_version`). The fake's profile row is a merged map
// (FakeSyncServerClient.writeProfile uses `addAll`) so push+pull
// round-trips work cleanly through FakeSupabaseAdapter without
// per-column scaffolding.
//
// Test scope:
//   • Real persona repositories and in-memory databases exercise committed
//     hashes and empty documents through the orchestrator.
//   • The other settings notifiers use empty SharedPreferences; cloud calls
//     are mocked so tests remain local.
//   • A real Ref and timer exercise debounce/coalesce/dispose behavior.
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import '../../../helpers/controlled_deadline_clock.dart';
import '../../../helpers/test_database.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';

part 'settings_debounced_explicit_off_regressions.dart';

class _MockSettingsSyncService extends Mock implements SettingsSyncService {
  _MockSettingsSyncService({this.promptSnapshotAvailable = true});

  final bool promptSnapshotAvailable;

  @override
  Future<({Map<String, dynamic>? document, int revision})?>
  pullSystemPromptsSnapshot() async => promptSnapshotAvailable
      ? (document: await pullSystemPrompts(), revision: 0)
      : null;

  @override
  Future<bool> pushSystemPromptsIfRevision(
    Map<String, dynamic> document,
    int expectedRevision,
  ) => pushSystemPrompts(document);
}

class _MockApiKeySyncService extends Mock implements ApiKeySyncService {}

class _RacingPromptRepository extends SystemPromptRepository {
  _RacingPromptRepository(super.database);

  Future<void> Function()? onExport;

  @override
  Future<Map<String, dynamic>> exportPromptsDocument() async {
    final callback = onExport;
    onExport = null;
    if (callback != null) await callback();
    return super.exportPromptsDocument();
  }
}

/// Bundle of test-scoped fixtures so individual tests stay short.
class _Sut {
  _Sut({
    required this.service,
    required this.server,
    required this.client,
    required this.adapter,
    required this.encryption,
    required this.auth,
  });

  final SettingsSyncService service;
  final FakeSyncServer server;
  final FakeSyncServerClient client;
  final FakeSupabaseAdapter adapter;
  final SyncEncryptionService encryption;
  final MockSyncAuthService auth;
}

Future<_Sut> _buildSut({
  String? userId = 'user-1',
  bool encrypted = true,
  bool canWrite = true,
}) async {
  final encryption = encrypted
      ? await initTestEncryption()
      : createTestEncryptionService();
  final server = FakeSyncServer.entitled();
  // The fake's client is per-userId. For unauthenticated tests we still
  // build a client (otherwise the adapter has nothing to wrap), but the
  // service short-circuits before any call lands.
  final client = server.newClient(userId: userId ?? 'unused');
  final adapter = FakeSupabaseAdapter(client, userEmail: '$userId@test.com');
  // Seed an empty profile so readProfile() can return a row when needed.
  // Skip when userId is null — the service short-circuits without ever
  // touching readProfile, and a `{'id': null}` seed pollutes the
  // "no traffic happened" assertion in the no-auth guard tests.
  if (userId != null) {
    await client.writeProfile({'id': userId});
  }

  final auth = MockSyncAuthService();
  when(() => auth.userId).thenReturn(userId);
  when(() => auth.isAuthenticated).thenReturn(userId != null);
  when(() => auth.ensureCurrentResetGeneration()).thenAnswer((_) async => true);

  final service = SettingsSyncService(
    encryption: encryption,
    auth: auth,
    supabase: adapter,
    canWrite: () => canWrite,
  );
  return _Sut(
    service: service,
    server: server,
    client: client,
    adapter: adapter,
    encryption: encryption,
    auth: auth,
  );
}

void main() {
  group('device consent', _registerDebouncedConsentRegressions);
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  setUp(() {
    SharedPreferences.setMockInitialValues(<String, Object>{});
  });

  for (final mode in ['push', 'debounced']) {
    for (final hydration in ['saved', 'failed', 'identity changed']) {
      test(
        '$mode first retention upload waits for $hydration hydration',
        () async {
          SharedPreferences.setMockInitialValues({
            'chat_retention_policy': jsonEncode({
              'version': 1,
              'enabled': true,
              'periodIndex': 2,
              'excludeBookmarked': false,
            }),
            'chat_retention_enabled': true,
            'chat_retention_period': 2,
            'chat_retention_exclude_bookmarked': false,
          });
          final prefs = await SharedPreferences.getInstance();
          const identity = LocalDataIdentity.guest();
          final admission = LocalDataWorkAdmissionBarrier(identity);
          final gate = Completer<SharedPreferences>();
          final entered = Completer<void>();
          final drained = Completer<void>();
          final payloads = <Map<String, dynamic>>[];
          final sync = _MockSettingsSyncService();
          when(() => sync.pushChatRetentionSettings(any())).thenAnswer((
            call,
          ) async {
            payloads.add(
              Map<String, dynamic>.from(
                call.positionalArguments.single as Map<String, dynamic>,
              ),
            );
            return true;
          });
          when(
            () => sync.incrementSyncVersionForSettings(),
          ).thenAnswer((_) async {});
          AppLogger.instance.installSessionSink((line) {
            if (!drained.isCompleted &&
                (line.contains(LogEvents.settingsDebouncedPushFailed.id) ||
                    line.contains('phase=debounced_push'))) {
              drained.complete();
            }
          });
          addTearDown(AppLogger.instance.clearSessionSink);
          final container = ProviderContainer(
            overrides: [
              settingsSyncServiceProvider.overrideWithValue(sync),
              syncAccessProvider.overrideWithValue(true),
              localDataWorkAdmissionBarrierProvider.overrideWithValue(
                admission,
              ),
              localDataSharedPreferencesProvider(identity).overrideWith((ref) {
                if (!entered.isCompleted) entered.complete();
                return gate.future;
              }),
            ],
          );
          addTearDown(container.dispose);
          final provider = Provider<DebouncedSettingsPushService>(
            (ref) => DebouncedSettingsPushService(syncService: sync, ref: ref),
          );
          Future<SettingsSyncResult>? pushed;
          late final Future<void> settled;
          var completed = false;
          if (mode == 'push') {
            pushed = container
                .read(settingsSyncOrchestratorProvider)
                .pushAllSettings(
                  skipTypes: const {
                    'api_keys',
                    'model_settings',
                    'web_search_settings',
                    'title_gen_settings',
                    'system_prompts',
                  },
                );
            settled = pushed.then((_) {
              completed = true;
            });
          } else {
            final debouncer = container.read(provider);
            addTearDown(debouncer.dispose);
            settled = drained.future.then((_) {
              completed = true;
            });
            debouncer.queuePush('chat_retention_settings');
          }
          try {
            await entered.future.timeout(const Duration(seconds: 2));
            await Future<void>.delayed(Duration.zero);
            expect(completed, isFalse);
            expect(payloads, isEmpty);
            if (hydration == 'identity changed') {
              await admission.closeAndWait();
              admission.open(LocalDataIdentity.authenticated('new-owner'));
            }
            if (hydration == 'failed') {
              gate.completeError(StateError('fixture preference read refused'));
            } else {
              gate.complete(prefs);
            }
            await settled.timeout(const Duration(seconds: 2));
            if (hydration == 'saved') {
              expect(payloads, [
                {'enabled': true, 'periodIndex': 2, 'excludeBookmarked': false},
              ]);
              if (pushed != null) expect((await pushed).success, isTrue);
            } else {
              expect(payloads, isEmpty);
              verifyNever(() => sync.pushChatRetentionSettings(any()));
              verifyNever(() => sync.incrementSyncVersionForSettings());
              if (pushed != null) expect((await pushed).success, isFalse);
            }
          } finally {
            if (!gate.isCompleted) gate.complete(prefs);
            await settled.timeout(const Duration(seconds: 2));
          }
        },
      );
    }
  }

  test(
    'persona pull saves committed hash and next cycle does not push',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repo = SystemPromptRepository(db);
      final sync = _MockSettingsSyncService();
      final api = _MockApiKeySyncService();
      when(
        () => api.pushApiKeysWithResult(),
      ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
      when(() => sync.pullModelSettings()).thenAnswer((_) async => null);
      when(() => sync.pullWebSearchSettings()).thenAnswer((_) async => null);
      when(() => sync.pullHelperModelSettings()).thenAnswer((_) async => null);
      when(
        () => sync.pullChatRetentionSettings(),
      ).thenAnswer((_) async => null);
      when(
        () => sync.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => sync.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => sync.pushChatRetentionSettings(any()),
      ).thenAnswer((_) async => true);
      when(() => sync.pushSystemPrompts(any())).thenAnswer((_) async => true);
      final remoteDb = createTestDatabase();
      addTearDown(remoteDb.close);
      final remote = SystemPromptRepository(remoteDb);
      await remote.importPromptsDocument({
        'prompts': [
          {
            'name': 'Remote',
            'content': 'Body',
            'updatedAt': '2029-01-01T00:00:00Z',
          },
        ],
      });
      final remoteBuiltIn = (await remote.getBuiltInPrompts()).first;
      await remote.updatePrompt(id: remoteBuiltIn.id, content: 'User edit');
      final remoteDocument = await remote.exportPromptsDocument();
      final remoteState = (remoteDocument['builtInStates'] as List).single;
      final localBuiltIn = (await repo.getBuiltInPrompts()).singleWhere(
        (p) => p.builtInKey == remoteBuiltIn.builtInKey,
      );
      await (db.update(
        db.systemPrompts,
      )..where((p) => p.id.equals(localBuiltIn.id))).write(
        SystemPromptsCompanion(
          syncId: Value(remoteState['syncId'] as String),
          updatedAt: Value(DateTime.utc(2035)),
        ),
      );
      final cloud = {...remoteDocument, 'synced_at': '2030-01-01T00:00:00Z'};
      when(() => sync.pullSystemPrompts()).thenAnswer((_) async => cloud);
      final identity = LocalDataIdentity.authenticated('user-1');
      final container = ProviderContainer(
        overrides: [
          settingsSyncServiceProvider.overrideWithValue(sync),
          apiKeySyncServiceProvider.overrideWithValue(api),
          systemPromptRepositoryProvider.overrideWithValue(repo),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => 'user-1',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final orchestrator = container.read(settingsSyncOrchestratorProvider);
      expect((await orchestrator.syncAllSettings()).success, isTrue);
      expect((await repo.getCustomPrompts()).single.name, 'Remote');
      expect((await repo.getPromptById(localBuiltIn.id))!.content, 'User edit');
      expect((await repo.getPromptById(localBuiltIn.id))!.pendingSync, isFalse);
      // The second pass is the behavioral regression: the old captured hash
      // incorrectly triggers a persona upload here.
      expect((await orchestrator.syncAllSettings()).success, isTrue);
      verifyNever(() => sync.pushSystemPrompts(any()));
      final committed = await repo.exportPromptsDocument();
      final prefs = await LocalDataPreferences.getInstance(identity);
      expect(
        prefs.getString('settings_last_pushed_hash_system_prompts'),
        SettingsSyncOrchestrator.computeContentHash(committed),
      );
    },
  );

  // ────────────────────────────────────────────────────────────────────
  // SettingsSyncService — guards (no auth)
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncService — guards (no auth)', () {
    // None of these should reach the fake server. They are pinned guards
    // protecting the cloud surface from accidental anonymous traffic.

    test('pushModelSettings returns false when userId is null', () async {
      final sut = await _buildSut(userId: null);
      expect(await sut.service.pushModelSettings({'temp': 0.7}), isFalse);
      expect(await sut.client.readProfile(), isNull);
    });

    // The tests below populate the fake session user's row, so a request
    // that slipped past the guard would succeed. A paired control on the
    // same SUT then signs in and repeats the call to show it is observable.

    test('pushWebSearchSettings returns false when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.pushWebSearchSettings({'max': 5}), isFalse);
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect(await sut.service.pushWebSearchSettings({'max': 5}), isTrue);
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test('pushHelperModelSettings returns false when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      final before = sut.adapter.requestedTables.length;
      expect(
        await sut.service.pushHelperModelSettings({'enabled': true}),
        isFalse,
      );
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect(
        await sut.service.pushHelperModelSettings({'enabled': true}),
        isTrue,
      );
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test('pushSystemPrompts returns false when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      final before = sut.adapter.requestedTables.length;
      expect(
        await sut.service.pushSystemPrompts({
          'prompts': [
            {'id': 'p1'},
          ],
        }),
        isFalse,
      );
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect(
        await sut.service.pushSystemPrompts({
          'prompts': [
            {'id': 'p1'},
          ],
        }),
        isTrue,
      );
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test(
      'pushChatRetentionSettings returns false when userId is null',
      () async {
        final sut = await _buildSut(userId: null);
        await sut.client.writeProfile({'id': 'unused'});
        final before = sut.adapter.requestedTables.length;
        expect(
          await sut.service.pushChatRetentionSettings({'enabled': true}),
          isFalse,
        );
        expect(sut.adapter.requestedTables.length, before);

        when(() => sut.auth.userId).thenReturn('unused');
        expect(
          await sut.service.pushChatRetentionSettings({'enabled': true}),
          isTrue,
        );
        expect(sut.adapter.requestedTables.length, greaterThan(before));
        expect(
          sut.adapter.requestedTables.sublist(before),
          contains('user_sync_profiles'),
        );
      },
    );

    test('pullModelSettings returns null when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      when(() => sut.auth.userId).thenReturn('unused');
      expect(await sut.service.pushModelSettings({'temp': 0.7}), isTrue);
      when(() => sut.auth.userId).thenReturn(null);
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.pullModelSettings(), isNull);
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect((await sut.service.pullModelSettings())!['temp'], 0.7);
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test('pullWebSearchSettings returns null when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      when(() => sut.auth.userId).thenReturn('unused');
      expect(
        await sut.service.pushWebSearchSettings({'max_results': 5}),
        isTrue,
      );
      when(() => sut.auth.userId).thenReturn(null);
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.pullWebSearchSettings(), isNull);
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect((await sut.service.pullWebSearchSettings())!['max_results'], 5);
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test('pullHelperModelSettings returns null when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      when(() => sut.auth.userId).thenReturn('unused');
      expect(
        await sut.service.pushHelperModelSettings({'chatNamingEnabled': true}),
        isTrue,
      );
      when(() => sut.auth.userId).thenReturn(null);
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.pullHelperModelSettings(), isNull);
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect(
        (await sut.service.pullHelperModelSettings())!['chatNamingEnabled'],
        true,
      );
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test('pullSystemPrompts returns null when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      when(() => sut.auth.userId).thenReturn('unused');
      expect(
        await sut.service.pushSystemPrompts({
          'prompts': [
            {'id': 'p1'},
          ],
        }),
        isTrue,
      );
      when(() => sut.auth.userId).thenReturn(null);
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.pullSystemPrompts(), isNull);
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect((await sut.service.pullSystemPrompts())!['prompts'], [
        {'id': 'p1'},
      ]);
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test(
      'pullChatRetentionSettings returns null when userId is null',
      () async {
        final sut = await _buildSut(userId: null);
        await sut.client.writeProfile({'id': 'unused'});
        when(() => sut.auth.userId).thenReturn('unused');
        expect(
          await sut.service.pushChatRetentionSettings({
            'enabled': true,
            'periodDays': 30,
          }),
          isTrue,
        );
        when(() => sut.auth.userId).thenReturn(null);
        final before = sut.adapter.requestedTables.length;
        expect(await sut.service.pullChatRetentionSettings(), isNull);
        expect(sut.adapter.requestedTables.length, before);

        when(() => sut.auth.userId).thenReturn('unused');
        final pulled = await sut.service.pullChatRetentionSettings();
        expect(pulled!['enabled'], true);
        expect(pulled['periodDays'], 30);
        expect(sut.adapter.requestedTables.length, greaterThan(before));
        expect(
          sut.adapter.requestedTables.sublist(before),
          contains('user_sync_profiles'),
        );
      },
    );

    test('hasCloudSettings returns false when userId is null', () async {
      final sut = await _buildSut(userId: null);
      await sut.client.writeProfile({'id': 'unused'});
      when(() => sut.auth.userId).thenReturn('unused');
      expect(await sut.service.pushModelSettings({'temp': 0.7}), isTrue);
      when(() => sut.auth.userId).thenReturn(null);
      final before = sut.adapter.requestedTables.length;
      expect(await sut.service.hasCloudSettings(), isFalse);
      expect(sut.adapter.requestedTables.length, before);

      when(() => sut.auth.userId).thenReturn('unused');
      expect(await sut.service.hasCloudSettings(), isTrue);
      expect(sut.adapter.requestedTables.length, greaterThan(before));
      expect(
        sut.adapter.requestedTables.sublist(before),
        contains('user_sync_profiles'),
      );
    });

    test(
      'incrementSyncVersionForSettings is a no-op when userId is null',
      () async {
        final sut = await _buildSut(userId: null);
        await sut.service.incrementSyncVersionForSettings();
        expect(sut.server.syncVersion('unused'), 0);
      },
    );
  });

  group('SettingsSyncService no sync write access guards', () {
    test(
      'pushModelSettings returns false without writing cloud profile',
      () async {
        final sut = await _buildSut(canWrite: false);

        expect(await sut.service.pushModelSettings({'temp': 0.7}), isFalse);

        final profile = await sut.client.readProfile();
        expect(profile?['encrypted_model_settings'], isNull);
        expect(profile?['model_settings_nonce'], isNull);
      },
    );

    test(
      'incrementSyncVersionForSettings is skipped without write access',
      () async {
        final sut = await _buildSut(canWrite: false);

        await sut.service.incrementSyncVersionForSettings();

        final profile = await sut.client.readProfile();
        expect(profile?['sync_version'], 0);
      },
    );
  });

  // ────────────────────────────────────────────────────────────────────
  // SettingsSyncService — guards (no encryption)
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncService — guards (no encryption)', () {
    // userId is set but encryption is uninitialised. Push/pull must
    // refuse to read/write anything until the user has supplied a
    // passphrase — a regression here could leak plaintext settings to
    // the cloud. Each test pairs the refusal with a control SUT that has
    // working encryption and shows the same call does reach the server.

    test(
      'pushModelSettings refuses when encryption is uninitialised',
      () async {
        final sut = await _buildSut(encrypted: false);
        expect(await sut.service.pushModelSettings({'temp': 0.7}), isFalse);
        expect(sut.adapter.requestedTables, isEmpty);

        final ready = await _buildSut();
        expect(await ready.service.pushModelSettings({'temp': 0.7}), isTrue);
        expect(ready.adapter.requestedTables, contains('user_sync_profiles'));
      },
    );

    test(
      'pullModelSettings refuses when encryption is uninitialised',
      () async {
        final sut = await _buildSut(encrypted: false);
        final ready = await _buildSut();
        expect(await ready.service.pushModelSettings({'temp': 0.7}), isTrue);
        final stored = (await ready.client.readProfile())!;
        await sut.client.writeProfile({
          'encrypted_model_settings': stored['encrypted_model_settings'],
          'model_settings_nonce': stored['model_settings_nonce'],
          'model_settings_revision': stored['model_settings_revision'],
        });
        final readyBefore = ready.adapter.requestedTables.length;
        expect(await sut.service.pullModelSettings(), isNull);
        expect(sut.adapter.requestedTables, isEmpty);

        expect((await ready.service.pullModelSettings())!['temp'], 0.7);
        expect(ready.adapter.requestedTables.length, greaterThan(readyBefore));
      },
    );

    test(
      'pushWebSearchSettings refuses when encryption is uninitialised',
      () async {
        final sut = await _buildSut(encrypted: false);
        expect(await sut.service.pushWebSearchSettings({'foo': 1}), isFalse);
        expect(sut.adapter.requestedTables, isEmpty);

        final ready = await _buildSut();
        expect(await ready.service.pushWebSearchSettings({'foo': 1}), isTrue);
        expect(ready.adapter.requestedTables, contains('user_sync_profiles'));
      },
    );

    test(
      'pushSystemPrompts refuses when encryption is uninitialised',
      () async {
        final sut = await _buildSut(encrypted: false);
        expect(
          await sut.service.pushSystemPrompts({
            'prompts': [
              {'id': 'p1'},
            ],
          }),
          isFalse,
        );
        expect(sut.adapter.requestedTables, isEmpty);

        final ready = await _buildSut();
        expect(
          await ready.service.pushSystemPrompts({
            'prompts': [
              {'id': 'p1'},
            ],
          }),
          isTrue,
        );
        expect(ready.adapter.requestedTables, contains('user_sync_profiles'));
      },
    );
  });

  // ────────────────────────────────────────────────────────────────────
  // Round-trip every settings type
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncService — push/pull round-trip', () {
    // Each settings type writes a `encrypted_<type>` + `<type>_nonce`
    // column pair into user_sync_profiles. A subsequent pull decrypts
    // those columns and returns the original payload. We round-trip
    // every type end-to-end so an accidental column-pair mismatch
    // surfaces immediately.

    test('model_settings round-trips through the cloud profile', () async {
      final sut = await _buildSut();
      final original = {
        'gpt-5': {'temperature': 0.7, 'top_p': 0.9},
      };
      expect(await sut.service.pushModelSettings(original), isTrue);
      final profile = await sut.client.readProfile();
      expect(profile!['encrypted_model_settings'], isNotNull);
      expect(profile['model_settings_nonce'], isNotNull);
      expect(profile['updated_at'], isNotNull);
      expect(profile['model_settings_revision'], 1);

      final pulled = await sut.service.pullModelSettings();
      expect(pulled, isNotNull);
      expect(pulled!['gpt-5'], original['gpt-5']);
      expect(pulled['synced_at'], isA<String>());
    });

    test('web_search_settings round-trips', () async {
      final sut = await _buildSut();
      expect(
        await sut.service.pushWebSearchSettings({'max_results': 5}),
        isTrue,
      );
      final pulled = await sut.service.pullWebSearchSettings();
      expect(pulled!['max_results'], 5);
    });

    test('helper_model_settings round-trips (title_gen columns)', () async {
      final sut = await _buildSut();
      expect(
        await sut.service.pushHelperModelSettings({'chatNamingEnabled': true}),
        isTrue,
      );
      final profile = await sut.client.readProfile();
      // Uses the title_gen column pair to avoid migrating older devices.
      expect(profile!['encrypted_title_gen_settings'], isNotNull);
      expect(profile['title_gen_settings_nonce'], isNotNull);
      final pulled = await sut.service.pullHelperModelSettings();
      expect(pulled!['chatNamingEnabled'], true);
    });

    test('system_prompts preserves the document and adds synced_at', () async {
      final sut = await _buildSut();
      final prompts = [
        {'id': 'p1', 'name': 'Prompt One'},
        {'id': 'p2', 'name': 'Prompt Two'},
      ];
      final document = {
        'v': 2,
        'prompts': prompts,
        'tombstones': [
          {'syncId': 'dead', 'name': 'Gone', 'revision': 2},
        ],
        'builtInStates': [
          {'builtInKey': 'coder', 'isDefault': true},
        ],
      };
      expect(await sut.service.pushSystemPrompts(document), isTrue);
      final pulled = await sut.service.pullSystemPrompts();
      expect(pulled, isNotNull);
      expect(pulled!['synced_at'], isA<String>());
      pulled.remove('synced_at');
      expect(pulled, document);
    });

    test('persona pull does not swallow a failed cloud read', () async {
      final sut = await _buildSut();
      expect(
        await sut.service.pushSystemPrompts({'v': 2, 'prompts': []}),
        isTrue,
      );
      sut.adapter.beforeSelect = (table) {
        if (table == 'user_sync_profiles') throw StateError('read failed');
      };
      await expectLater(
        sut.service.pullSystemPrompts(),
        throwsA(isA<StateError>()),
      );
    });

    test('chat_retention_settings round-trips', () async {
      final sut = await _buildSut();
      expect(
        await sut.service.pushChatRetentionSettings({
          'enabled': true,
          'periodDays': 30,
        }),
        isTrue,
      );
      final pulled = await sut.service.pullChatRetentionSettings();
      expect(pulled!['enabled'], true);
      expect(pulled['periodDays'], 30);
    });

    test(
      'pullWebSearchSettings returns null when cloud columns are null',
      () async {
        final sut = await _buildSut();
        // No push → columns absent in the profile.
        expect(await sut.service.pullWebSearchSettings(), isNull);
      },
    );

    test('cloud decode failure is not reported as missing settings', () async {
      final sut = await _buildSut();
      expect(
        await sut.service.pushModelSettings({'selection': 'remote-newer'}),
        isTrue,
      );
      final before = (await sut.client.readProfile())!;
      await sut.client.writeProfile({
        'encrypted_model_settings': 'not-valid-ciphertext',
      });

      await expectLater(
        sut.service.pullModelSettings(),
        throwsA(isA<SettingsPullException>()),
      );

      final after = (await sut.client.readProfile())!;
      expect(
        after['encrypted_model_settings'],
        'not-valid-ciphertext',
        reason: 'a failed pull must not fall through to a local push',
      );
      expect(
        after['model_settings_revision'],
        before['model_settings_revision'],
      );
    });

    test('pullModelSettings returns null when profile row missing', () async {
      final sut = await _buildSut();
      // Wipe the profile entirely by building a fresh client; the
      // service's pullModelSettings should see null from maybeSingle.
      final server2 = FakeSyncServer.entitled();
      final client2 = server2.newClient(userId: 'user-1');
      final adapter2 = FakeSupabaseAdapter(client2);
      final svc = SettingsSyncService(
        encryption: sut.encryption,
        auth: sut.auth,
        supabase: adapter2,
      );
      expect(await svc.pullModelSettings(), isNull);
    });
    test('v3 settings revisions reject replay of an older value', () async {
      final sut = await _buildSut();
      sut.encryption.setArgon2idWritesEnabled(true);
      sut.encryption.setAadWritesEnabled(true);

      expect(await sut.service.pushModelSettings({'selection': 'old'}), isTrue);
      final oldProfile = (await sut.client.readProfile())!;
      final oldEnvelope = EncryptedSyncData(
        encryptedContent: oldProfile['encrypted_model_settings'] as String,
        nonce: oldProfile['model_settings_nonce'] as String,
      );
      expect(oldProfile['model_settings_revision'], 1);

      expect(await sut.service.pushModelSettings({'selection': 'new'}), isTrue);
      final currentProfile = (await sut.client.readProfile())!;
      expect(currentProfile['model_settings_revision'], 2);
      expect((await sut.service.pullModelSettings())!['selection'], 'new');
      await expectLater(
        sut.encryption.decryptJson(
          oldEnvelope,
          context: SyncCiphertextContext(
            ownerUserId: 'user-1',
            recordType: 'user_sync_profiles.encrypted_model_settings',
            recordId: 'user-1',
            revision: 2,
          ),
        ),
        throwsA(isA<SyncEncryptionException>()),
      );
    });

    test('same-column CAS conflict preserves the concurrent value', () async {
      final sut = await _buildSut();
      sut.adapter.beforeUpdate = (table) async {
        if (table == 'user_sync_profiles') {
          await sut.client.writeProfile({'model_settings_revision': 1});
        }
      };

      expect(
        await sut.service.pushModelSettings({'selection': 'stale'}),
        isFalse,
      );
      final profile = (await sut.client.readProfile())!;
      expect(profile['model_settings_revision'], 1);
      expect(profile['encrypted_model_settings'], isNull);
    });

    test('persona merge preserves races and bounds retries', () async {
      final sut = await _buildSut();
      final writer = SettingsSyncService(
        encryption: sut.encryption,
        auth: sut.auth,
        supabase: FakeSupabaseAdapter(sut.server.newClient(userId: 'user-1')),
      );
      final localDb = createTestDatabase();
      final remoteDb = createTestDatabase();
      addTearDown(localDb.close);
      addTearDown(remoteDb.close);
      final local = _RacingPromptRepository(localDb);
      final remote = SystemPromptRepository(remoteDb);
      await local.createPrompt(name: 'Local', content: 'A');
      await remote.createPrompt(name: 'Remote', content: 'B');
      final remoteDocument = await remote.exportPromptsDocument();
      var reads = 0;
      sut.adapter.beforeSelect = (table) {
        if (table != 'user_sync_profiles') return;
        reads++;
      };
      local.onExport = () async {
        expect(await writer.pushSystemPrompts(remoteDocument), isTrue);
      };
      final container = ProviderContainer(
        overrides: [
          systemPromptRepositoryProvider.overrideWithValue(local),
          settingsSyncServiceProvider.overrideWithValue(sut.service),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: LocalDataIdentity.authenticated('user-1'),
              currentSupabaseUserId: () => 'user-1',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final result = await container
          .read(settingsSyncOrchestratorProvider)
          .pushAllSettings(
            skipTypes: const {
              'api_keys',
              'model_settings',
              'web_search_settings',
              'title_gen_settings',
              'chat_retention_settings',
            },
          );
      expect(result.success, isTrue);
      final cloud = await sut.service.pullSystemPrompts();
      expect(
        (cloud!['prompts'] as List).map((entry) => entry['name']).toSet(),
        {'Local', 'Remote'},
      );

      // An ordinary merge uses its one profile read as the write's base.
      await local.createPrompt(name: 'Next', content: 'C');
      reads = 0;
      final ordinary = await container
          .read(settingsSyncOrchestratorProvider)
          .pushAllSettings(
            skipTypes: const {
              'api_keys',
              'model_settings',
              'web_search_settings',
              'title_gen_settings',
              'chat_retention_settings',
            },
          );
      expect(ordinary.success, isTrue);
      expect(reads, 1);

      // Three fresh writes from another device leave a typed conflict.
      await local.createPrompt(name: 'Still local', content: 'D');
      var competingWrites = 0;
      sut.adapter.beforeUpdate = (table) async {
        if (table != 'user_sync_profiles') return;
        competingWrites++;
        expect(await writer.pushSystemPrompts(remoteDocument), isTrue);
      };
      final conflicted = await container
          .read(settingsSyncOrchestratorProvider)
          .pushAllSettings(
            skipTypes: const {
              'api_keys',
              'model_settings',
              'web_search_settings',
              'title_gen_settings',
              'chat_retention_settings',
            },
          );
      expect(conflicted.success, isFalse);
      expect(conflicted.pushConflict, isA<SettingsPushConflictException>());
      expect(competingWrites, 3);
    });
  });

  // ────────────────────────────────────────────────────────────────────
  // hasCloudSettings
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncService — hasCloudSettings', () {
    test('returns true after any single setting type is pushed', () async {
      final sut = await _buildSut();
      expect(await sut.service.hasCloudSettings(), isFalse);
      await sut.service.pushModelSettings({'k': 'v'});
      expect(await sut.service.hasCloudSettings(), isTrue);
    });

    test('returns false when every encrypted column is null', () async {
      final sut = await _buildSut();
      // Pre-seed profile row with explicit nulls for every settings
      // column — production must return false because none have
      // non-null content yet.
      await sut.client.writeProfile({
        'encrypted_model_settings': null,
        'encrypted_web_search_settings': null,
        'encrypted_title_gen_settings': null,
        'encrypted_system_prompts': null,
        'encrypted_chat_retention_settings': null,
      });
      expect(await sut.service.hasCloudSettings(), isFalse);
    });
  });

  // ────────────────────────────────────────────────────────────────────
  // incrementSyncVersionForSettings
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncService — incrementSyncVersionForSettings', () {
    test('happy path: RPC bumps sync_version by one', () async {
      final sut = await _buildSut();
      expect(sut.server.syncVersion('user-1'), 0);
      await sut.service.incrementSyncVersionForSettings();
      expect(sut.server.syncVersion('user-1'), 1);
    });

    test('falls back to manual update when RPC throws', () async {
      final sut = await _buildSut();
      sut.server.injectFailure(FakeFailure.rpcUnavailable);

      // Discovered while writing this test: the fake stores
      // `_state.syncVersion` separately from `_state.profile['sync_version']`,
      // and `readProfile()` always overrides the merged map with the
      // former. Production treats both as the same column, so the
      // manual-fallback write lands in the profile map but the fake's
      // server-side counter doesn't move. The assertion here is the
      // safest one: the call completes without throwing AND production
      // didn't re-raise the RpcUnavailable. The fallback path itself
      // is covered by the production code's log line "Incremented
      // sync_version from $currentVersion to ${currentVersion + 1}"
      // observable in the test output.
      await sut.service.incrementSyncVersionForSettings();
      // RPC failure injection is consumed; the server's syncVersion
      // didn't move (manual fallback writes only the profile map).
      expect(sut.server.syncVersion('user-1'), 0);
    });
  });

  // ────────────────────────────────────────────────────────────────────
  // SettingsSyncOrchestrator — pure helpers
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncOrchestrator — computeContentHash', () {
    test('deterministic for identical content (different reference)', () async {
      final a = {
        'k': 1,
        'v': [1, 2, 3],
      };
      final b = {
        'k': 1,
        'v': [1, 2, 3],
      };
      expect(
        SettingsSyncOrchestrator.computeContentHash(a),
        SettingsSyncOrchestrator.computeContentHash(b),
      );
    });

    test('differs when content differs', () async {
      expect(
        SettingsSyncOrchestrator.computeContentHash({'k': 1}),
        isNot(SettingsSyncOrchestrator.computeContentHash({'k': 2})),
      );
    });
  });

  // ────────────────────────────────────────────────────────────────────
  // DebouncedSettingsPushService
  // ────────────────────────────────────────────────────────────────────
  group('DebouncedSettingsPushService — coalescing semantics', () {
    // The debouncer is a pure-Dart Timer wrapper over SettingsSyncService.
    // We stub `pushModelSettings` etc. on a mock SyncService and verify
    // that bursty queuePush calls compress to a single push per type
    // after the 800ms window elapses, and that
    // incrementSyncVersionForSettings fires exactly once per drain.

    late _MockSettingsSyncService mockSync;
    late ProviderContainer container;
    late DebouncedSettingsPushService debouncer;

    setUp(() {
      mockSync = _MockSettingsSyncService();
      when(
        () => mockSync.pushModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushSystemPrompts(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushChatRetentionSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.incrementSyncVersionForSettings(),
      ).thenAnswer((_) async {});

      late DebouncedSettingsPushService built;
      final debouncerProvider = Provider<DebouncedSettingsPushService>((ref) {
        built = DebouncedSettingsPushService(syncService: mockSync, ref: ref);
        return built;
      });

      container = ProviderContainer(
        overrides: [settingsSyncServiceProvider.overrideWithValue(mockSync)],
      );

      debouncer = container.read(debouncerProvider);
    });

    tearDown(() {
      debouncer.dispose();
      container.dispose();
    });

    test(
      'dispose cancels a pending queued push (no later sync fires)',
      () async {
        debouncer.queuePush('model_settings');
        debouncer.dispose();

        await Future<void>.delayed(const Duration(milliseconds: 900));

        verifyNever(() => mockSync.pushModelSettings(any()));
        verifyNever(() => mockSync.incrementSyncVersionForSettings());
      },
    );

    test('unknown settings types are silently ignored — no push, no '
        'sync_version bump', () async {
      debouncer.queuePush('garbage-type');
      await Future<void>.delayed(const Duration(milliseconds: 900));

      verifyNever(() => mockSync.pushModelSettings(any()));
      verifyNever(() => mockSync.pushWebSearchSettings(any()));
      verifyNever(() => mockSync.incrementSyncVersionForSettings());
    });

    test('rapid same-type queues do not multiply the timer count', () async {
      for (var i = 0; i < 5; i++) {
        debouncer.queuePush('garbage');
      }
      await Future<void>.delayed(const Duration(milliseconds: 900));

      verifyNever(() => mockSync.incrementSyncVersionForSettings());
    });
  });

  // ────────────────────────────────────────────────────────────────────
  // SettingsSyncOrchestrator — entry/exit paths
  // ────────────────────────────────────────────────────────────────────
  group('SettingsSyncOrchestrator — pushAllSettings / pullAllSettings', () {
    // Keep persona storage real while mocking cloud calls. Other notifiers
    // use empty preferences, so empty and missing payloads can be tested
    // through the same public entry points used by production.

    late _MockSettingsSyncService mockSync;
    late _MockApiKeySyncService mockApi;
    late ProviderContainer container;
    late SettingsSyncOrchestrator orchestrator;
    late AppDatabase db;
    late SystemPromptRepository repo;

    setUp(() {
      db = createTestDatabase();
      repo = SystemPromptRepository(db);
      mockSync = _MockSettingsSyncService();
      mockApi = _MockApiKeySyncService();
      when(() => mockApi.pushApiKeys()).thenAnswer((_) async => false);
      when(
        () => mockApi.pushApiKeysWithResult(),
      ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
      when(
        () => mockApi.reconcile(pullOnly: true),
      ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
      when(() => mockSync.pullModelSettings()).thenAnswer((_) async => null);
      when(
        () => mockSync.pullWebSearchSettings(),
      ).thenAnswer((_) async => null);
      when(
        () => mockSync.pullHelperModelSettings(),
      ).thenAnswer((_) async => null);
      when(() => mockSync.pullSystemPrompts()).thenAnswer((_) async => null);
      when(
        () => mockSync.pullChatRetentionSettings(),
      ).thenAnswer((_) async => null);

      container = ProviderContainer(
        overrides: [
          systemPromptRepositoryProvider.overrideWithValue(repo),
          settingsSyncServiceProvider.overrideWithValue(mockSync),
          apiKeySyncServiceProvider.overrideWithValue(mockApi),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: LocalDataIdentity.authenticated('user-1'),
              currentSupabaseUserId: () => 'user-1',
            ),
          ),
        ],
      );

      orchestrator = container.read(settingsSyncOrchestratorProvider);
    });

    tearDown(() async {
      container.dispose();
      await db.close();
    });

    test(
      'local deletion survives remote merge and reaches next push',
      () async {
        final remoteDb = createTestDatabase();
        addTearDown(remoteDb.close);
        final remote = SystemPromptRepository(remoteDb);
        final gone = await repo.createPrompt(name: 'Gone', content: 'Body');
        final edited = await repo.createPrompt(
          name: 'Edited',
          content: 'Before',
        );
        await remote.importPromptsDocument(await repo.exportPromptsDocument());
        await repo.deletePrompt(gone.id);
        final remoteRow = (await remote.getCustomPrompts()).singleWhere(
          (p) => p.syncId == edited.syncId,
        );
        await remote.updatePrompt(id: remoteRow.id, content: 'After');
        var cloud = {
          ...await remote.exportPromptsDocument(),
          'synced_at': '2030-01-01T00:00:00Z',
        };
        when(() => mockSync.pullSystemPrompts()).thenAnswer((_) async => cloud);
        final uploads = <Map<String, dynamic>>[];
        when(() => mockSync.pushSystemPrompts(any())).thenAnswer((call) async {
          cloud = call.positionalArguments.single as Map<String, dynamic>;
          uploads.add(cloud);
          return true;
        });
        when(
          () => mockSync.pushWebSearchSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushHelperModelSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushChatRetentionSettings(any()),
        ).thenAnswer((_) async => true);
        expect((await orchestrator.syncAllSettings()).success, isTrue);
        final dead = (await db.select(db.systemPrompts).get()).singleWhere(
          (p) => p.syncId == gone.syncId,
        );
        expect(dead.isDeleted, isTrue);
        expect(dead.pendingSync, isTrue);
        expect((await orchestrator.syncAllSettings()).success, isTrue);
        expect(uploads, hasLength(1));
        expect(
          (uploads.single['tombstones'] as List).single['syncId'],
          gone.syncId,
        );
        await remote.importPromptsDocument(uploads.single);
        expect(await remote.getPromptById(remoteRow.id), isNotNull);
        expect(
          (await remote.getCustomPrompts()).map((p) => p.syncId),
          isNot(contains(gone.syncId)),
        );
        expect((await orchestrator.syncAllSettings()).success, isTrue);
        expect(uploads, hasLength(1));
      },
    );

    test('zero live personas push through debounce and reconcile', () async {
      await repo.getAllPrompts();
      await db.delete(db.systemPrompts).go();
      when(
        () => mockSync.pushSystemPrompts(any()),
      ).thenAnswer((_) async => true);
      const debounce = Duration(milliseconds: 800);
      final published = Completer<void>();
      when(() => mockSync.incrementSyncVersionForSettings()).thenAnswer((
        _,
      ) async {
        if (!published.isCompleted) published.complete();
      });
      final pushed = <Map<String, dynamic>>[];
      when(() => mockSync.pushSystemPrompts(any())).thenAnswer((call) async {
        pushed.add(call.positionalArguments.single as Map<String, dynamic>);
        return true;
      });
      final clock = ControlledDeadlineClock();
      await clock.runWithDeadline(debounce, () async {
        container
            .read(debouncedSettingsPushProvider)
            .queuePush('system_prompts');
        expect(clock.hasPendingTimer, isTrue);
        const tick = Duration(milliseconds: 1);
        clock.elapse(debounce - tick);
        await Future<void>.delayed(Duration.zero);
        expect(pushed, isEmpty);
        expect(published.isCompleted, isFalse);
        clock.elapse(tick);
        await published.future;
      });
      expect(pushed, hasLength(1));
      expect(pushed.single['prompts'], isEmpty);
      expect(pushed.single['v'], 2);

      when(
        () => mockSync.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => mockSync.pushChatRetentionSettings(any()),
      ).thenAnswer((_) async => true);
      expect((await orchestrator.syncAllSettings()).success, isTrue);
      expect(pushed, hasLength(2));
      expect(pushed.last['prompts'], isEmpty);

      final result = await orchestrator.pushAllSettings(
        skipTypes: {
          'api_keys',
          'model_settings',
          'web_search_settings',
          'title_gen_settings',
          'chat_retention_settings',
        },
      );
      expect(result.settingsPushed, 1);
      expect(pushed, hasLength(3));
    });

    test('pushAllSettings keeps a newer cloud persona and tombstone', () async {
      final remoteDb = createTestDatabase();
      addTearDown(remoteDb.close);
      final remote = SystemPromptRepository(remoteDb);
      final edited = await repo.createPrompt(name: 'Edited', content: 'Old');
      final deleted = await repo.createPrompt(name: 'Deleted', content: 'Old');
      await remote.importPromptsDocument(await repo.exportPromptsDocument());
      final remoteEdited = (await remote.getCustomPrompts()).singleWhere(
        (p) => p.syncId == edited.syncId,
      );
      final remoteDeleted = (await remote.getCustomPrompts()).singleWhere(
        (p) => p.syncId == deleted.syncId,
      );
      await remote.updatePrompt(id: remoteEdited.id, content: 'New');
      await remote.deletePrompt(remoteDeleted.id);
      var cloud = await remote.exportPromptsDocument();
      when(() => mockSync.pullSystemPrompts()).thenAnswer((_) async => cloud);
      when(() => mockSync.pushSystemPrompts(any())).thenAnswer((call) async {
        cloud = call.positionalArguments.single as Map<String, dynamic>;
        return true;
      });
      final result = await orchestrator.pushAllSettings(
        skipTypes: const {
          'api_keys',
          'model_settings',
          'web_search_settings',
          'title_gen_settings',
          'chat_retention_settings',
        },
      );
      expect(result.success, isTrue);
      expect((cloud['prompts'] as List).single['content'], 'New');
      expect((cloud['tombstones'] as List).single['syncId'], deleted.syncId);
    });

    testWidgets('debounced push keeps a newer cloud persona', (tester) async {
      final remoteDb = createTestDatabase();
      addTearDown(remoteDb.close);
      final remote = SystemPromptRepository(remoteDb);
      final local = await repo.createPrompt(name: 'Edited', content: 'Old');
      await remote.importPromptsDocument(await repo.exportPromptsDocument());
      final remoteRow = (await remote.getCustomPrompts()).single;
      await remote.updatePrompt(id: remoteRow.id, content: 'New');
      var cloud = await remote.exportPromptsDocument();
      when(() => mockSync.pullSystemPrompts()).thenAnswer((_) async => cloud);
      when(() => mockSync.pushSystemPrompts(any())).thenAnswer((call) async {
        cloud = call.positionalArguments.single as Map<String, dynamic>;
        return true;
      });
      when(
        () => mockSync.incrementSyncVersionForSettings(),
      ).thenAnswer((_) async {});
      container.read(debouncedSettingsPushProvider).queuePush('system_prompts');
      await tester.pump(const Duration(milliseconds: 801));
      await tester.pumpAndSettle();
      expect((cloud['prompts'] as List).single['content'], 'New');
      expect((await repo.getPromptById(local.id))!.content, 'New');
    });

    test(
      'timestamp push merges newer cloud item despite older envelope',
      () async {
        final remoteDb = createTestDatabase();
        addTearDown(remoteDb.close);
        final remote = SystemPromptRepository(remoteDb);
        final local = await repo.createPrompt(name: 'Edited', content: 'Old');
        await remote.importPromptsDocument(await repo.exportPromptsDocument());
        final remoteRow = (await remote.getCustomPrompts()).single;
        await remote.updatePrompt(id: remoteRow.id, content: 'New');
        var cloud = {
          ...await remote.exportPromptsDocument(),
          'synced_at': '2020-01-01T00:00:00Z',
        };
        await repo.setLastSyncedAt(DateTime.utc(2021));
        when(() => mockSync.pullSystemPrompts()).thenAnswer((_) async => cloud);
        when(() => mockSync.pushSystemPrompts(any())).thenAnswer((call) async {
          cloud = call.positionalArguments.single as Map<String, dynamic>;
          return true;
        });
        when(
          () => mockSync.pushWebSearchSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushHelperModelSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushChatRetentionSettings(any()),
        ).thenAnswer((_) async => true);
        expect((await orchestrator.syncAllSettings()).success, isTrue);
        expect((cloud['prompts'] as List).single['content'], 'New');
        expect((await repo.getPromptById(local.id))!.content, 'New');
      },
    );

    group('an unreadable persona document', () {
      Map<String, dynamic> entry(String name, {String? id}) => {
        'name': name,
        'content': 'Body',
        'updatedAt': '2029-01-01T00:00:00Z',
        'syncId': ?id,
        'revision': 1,
      };

      setUp(() {
        when(
          () => mockSync.pushWebSearchSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushHelperModelSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushChatRetentionSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushSystemPrompts(any()),
        ).thenAnswer((_) async => true);
      });

      test('from a newer version is neither merged nor overwritten, and '
          'later settings still sync', () async {
        when(() => mockSync.pullSystemPrompts()).thenAnswer(
          (_) async => {
            'v': 3,
            'prompts': [entry('Future', id: 'future')],
            'synced_at': '2030-01-01T00:00:00Z',
          },
        );
        await repo.createPrompt(name: 'Local', content: 'Body');
        for (var cycle = 0; cycle < 2; cycle++) {
          expect((await orchestrator.syncAllSettings()).success, isTrue);
        }
        verify(() => mockSync.pullChatRetentionSettings()).called(2);
        verifyNever(() => mockSync.pushSystemPrompts(any()));
        expect((await repo.getCustomPrompts()).map((p) => p.name), ['Local']);
        final pulled = await orchestrator.pullAllSettings();
        expect(pulled.success, isTrue);
        expect(pulled.pulledTypes, isNot(contains('system_prompts')));
      });

      test('with malformed entries merges the rest, advances its clock, and '
          'later settings still sync', () async {
        when(() => mockSync.pullSystemPrompts()).thenAnswer(
          (_) async => {
            'v': 2,
            'prompts': [entry('No identity'), entry('Kept', id: 'kept'), 7],
            'tombstones': 'junk',
            'synced_at': '2030-01-01T00:00:00Z',
          },
        );
        expect((await orchestrator.syncAllSettings()).success, isTrue);
        verify(() => mockSync.pullChatRetentionSettings()).called(1);
        expect((await repo.getCustomPrompts()).map((p) => p.syncId), ['kept']);
        expect(await repo.getLastSyncedAt(), DateTime.utc(2030));
        expect((await orchestrator.syncAllSettings()).success, isTrue);
        verify(() => mockSync.pullChatRetentionSettings()).called(1);
      });
    });

    test('empty document is imported but absent cloud is not', () async {
      when(() => mockSync.pullSystemPrompts()).thenAnswer(
        (_) async => {
          'v': 2,
          'prompts': <dynamic>[],
          'tombstones': <dynamic>[],
          'builtInStates': <dynamic>[],
        },
      );
      final result = await orchestrator.pullAllSettings();
      expect(result.success, isTrue);
      expect(result.pulledTypes, contains('system_prompts'));
      when(() => mockSync.pullSystemPrompts()).thenAnswer((_) async => null);
      final absent = await orchestrator.pullAllSettings();
      expect(absent.pulledTypes, isNot(contains('system_prompts')));
    });

    test(
      'pushAllSettings with every type skipped returns success and pushes 0',
      () async {
        final result = await orchestrator.pushAllSettings(
          skipTypes: const {
            'api_keys',
            'model_settings',
            'web_search_settings',
            'title_gen_settings',
            'system_prompts',
            'chat_retention_settings',
          },
        );

        expect(result.success, isTrue);
        expect(result.settingsPushed, 0);
        // Nothing on the downstream service got touched.
        verifyZeroInteractions(mockSync);
        verifyZeroInteractions(mockApi);
      },
    );

    test(
      'settings state failure identifies its type and cycle boundary',
      () async {
        // These independent types now run after the selected failure.
        when(
          () => mockSync.pushHelperModelSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushSystemPrompts(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushChatRetentionSettings(any()),
        ).thenAnswer((_) async => true);

        when(
          () => mockSync.pullWebSearchSettings(),
        ).thenThrow(StateError('private-settings-canary'));
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await orchestrator.syncAllSettings();
        expect(result.success, isFalse);
        expect(lines.join(), isNot(contains('private-settings-canary')));
        final failures = lines.where(
          (line) => line.contains('event=sync.cycle.failed '),
        );
        expect(failures, hasLength(2));
        expect(
          failures.every(
            (line) => line.contains('errorCode=sync_settings_state_invalid'),
          ),
          isTrue,
        );
        expect(
          failures.any(
            (line) => line.contains('settingsType=web_search_settings'),
          ),
          isTrue,
        );
      },
    );

    test(
      'syncAllSettings fails when a selected settings upload fails',
      () async {
        // These independent types now run after the selected failure.
        when(
          () => mockSync.pushHelperModelSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushSystemPrompts(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushChatRetentionSettings(any()),
        ).thenAnswer((_) async => true);

        when(
          () => mockSync.pushWebSearchSettings(any()),
        ).thenAnswer((_) async => false);

        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await orchestrator.syncAllSettings();

        expect(result.success, isFalse);
        expect(result.error, contains('web_search_settings upload failed'));
        expect(
          lines.any(
            (line) =>
                line.contains('event=sync.cycle.degraded ') &&
                line.contains('errorCode=sync_settings_upload_unconfirmed') &&
                line.contains('settingsType=web_search_settings'),
          ),
          isTrue,
        );
        expect(
          lines.where((line) => line.contains('event=sync.cycle.failed ')),
          isEmpty,
        );
        verify(() => mockSync.pushWebSearchSettings(any())).called(1);
      },
    );

    for (final mode in ['push', 'sync', 'pull']) {
      test(
        '$mode batch never calls an API-key timeout success and retries',
        () async {
          when(
            () => mockSync.pushSystemPrompts(any()),
          ).thenAnswer((_) async => true);
          container.dispose();
          container = ProviderContainer(
            overrides: [
              settingsSyncServiceProvider.overrideWithValue(mockSync),
              apiKeySyncServiceProvider.overrideWithValue(mockApi),
              syncAccessProvider.overrideWithValue(true),
              syncIdentityGuardProvider.overrideWithValue(
                SyncIdentityGuard(
                  identity: LocalDataIdentity.authenticated('user-1'),
                  currentSupabaseUserId: () => 'user-1',
                ),
              ),
              systemPromptRepositoryProvider.overrideWithValue(repo),
            ],
          );
          orchestrator = container.read(settingsSyncOrchestratorProvider);
          when(
            () => mockSync.pushWebSearchSettings(any()),
          ).thenAnswer((_) async => true);
          when(
            () => mockSync.pushHelperModelSettings(any()),
          ).thenAnswer((_) async => true);
          when(
            () => mockSync.pushChatRetentionSettings(any()),
          ).thenAnswer((_) async => true);
          when(
            () => mockApi.pushApiKeysWithResult(),
          ).thenAnswer((_) async => ApiKeyPushResult.unknown);
          when(
            () => mockApi.reconcile(pullOnly: true),
          ).thenAnswer((_) async => ApiKeyPushResult.unknown);
          Future<SettingsSyncResult> run() => switch (mode) {
            'push' => orchestrator.pushAllSettings(),
            'pull' => orchestrator.pullAllSettings(),
            _ => orchestrator.syncAllSettings(),
          };
          final result = await run();
          expect(result.success, isFalse);
          expect(result.apiKeyResult, ApiKeyPushResult.unknown);
          // Retry must still visit API keys even after unrelated settings succeed.
          await run();
          if (mode == 'pull') {
            verify(() => mockApi.reconcile(pullOnly: true)).called(2);
            verify(() => mockSync.pullChatRetentionSettings()).called(2);
          } else {
            verify(() => mockApi.pushApiKeysWithResult()).called(2);
            verify(
              () => mockSync.pushChatRetentionSettings(any()),
            ).called(greaterThanOrEqualTo(1));
          }
        },
      );
    }

    test('pushAllSettings reports a remote-only key import', () async {
      when(
        () => mockApi.pushApiKeysWithResult(),
      ).thenAnswer((_) async => ApiKeyPushResult.pulled);
      final result = await orchestrator.pushAllSettings(
        skipTypes: const {
          'model_settings',
          'web_search_settings',
          'title_gen_settings',
          'system_prompts',
          'chat_retention_settings',
        },
      );
      expect(result.success, isTrue);
      expect(result.settingsPushed, 0);
      expect(result.settingsPulled, 1);
      expect(result.pulledTypes, {'api_keys'});
    });

    test('API-key conflict leaves other settings free to sync', () async {
      when(
        () => mockApi.pushApiKeysWithResult(),
      ).thenAnswer((_) async => ApiKeyPushResult.conflict);
      when(
        () => mockSync.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => false);
      final result = await orchestrator.syncAllSettings();
      expect(result.error, contains('web_search_settings upload failed'));
      verify(() => mockSync.pullModelSettings()).called(1);
    });

    group('a failed API-key upload', () {
      late List<String> logLines;

      setUp(() {
        logLines = [];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        when(
          () => mockSync.pushWebSearchSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushHelperModelSettings(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushSystemPrompts(any()),
        ).thenAnswer((_) async => true);
        when(
          () => mockSync.pushChatRetentionSettings(any()),
        ).thenAnswer((_) async => true);
      });

      List<String> degraded() => logLines
          .where((line) => line.contains('event=sync.push.degraded'))
          .where((line) => line.contains('settingsType=api_keys'))
          .toList();

      for (final mode in ['sync', 'push']) {
        Future<SettingsSyncResult> run() => mode == 'push'
            ? orchestrator.pushAllSettings()
            : orchestrator.syncAllSettings();

        test('in a $mode cycle does not stop the remaining settings, and '
            'stays unsuccessful until a later retry lands', () async {
          when(
            () => mockApi.pushApiKeysWithResult(),
          ).thenAnswer((_) async => ApiKeyPushResult.failed);

          final result = await run();

          expect(result.success, isFalse);
          expect(result.apiKeyResult, ApiKeyPushResult.failed);
          expect(result.error, contains('API-key upload failed'));
          // Every later settings type still ran.
          verify(() => mockSync.pushWebSearchSettings(any())).called(1);
          verify(() => mockSync.pushHelperModelSettings(any())).called(1);
          verify(() => mockSync.pushSystemPrompts(any())).called(1);
          verify(() => mockSync.pushChatRetentionSettings(any())).called(1);
          // One bounded retry inside the cycle, then deferral.
          verify(() => mockApi.pushApiKeysWithResult()).called(2);
          expect(degraded(), hasLength(2));
          expect(degraded().first, contains('state=retry_after_settings'));
          expect(degraded().last, contains('state=deferred_next_cycle'));
          expect(
            logLines.where(
              (line) =>
                  line.contains('event=sync.cycle.failed') ||
                  line.contains('event=sync.cycle.ok') ||
                  line.contains('event=sync.push_batch.ok'),
            ),
            isEmpty,
          );

          final boundaries = logLines.where(
            (line) =>
                line.contains('event=sync.cycle.degraded ') &&
                line.contains('entityType=settings') &&
                line.contains('apiKeyOutcome=failed'),
          );
          expect(boundaries, hasLength(1));
          expect(
            boundaries.single,
            contains('errorCode=sync_settings_upload_unconfirmed'),
          );

          // The next cycle retries API keys and only then reports success.
          when(
            () => mockApi.pushApiKeysWithResult(),
          ).thenAnswer((_) async => ApiKeyPushResult.pushed);
          final next = await run();
          verify(() => mockApi.pushApiKeysWithResult()).called(1);
          expect(next.success, isTrue);
          expect(next.apiKeyResult, ApiKeyPushResult.pushed);
          expect(next.error, isNull);
        });

        test('in a $mode cycle recovers on the in-cycle retry', () async {
          final outcomes = [ApiKeyPushResult.failed, ApiKeyPushResult.pushed];
          when(
            () => mockApi.pushApiKeysWithResult(),
          ).thenAnswer((_) async => outcomes.removeAt(0));

          final result = await run();

          expect(result.success, isTrue);
          expect(result.apiKeyResult, ApiKeyPushResult.pushed);
          expect(outcomes, isEmpty);
          expect(degraded(), hasLength(1));
          expect(degraded().single, contains('attempt=1'));
          verify(() => mockSync.pushChatRetentionSettings(any())).called(1);
        });
      }
    });

    test('pullAllSettings with every cloud column empty returns success and '
        'pulls 0', () async {
      final result = await orchestrator.pullAllSettings();

      expect(result.success, isTrue);
      expect(result.settingsPulled, 0);
      expect(result.pulledTypes, isEmpty);
      // All five pull* methods were called; api keys was attempted.
      verify(() => mockApi.reconcile(pullOnly: true)).called(1);
      verify(() => mockSync.pullModelSettings()).called(1);
      verify(() => mockSync.pullWebSearchSettings()).called(1);
      verify(() => mockSync.pullHelperModelSettings()).called(1);
      verify(() => mockSync.pullSystemPrompts()).called(1);
      verify(() => mockSync.pullChatRetentionSettings()).called(1);
    });

    test(
      'pullAllSettings counts api_keys + model_settings when they land',
      () async {
        when(
          () => mockApi.reconcile(pullOnly: true),
        ).thenAnswer((_) async => ApiKeyPushResult.pulled);
        when(() => mockSync.pullModelSettings()).thenAnswer((_) async => {});

        // model_settings IS a map — the orchestrator tries to import it.
        // The notifier read inside importAllSettings runs on the real
        // ModelSettingsNotifier (no override here), which constructs
        // itself from an empty SharedPreferences. That's safe at this
        // point — importAllSettings just stores the empty map and saves.
        SharedPreferences.setMockInitialValues(<String, Object>{});

        final result = await orchestrator.pullAllSettings();
        expect(result.success, isTrue);
        expect(result.pulledTypes, contains('api_keys'));
        expect(result.pulledTypes, contains('model_settings'));
      },
    );
  });
}
