// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../helpers/fake_connector_secure_account_store.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_models.dart';

class _Repository extends Fake implements ApiKeyRepository {
  String? saved = 'previous-key';
  @override
  Future<bool> hasApiKey(ApiProvider provider) async => saved != null;
  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) async => const ApiKeyValid();
  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async =>
      saved = key;
  @override
  Future<void> deleteApiKey(ApiProvider provider) async => saved = null;
  @override
  Future<String?> getApiKey(ApiProvider provider) async => saved;
  @override
  Future<List<ApiKey>> getConfiguredKeys() async => const [];
}

/// Like the real notifier, a rebuild starts with an empty catalog and loads
/// nothing by itself; a load publishes one model.
class _CountingModels extends ModelsNotifier {
  _CountingModels(this._loads);

  final List<ModelsNotifier> _loads;
  static ModelsNotifier? current;
  static bool failLoads = false;

  @override
  ModelsState build() {
    super.build();
    current = this;
    return const ModelsState();
  }

  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {
    _loads.add(this);
    if (failLoads) throw StateError('catalog_load_failed');
    state = ModelsState(
      models: const [testModelGpt4o],
      lastFetched: DateTime.now(),
    );
  }
}

void main() {
  late List<ModelsNotifier> loads;
  late ProviderContainer container;

  setUp(() async {
    await initTestPreferences();
    loads = [];
    _CountingModels.failLoads = false;
    container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(_Repository()),
        secureStorageProvider.overrideWithValue(InMemorySecureStorageService()),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        isOnlineProvider.overrideWithValue(true),
        isSyncReadyProvider.overrideWithValue(false),
        zdrEnabledProvider.overrideWithValue(false),
        enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
        modelsNotifierProvider.overrideWith(() => _CountingModels(loads)),
      ],
    );
    addTearDown(container.dispose);
    container.listen(selectedModelProvider, (_, _) {});
    // An open chat: a loaded catalog and a selected model.
    await container.read(modelsNotifierProvider.notifier).fetchModels();
    container.read(selectedModelKeyProvider.notifier).state =
        testModelGpt4o.uniqueKey;
    expect(container.read(selectedModelProvider), isNotNull);
    loads.clear();
  });

  void expectReloadedCatalog() {
    expect(loads, contains(same(_CountingModels.current)));
    expect(container.read(selectedModelProvider)?.id, testModelGpt4o.id);
  }

  test('saving a valid key reloads the catalog it emptied', () async {
    final result = await container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, 'replacement-key');
    expect(result, isA<ApiKeyValid>());
    await pumpEventQueue();
    expectReloadedCatalog();
  });

  test('deleting a key reloads the catalog it emptied', () async {
    await container
        .read(apiKeyNotifierProvider.notifier)
        .deleteKey(ApiProvider.openAi);
    expect(container.read(apiKeyNotifierProvider).hasError, isFalse);
    await pumpEventQueue();
    expectReloadedCatalog();
  });

  test('keys pulled from sync reload the catalog they emptied', () async {
    container.read(settingsSyncControllerProvider).invalidateApiKeyConsumers();
    await pumpEventQueue();
    expectReloadedCatalog();
  });

  test('a failed reload is logged with its operation, not thrown', () async {
    final emittedLines = <String>[];
    AppLogger.instance.installSessionSink(emittedLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    _CountingModels.failLoads = true;

    final result = await container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, 'replacement-key');
    expect(result, isA<ApiKeyValid>());
    await pumpEventQueue();

    expect(loads, contains(same(_CountingModels.current)));
    final failures = emittedLines
        .where((line) => line.contains(LogEvents.modelCatalogRefreshFailed.id))
        .toList();
    expect(failures, hasLength(1));
    expect(failures.single, contains('operation=key_saved'));
    expect(failures.single, contains('errorType=StateError'));
  });
}
