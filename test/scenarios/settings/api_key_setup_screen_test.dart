// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../_harness/scenario_harness.dart';

final class _RecoveringApiKeyRepository implements ApiKeyRepository {
  bool unavailable = true;

  @override
  Future<bool> hasApiKey(ApiProvider provider) async {
    if (unavailable) throw ApiKeyConfigurationReadException();
    return true;
  }

  @override
  Future<void> deleteApiKey(ApiProvider provider) async {}

  @override
  Future<List<ApiKey>> getConfiguredKeys() async => const [];

  @override
  Future<String?> getApiKey(ApiProvider provider) async => null;

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {}

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) async => const ApiKeyValid();
}

void main() {
  group('ApiKeySetupScreen scenario', () {
    setUp(() async {
      await initTestPreferences();
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'ApiKeySetupScreen',
      );
    });

    testWidgets('unavailable storage shows Retry and keeps the key state', (
      tester,
    ) async {
      final repository = _RecoveringApiKeyRepository();
      final (overrides: overrides, db: _) = createTestOverrides();
      await pumpScreen(
        tester,
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          apiKeyRepositoryProvider.overrideWithValue(repository),
        ],
      );

      expect(find.text('Error checking status'), findsOneWidget);
      expect(find.text('Retry'), findsOneWidget);

      repository.unavailable = false;
      await tester.tap(find.text('Retry'));
      await tester.pump();

      expect(find.text('API key is configured'), findsOneWidget);
      await drainAnimations(tester);
    });
  });
}
