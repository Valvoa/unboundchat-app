// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/bounded_postgrest.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/fake_supabase_adapter.dart';
import '../../../helpers/fake_sync_server.dart';
import '../../../helpers/mock_services.dart';
import '../../../helpers/sync_fixtures.dart';
import '../../../helpers/test_database.dart';

class _Settings extends Mock implements SettingsSyncService {
  @override
  Future<({Map<String, dynamic>? document, int revision})?>
  pullSystemPromptsSnapshot() async =>
      (document: await pullSystemPrompts(), revision: 0);

  @override
  Future<bool> pushSystemPromptsIfRevision(
    Map<String, dynamic> document,
    int expectedRevision,
  ) => pushSystemPrompts(document);
}

class _Keys extends Mock implements ApiKeySyncService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const user = 'settings-sweep-user';
  const model = 'openrouter:test';
  late AppDatabase db;
  late ProviderContainer scope;
  late _Settings cloud;
  late _Keys keys;
  late List<String> logs;
  final guard = SyncIdentityGuard(
    identity: LocalDataIdentity.authenticated(user),
    currentSupabaseUserId: () => user,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    db = createTestDatabase();
    cloud = _Settings();
    keys = _Keys();
    when(
      () => keys.pushApiKeysWithResult(),
    ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
    when(
      () => keys.reconcile(pullOnly: true),
    ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
    when(() => cloud.pullModelSettings()).thenAnswer((_) async => null);
    when(() => cloud.pullWebSearchSettings()).thenAnswer((_) async => null);
    when(() => cloud.pullHelperModelSettings()).thenAnswer((_) async => null);
    when(() => cloud.pullSystemPrompts()).thenAnswer((_) async => null);
    when(() => cloud.pullChatRetentionSettings()).thenAnswer((_) async => null);
    when(() => cloud.pushModelSettings(any())).thenAnswer((_) async => true);
    when(
      () => cloud.pushWebSearchSettings(any()),
    ).thenAnswer((_) async => true);
    when(
      () => cloud.pushHelperModelSettings(any()),
    ).thenAnswer((_) async => true);
    when(() => cloud.pushSystemPrompts(any())).thenAnswer((_) async => true);
    when(
      () => cloud.pushChatRetentionSettings(any()),
    ).thenAnswer((_) async => true);
    scope = ProviderContainer(
      overrides: [
        settingsSyncServiceProvider.overrideWithValue(cloud),
        apiKeySyncServiceProvider.overrideWithValue(keys),
        systemPromptRepositoryProvider.overrideWithValue(
          SystemPromptRepository(db),
        ),
        syncAccessProvider.overrideWithValue(true),
        syncIdentityGuardProvider.overrideWithValue(guard),
      ],
    );
    await scope.read(modelSettingsProvider.notifier).waitForResolution();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });

  tearDown(() async {
    AppLogger.instance.clearSessionSink();
    scope.dispose();
    await db.close();
  });

  test(
    'generic failed settings read cannot overwrite unread cloud data',
    () async {
      final encryption = await initTestEncryption();
      final server = FakeSyncServer.entitled();
      final client = server.newClient(userId: user);
      final adapter = FakeSupabaseAdapter(client);
      addTearDown(() async => (adapter.auth as dynamic).dispose());
      await client.writeProfile({'id': user});
      final auth = MockSyncAuthService();
      when(() => auth.userId).thenReturn(user);
      when(
        () => auth.ensureCurrentResetGeneration(),
      ).thenAnswer((_) async => true);
      final real = SettingsSyncService(
        encryption: encryption,
        auth: auth,
        supabase: adapter,
        ownershipGuard: guard,
      );
      expect(
        await real.pushModelSettings({
          'remote': {'temperature': 0.9},
        }),
        isTrue,
      );
      final before = await client.readProfile();
      await scope
          .read(modelSettingsProvider.notifier)
          .updateSettings(model, const ModelSettings(temperature: 0.2));
      when(
        () => cloud.pullModelSettings(),
      ).thenAnswer((_) => real.pullModelSettings());
      when(() => cloud.pushModelSettings(any())).thenAnswer(
        (call) => real.pushModelSettings(
          call.positionalArguments.single as Map<String, dynamic>,
        ),
      );
      var failNextRead = true;
      adapter.beforeSelect = (table) {
        if (table == 'user_sync_profiles' && failNextRead) {
          failNextRead = false;
          throw StateError('synthetic HTTP 500 private-canary');
        }
      };
      final result = await scope
          .read(settingsSyncOrchestratorProvider)
          .syncAllSettings();
      verifyNever(() => cloud.pushModelSettings(any()));
      expect(await client.readProfile(), before);
      expect(result.success, isFalse);
      verify(() => cloud.pushChatRetentionSettings(any())).called(1);
      expect(result.settingsPushed, greaterThan(0));
      expect(logs, contains(contains('settingsType=model_settings')));
      expect(logs.join(), isNot(contains('private-canary')));
      expect(
        logs,
        contains(
          allOf(
            contains('sync.pull.failed'),
            contains('settingsType=model_settings'),
          ),
        ),
      );
    },
  );

  for (final mode in ['push', 'sync', 'pull']) {
    test(
      '$mode batch reports unresolved type and continues independent work',
      () async {
        await scope
            .read(modelSettingsProvider.notifier)
            .updateSettings(model, const ModelSettings(temperature: 0.2));
        if (mode == 'push') {
          when(
            () => cloud.pushModelSettings(any()),
          ).thenAnswer((_) async => false);
        } else {
          when(() => cloud.pullModelSettings()).thenThrow(
            SettingsPullUnknownException(
              'model_settings',
              BoundedRemoteTimeout(
                eventId: 'synthetic.read.timed_out',
                budget: const Duration(milliseconds: 1),
                cause: TimeoutException('synthetic'),
              ),
            ),
          );
        }
        if (mode == 'pull') {
          when(() => cloud.pullChatRetentionSettings()).thenAnswer(
            (_) async => {
              'enabled': false,
              'periodIndex': 0,
              'excludeBookmarked': true,
            },
          );
        }
        final orchestrator = scope.read(settingsSyncOrchestratorProvider);
        final result = await switch (mode) {
          'push' => orchestrator.pushAllSettings(),
          'pull' => orchestrator.pullAllSettings(),
          _ => orchestrator.syncAllSettings(),
        };
        expect(result.success, isFalse);
        if (mode == 'pull') {
          expect(result.pulledTypes, contains('chat_retention_settings'));
          expect(result.settingsPulled, 1);
        } else {
          verify(() => cloud.pushChatRetentionSettings(any())).called(1);
          expect(result.settingsPushed, greaterThan(0));
        }
        expect(
          logs,
          contains(
            contains(
              mode == 'push'
                  ? 'sync.push_batch.degraded'
                  : 'sync.cycle.degraded',
            ),
          ),
        );
      },
    );
  }

  test(
    'push batch fails when all uploads return false and keys are unchanged',
    () async {
      await scope
          .read(modelSettingsProvider.notifier)
          .updateSettings(model, const ModelSettings(temperature: 0.2));
      when(() => cloud.pushModelSettings(any())).thenAnswer((_) async => false);
      when(
        () => cloud.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => false);
      when(
        () => cloud.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => false);
      when(() => cloud.pushSystemPrompts(any())).thenAnswer((_) async => false);
      when(
        () => cloud.pushChatRetentionSettings(any()),
      ).thenAnswer((_) async => false);

      final result = await scope
          .read(settingsSyncOrchestratorProvider)
          .pushAllSettings();

      expect(result.success, isFalse);
      expect(result.settingsPushed, 0);
      expect(result.settingsPulled, 0);
      expect(result.apiKeyResult, ApiKeyPushResult.unchanged);
      expect(
        logs
            .where((line) => line.contains(LogEvents.syncCycleDegraded.id))
            .length,
        5,
      );
    },
  );

  test(
    'an edit made during upload keeps its timestamp and remains dirty',
    () async {
      final notifier = scope.read(modelSettingsProvider.notifier);
      await notifier.updateSettings(
        model,
        const ModelSettings(temperature: 0.2),
      );
      final entered = Completer<void>();
      final release = Completer<void>();
      final uploads = <Map<String, dynamic>>[];
      when(() => cloud.pushModelSettings(any())).thenAnswer((call) async {
        uploads.add(call.positionalArguments.single as Map<String, dynamic>);
        if (uploads.length == 1) {
          entered.complete();
          await release.future;
        }
        return true;
      });
      final orchestrator = scope.read(settingsSyncOrchestratorProvider);
      final syncing = orchestrator.syncAllSettings();
      await entered.future.timeout(const Duration(seconds: 2));
      await notifier.updateSettings(
        model,
        const ModelSettings(temperature: 0.8),
      );
      final editedAt = DateTime.utc(2035);
      await notifier.setLastSyncedAt(editedAt);
      release.complete();
      expect((await syncing).success, isTrue);
      expect(await notifier.getLastSyncedAt(), editedAt);
      expect(
        logs,
        contains(
          allOf(
            contains('sync.push.observed'),
            contains('state=newer_local_edit_pending'),
          ),
        ),
      );
      final prefs = await LocalDataPreferences.getInstance(guard.identity);
      expect(
        prefs.getString('settings_last_pushed_hash_model_settings'),
        SettingsSyncOrchestrator.computeModelSettingsHash(uploads.first),
      );
      expect((await orchestrator.syncAllSettings()).success, isTrue);
      expect(uploads, hasLength(2));
      expect((uploads.last[model] as Map)['temperature'], 0.8);
    },
  );
}
