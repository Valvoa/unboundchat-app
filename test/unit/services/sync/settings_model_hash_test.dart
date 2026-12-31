// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/providers/model_settings_provider.dart';
import 'package:unboundchat/features/models/domain/model_settings.dart';
import 'package:unboundchat/features/settings/data/repositories/system_prompt_repository.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/api_key_sync_service.dart';
import 'package:unboundchat/services/sync/settings_sync_service.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/test_database.dart';

class _Sync extends Mock implements SettingsSyncService {}

class _ApiKeys extends Mock implements ApiKeySyncService {}

class _Identity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => LocalDataIdentity.authenticated('model-hash');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const x = 'openrouter:x';
  const y = 'openrouter:y';
  const custom = ModelSettings(temperature: 0.6, maxTokens: 100);
  const changed = ModelSettings(temperature: 0.8, maxTokens: 200);
  late _Sync sync;
  late _ApiKeys api;
  late ProviderContainer container;
  late SystemPromptRepository prompts;
  Map<String, dynamic>? cloud;
  late List<Map<String, dynamic>> uploads;
  Future<void> Function()? duringUpload;

  ProviderContainer createContainer() => ProviderContainer(
    overrides: [
      localDataIdentityProvider.overrideWith(_Identity.new),
      settingsSyncServiceProvider.overrideWithValue(sync),
      apiKeySyncServiceProvider.overrideWithValue(api),
      systemPromptRepositoryProvider.overrideWithValue(prompts),
      syncAccessProvider.overrideWithValue(true),
      syncIdentityGuardProvider.overrideWithValue(
        SyncIdentityGuard(
          identity: LocalDataIdentity.authenticated('model-hash'),
          currentSupabaseUserId: () => 'model-hash',
        ),
      ),
    ],
  );

  Future<void> cycle() async {
    final result = await container
        .read(settingsSyncOrchestratorProvider)
        .syncAllSettings();
    expect(result.success, isTrue, reason: result.error);
  }

  Future<ModelSettingsNotifier> restart() async {
    container.dispose();
    container = createContainer();
    final notifier = container.read(modelSettingsProvider.notifier);
    await notifier.waitForResolution();
    return notifier;
  }

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    FlutterSecureStorage.setMockInitialValues({});
    sync = _Sync();
    api = _ApiKeys();
    cloud = null;
    uploads = [];
    duringUpload = null;
    when(() => sync.pullModelSettings()).thenAnswer((_) async => cloud);
    when(() => sync.pushModelSettings(any())).thenAnswer((call) async {
      // Freeze what the server receives before allowing another local edit.
      final sent =
          jsonDecode(jsonEncode(call.positionalArguments.single))
              as Map<String, dynamic>;
      uploads.add(sent);
      final callback = duringUpload;
      duringUpload = null;
      if (callback != null) await callback();
      cloud = {...sent, 'synced_at': '2000-01-01T00:00:00Z'};
      return true;
    });
    when(() => sync.pullWebSearchSettings()).thenAnswer((_) async => null);
    when(() => sync.pullHelperModelSettings()).thenAnswer((_) async => null);
    when(() => sync.pullChatRetentionSettings()).thenAnswer((_) async => null);
    when(
      () => sync.pullSystemPromptsSnapshot(),
    ).thenAnswer((_) async => (document: null, revision: 0));
    when(
      () => sync.pushSystemPromptsIfRevision(any(), any()),
    ).thenAnswer((_) async => true);
    when(() => sync.pushWebSearchSettings(any())).thenAnswer((_) async => true);
    when(
      () => sync.pushHelperModelSettings(any()),
    ).thenAnswer((_) async => true);
    when(
      () => sync.pushChatRetentionSettings(any()),
    ).thenAnswer((_) async => true);
    when(
      () => api.pushApiKeysWithResult(),
    ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
    final db = createTestDatabase();
    addTearDown(db.close);
    prompts = SystemPromptRepository(db);
    container = createContainer();
  });
  tearDown(() => container.dispose());

  for (final localModel in [false, true]) {
    test('pull leaves retained ${localModel ? 'model and ' : ''}'
        'agent edits dirty across restart', () async {
      final local = container.read(modelSettingsProvider.notifier);
      if (localModel) await local.updateSettings(x, changed);
      await local.updateAgentPreferences('local-agent', name: 'Local');
      cloud = {
        y: custom.toJson(),
        'agentPrefs': {
          'v': 1,
          'entries': {
            'remote-agent': {'name': 'Remote', 'updatedAt': 1},
            'local-agent': {'name': 'Stale remote name', 'updatedAt': 1},
          },
        },
        'synced_at': '2030-01-01T00:00:00Z',
      };
      await cycle();
      expect(uploads, isEmpty);
      final reloaded = await restart();
      expect(reloaded.agentPreferences.name('local-agent'), 'Local');
      expect(reloaded.agentPreferences.name('remote-agent'), 'Remote');
      await cycle();
      expect(uploads, hasLength(1));
      if (localModel) expect(uploads.single[x], changed.toJson());
      expect(uploads.single[y], custom.toJson());
      final entries = (uploads.single['agentPrefs'] as Map)['entries'] as Map;
      expect(entries.keys, containsAll(['local-agent', 'remote-agent']));
      await cycle();
      expect(uploads, hasLength(1));
    });
  }

  for (final mutation in ['model', 'agent']) {
    test('$mutation edit during upload remains dirty across restart', () async {
      final local = container.read(modelSettingsProvider.notifier);
      await local.updateSettings(x, custom);
      await local.updateAgentPreferences('existing-agent', name: 'Existing');
      final entered = Completer<void>();
      final release = Completer<void>();
      duringUpload = () async {
        entered.complete();
        await release.future;
      };
      final uploading = cycle();
      await entered.future;
      try {
        if (mutation == 'model') {
          await local.updateSettings(x, changed);
        } else {
          await local.updateAgentPreferences('later-agent', name: 'Later');
        }
      } finally {
        release.complete();
      }
      await uploading;
      expect(uploads.single[x], custom.toJson());
      expect(
        ((uploads.single['agentPrefs'] as Map)['entries'] as Map).keys,
        isNot(contains('later-agent')),
      );
      await restart();
      await cycle();
      expect(uploads, hasLength(2));
      if (mutation == 'model') {
        expect(uploads.last[x], changed.toJson());
      } else {
        final entries = (uploads.last['agentPrefs'] as Map)['entries'] as Map;
        expect(entries.keys, containsAll(['existing-agent', 'later-agent']));
      }
      await cycle();
      expect(uploads, hasLength(2));
    });
  }

  test('persona edit during upload remains dirty for the next cycle', () async {
    final prompt = await prompts.createPrompt(name: 'Test', content: 'Before');
    final sent = <Map<String, dynamic>>[];
    when(() => sync.pushSystemPromptsIfRevision(any(), any())).thenAnswer((
      call,
    ) async {
      sent.add(
        jsonDecode(jsonEncode(call.positionalArguments.first))
            as Map<String, dynamic>,
      );
      if (sent.length == 1) {
        await prompts.updatePrompt(id: prompt.id, content: 'During upload');
      }
      return true;
    });
    await cycle();
    expect(sent, hasLength(1));
    expect((sent.single['prompts'] as List).single['content'], 'Before');
    await cycle();
    expect(sent, hasLength(2));
    expect((sent.last['prompts'] as List).single['content'], 'During upload');
    await cycle();
    expect(sent, hasLength(2));
  });

  test(
    'remote normalization ignores envelope, key order and model defaults',
    () async {
      final local = container.read(modelSettingsProvider.notifier);
      await local.waitForResolution();
      cloud = {
        'agentPrefs': {
          'entries': {
            'remote-agent': {'updatedAt': 1, 'name': 'Remote'},
          },
          'v': 1,
        },
        y: {'maxTokens': 100, 'temperature': 0.6, 'contextMessageLimit': 50},
        'openrouter:codestral': <String, dynamic>{},
        'synced_at': '2030-01-01T00:00:00Z',
      };
      await cycle();
      expect(local.getSettings('openrouter:codestral').temperature, 0.3);
      await restart();
      await cycle();
      expect(uploads, isEmpty);
    },
  );
}
