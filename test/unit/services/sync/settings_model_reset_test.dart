// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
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

class _Device extends LocalDataIdentityNotifier {
  _Device(this.id);
  final String id;
  @override
  LocalDataIdentity build() => LocalDataIdentity.authenticated(id);
}

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() => SharedPreferences.setMockInitialValues({}));

  for (final mode in ['periodic', 'debounced']) {
    for (final withOtherModel in [false, true]) {
      testWidgets('$mode reset reaches existing and fresh devices '
          '(other model: $withOtherModel)', (tester) async {
        const key = 'openrouter:codestral';
        const other = 'openrouter:other';
        const custom = ModelSettings(temperature: 0.8, maxTokens: 100);
        var cloud = <String, dynamic>{
          key: custom.toJson(),
          if (withOtherModel) other: custom.toJson(),
          'synced_at': '2000-01-01T00:00:00Z',
        };
        final sync = _Sync();
        final api = _ApiKeys();
        var modelPushes = 0;
        when(() => sync.pullModelSettings()).thenAnswer((_) async => cloud);
        when(() => sync.pushModelSettings(any())).thenAnswer((call) async {
          cloud = {
            ...call.positionalArguments.single as Map<String, dynamic>,
            'synced_at': DateTime.now().toUtc().toIso8601String(),
          };
          modelPushes++;
          return true;
        });
        when(
          () => sync.incrementSyncVersionForSettings(),
        ).thenAnswer((_) async {});
        when(() => sync.pullWebSearchSettings()).thenAnswer((_) async => null);
        when(
          () => sync.pullHelperModelSettings(),
        ).thenAnswer((_) async => null);
        when(
          () => sync.pullChatRetentionSettings(),
        ).thenAnswer((_) async => null);
        when(
          () => sync.pullSystemPromptsSnapshot(),
        ).thenAnswer((_) async => (document: null, revision: 0));
        when(
          () => sync.pushSystemPromptsIfRevision(any(), any()),
        ).thenAnswer((_) async => true);
        when(
          () => sync.pushWebSearchSettings(any()),
        ).thenAnswer((_) async => true);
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
        final deviceA = ProviderContainer(
          overrides: [
            localDataIdentityProvider.overrideWith(() => _Device('device-a')),
            settingsSyncServiceProvider.overrideWithValue(sync),
            apiKeySyncServiceProvider.overrideWithValue(api),
            systemPromptRepositoryProvider.overrideWithValue(
              SystemPromptRepository(db),
            ),
            syncAccessProvider.overrideWithValue(true),
            syncIdentityGuardProvider.overrideWithValue(
              SyncIdentityGuard(
                identity: LocalDataIdentity.authenticated('device-a'),
                currentSupabaseUserId: () => 'device-a',
              ),
            ),
          ],
        );
        addTearDown(deviceA.dispose);
        final deviceB = ProviderContainer(
          overrides: [
            localDataIdentityProvider.overrideWith(() => _Device('device-b')),
          ],
        );
        addTearDown(deviceB.dispose);
        final a = deviceA.read(modelSettingsProvider.notifier);
        final b = deviceB.read(modelSettingsProvider.notifier);
        await a.importAllSettings(cloud);
        await b.importAllSettings(cloud);
        // B is offline while A resets. Its unrelated edits must survive import.
        await b.updateSettings('openrouter:offline-edit', custom);
        await b.updateAgentPreferences('local-agent', name: 'Local');
        await a.resetToDefaults(key);

        if (mode == 'periodic') {
          final result = await deviceA
              .read(settingsSyncOrchestratorProvider)
              .syncAllSettings();
          expect(result.success, isTrue);
        } else {
          deviceA
              .read(debouncedSettingsPushProvider)
              .queuePush('model_settings');
          await tester.pump(const Duration(milliseconds: 801));
          await tester.pumpAndSettle();
        }
        expect(modelPushes, 1);
        expect(
          cloud[key],
          ModelSettings.defaultsForModel('codestral').toJson(),
        );
        if (withOtherModel) expect(cloud[other], custom.toJson());

        await b.importAllSettings(cloud);
        expect(b.getSettings(key), ModelSettings.defaultsForModel('codestral'));
        expect(b.hasCustomSettings(key), isFalse);
        expect(b.getSettings('openrouter:offline-edit'), custom);
        expect(b.agentPreferences.name('local-agent'), 'Local');
        deviceB.invalidate(modelSettingsProvider);
        final reloaded = deviceB.read(modelSettingsProvider.notifier);
        await reloaded.waitForResolution();
        expect(reloaded.hasCustomSettings(key), isFalse);
        expect(reloaded.exportAllSettings()[key], cloud[key]);

        final fresh = ProviderContainer(
          overrides: [
            localDataIdentityProvider.overrideWith(() => _Device('fresh')),
          ],
        );
        addTearDown(fresh.dispose);
        final c = fresh.read(modelSettingsProvider.notifier);
        await c.importAllSettings(cloud);
        expect(c.getSettings(key), ModelSettings.defaultsForModel('codestral'));
        expect(c.hasCustomSettings(key), isFalse);
      });
    }
  }
}
