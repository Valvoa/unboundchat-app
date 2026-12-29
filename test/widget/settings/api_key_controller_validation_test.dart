// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';

import '../../helpers/test_app.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';

class _Storage extends Fake implements SecureStorageService {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

class _Repository extends Fake implements ApiKeyRepository {
  ApiKeyValidationResult result = const ApiKeyValid();
  String? saved;
  int saves = 0;
  int validations = 0;
  Object? failure;
  Completer<ApiKeyValidationResult>? pendingValidation;
  Completer<bool>? firstProbe;
  @override
  Future<bool> hasApiKey(ApiProvider provider) async {
    final probe = firstProbe;
    firstProbe = null;
    return probe == null ? saved != null : await probe.future;
  }

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) async {
    validations++;
    if (failure != null) throw failure!;
    return pendingValidation == null ? result : await pendingValidation!.future;
  }

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {
    saves++;
    saved = key;
  }

  @override
  Future<void> deleteApiKey(ApiProvider provider) async => saved = null;
  @override
  Future<String?> getApiKey(ApiProvider provider) async => saved;
  @override
  Future<List<ApiKey>> getConfiguredKeys() async => saved == null
      ? []
      : [ApiKey(provider: ApiProvider.openRouter, addedAt: DateTime.utc(2026))];
}

/// The saved key's catalog reload is not under test here.
class _IdleModels extends ModelsNotifier {
  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

void main() {
  test('a genuine timeout online keeps the key unverified', () async {
    final repository = _Repository()
      ..failure = TimeoutException('fixture timeout');
    final storage = _Storage();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final result = await container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, 'offline-test-key');
    expect(result, isA<ApiKeyValidationError>());
    expect(repository.saved, 'offline-test-key');
    expect(storage.values.values.single, contains('unverified'));
    expect(storage.values.values.single, isNot(contains('offline-test-key')));
  });

  test(
    'offline preflight makes no request and preserves a stored key',
    () async {
      final repository = _Repository()..saved = 'previous-key';
      final storage = _Storage();
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          secureStorageProvider.overrideWithValue(storage),
          networkStatusProvider.overrideWithValue(NetworkStatus.offline),
        ],
      );
      addTearDown(container.dispose);
      final result = await container
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(ApiProvider.openRouter, 'candidate-key');
      expect(result, isA<ApiKeyValidationOffline>());
      expect(container.read(apiKeyNotifierProvider).hasError, isTrue);
      expect(repository.validations, 0);
      expect(repository.saves, 0);
      expect(repository.saved, 'previous-key');
      expect(storage.values, isEmpty);
    },
  );

  for (final result in [
    const ApiKeyInvalid('rejected'),
    const ApiKeyValidationError('provider unavailable'),
  ]) {
    test('online $result saves nothing', () async {
      final repository = _Repository()..result = result;
      final storage = _Storage();
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          secureStorageProvider.overrideWithValue(storage),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
        ],
      );
      addTearDown(container.dispose);
      expect(
        await container
            .read(apiKeyNotifierProvider.notifier)
            .saveAndValidate(ApiProvider.openRouter, 'candidate-key'),
        same(result),
      );
      expect(repository.saved, isNull);
      expect(repository.saves, 0);
      expect(storage.values, isEmpty);
    });
  }

  for (final statusAtDeadline in NetworkStatus.values) {
    testWidgets('bounded deadline saves only while online: $statusAtDeadline', (
      tester,
    ) async {
      final pending = Completer<ApiKeyValidationResult>();
      final repository = _Repository()..pendingValidation = pending;
      final storage = _Storage();
      var network = NetworkStatus.online;
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          secureStorageProvider.overrideWithValue(storage),
          isSyncReadyProvider.overrideWithValue(false),
          modelsNotifierProvider.overrideWith(_IdleModels.new),
          networkStatusProvider.overrideWith((ref) => network),
        ],
      );
      addTearDown(container.dispose);
      final result = container
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(ApiProvider.openRouter, 'candidate-key');
      await tester.pump();
      network = statusAtDeadline;
      container.invalidate(networkStatusProvider);
      await tester.pump(InteractionBudgets.provider);
      expect(await result, isA<ApiKeyValidationError>());
      expect(repository.saves, network == NetworkStatus.online ? 1 : 0);
      expect(storage.values.isNotEmpty, network == NetworkStatus.online);
      // A late success must never save a key after the caller's verdict.
      pending.complete(const ApiKeyValid());
      await tester.pump();
      expect(repository.saves, network == NetworkStatus.online ? 1 : 0);
    });
  }

  test('a rejected replacement leaves the saved key alone', () async {
    final repository = _Repository()
      ..saved = 'previous-key'
      ..result = const ApiKeyInvalid('Invalid API key');
    final storage = _Storage();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final result = await container
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, 'rejected-key');
    expect(result, isA<ApiKeyInvalid>());
    expect(repository.saved, 'previous-key');
    expect(storage.values, isEmpty);
  });
  test('deleting a key clears verification metadata', () async {
    final repository = _Repository()
      ..failure = TimeoutException('fixture timeout');
    final storage = _Storage();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(apiKeyNotifierProvider.notifier);
    await controller.saveAndValidate(
      ApiProvider.openRouter,
      'offline-test-key',
    );
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isTrue,
    );
    await controller.deleteKey(ApiProvider.openRouter);
    expect(repository.saved, isNull);
    expect(storage.values, isEmpty);
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isFalse,
    );
  });

  test(
    'marker survives controller recreation; a synced replacement keeps its status',
    () async {
      final repository = _Repository()
        ..failure = TimeoutException('fixture timeout');
      final storage = _Storage();
      ProviderContainer open() => ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          secureStorageProvider.overrideWithValue(storage),
          isSyncReadyProvider.overrideWithValue(false),
        ],
      );
      final first = open();
      await first
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(ApiProvider.openRouter, 'offline-test-key');
      first.dispose();
      final reopened = open();
      addTearDown(reopened.dispose);
      expect(
        await reopened.read(
          apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
        ),
        isTrue,
      );
      expect(
        (await reopened.read(configuredApiKeysProvider.future)).single.isValid,
        isFalse,
      );
      repository.saved = 'different-synced-key';
      reopened.invalidate(apiKeyUnverifiedProvider(ApiProvider.openRouter));
      expect(
        await reopened.read(
          apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
        ),
        isFalse,
      );
    },
  );

  test('a stored key without a verification record keeps its status', () async {
    final repository = _Repository()..saved = 'stored-test-key';
    final storage = _Storage();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
      ],
    );
    addTearDown(container.dispose);
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isFalse,
    );
    expect(
      (await container.read(configuredApiKeysProvider.future)).single.isValid,
      isTrue,
    );
  });

  test('successful recheck clears the unverified mark', () async {
    final repository = _Repository()
      ..failure = TimeoutException('fixture timeout');
    final storage = _Storage();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(apiKeyNotifierProvider.notifier);
    await controller.saveAndValidate(ApiProvider.openRouter, 'same-test-key');
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isTrue,
    );
    repository.failure = null;
    repository.result = const ApiKeyValid();
    await controller.saveAndValidate(ApiProvider.openRouter, 'same-test-key');
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isFalse,
    );
    expect(
      (await container.read(configuredApiKeysProvider.future)).single.isValid,
      isTrue,
    );
    repository.saved = 'replacement-test-key';
    container.invalidate(hasApiKeyProvider(ApiProvider.openRouter));
    container.invalidate(configuredApiKeysProvider);
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isFalse,
    );
    expect(
      (await container.read(configuredApiKeysProvider.future)).single.isValid,
      isTrue,
    );
  });

  test('rejected stored key loses its previous verification', () async {
    final repository = _Repository();
    final storage = _Storage();
    final container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    final controller = container.read(apiKeyNotifierProvider.notifier);
    await controller.saveAndValidate(
      ApiProvider.openRouter,
      'revoked-test-key',
    );
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isFalse,
    );
    repository.result = const ApiKeyInvalid('Invalid API key');
    expect(
      await controller.saveAndValidate(
        ApiProvider.openRouter,
        'revoked-test-key',
      ),
      isA<ApiKeyInvalid>(),
    );
    expect(
      await container.read(
        apiKeyUnverifiedProvider(ApiProvider.openRouter).future,
      ),
      isTrue,
    );
    expect(
      (await container.read(configuredApiKeysProvider.future)).single.isValid,
      isFalse,
    );
    expect(repository.saved, 'revoked-test-key');
    expect(repository.saves, 1);
  });

  testWidgets('rejected stored key loses the configured card', (tester) async {
    final repository = _Repository();
    final storage = _Storage();
    final seed = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        secureStorageProvider.overrideWithValue(storage),
        isSyncReadyProvider.overrideWithValue(false),
      ],
    );
    await seed
        .read(apiKeyNotifierProvider.notifier)
        .saveAndValidate(ApiProvider.openRouter, 'revoked-test-key');
    seed.dispose();
    repository.result = const ApiKeyInvalid('Invalid API key');
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          secureStorageProvider.overrideWithValue(storage),
          isSyncReadyProvider.overrideWithValue(false),
        ],
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('API key is configured'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'revoked-test-key');
    await tester.tap(find.text('Save & Validate'));
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('This key was rejected by OpenRouter.'), findsWidgets);
    expect(find.text('API key is configured'), findsNothing);
    expect(repository.saves, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  testWidgets('late startup probe cannot hide a timeout save', (tester) async {
    final oldProbe = Completer<bool>();
    final repository = _Repository()
      ..firstProbe = oldProbe
      ..failure = TimeoutException('fixture timeout');
    final storage = _Storage();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(repository),
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          secureStorageProvider.overrideWithValue(storage),
          isSyncReadyProvider.overrideWithValue(false),
        ],
        child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'offline-test-key');
    await tester.tap(find.text('Save & Validate'));
    for (var i = 0; i < 3; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    oldProbe.complete(false);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(repository.saved, 'offline-test-key');
    expect(find.text('Key saved. Not yet verified.'), findsWidgets);
    expect(find.text('Delete'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });

  for (final rejected in [false, true]) {
    testWidgets(
      rejected
          ? 'rejection names OpenRouter and keeps setup open'
          : 'online timeout save shows not yet verified',
      (tester) async {
        final repository = _Repository();
        if (rejected) {
          repository.result = const ApiKeyInvalid('Invalid API key');
        } else {
          repository.failure = TimeoutException('fixture timeout');
        }
        final storage = _Storage();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              apiKeyRepositoryProvider.overrideWithValue(repository),
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
              secureStorageProvider.overrideWithValue(storage),
              isSyncReadyProvider.overrideWithValue(false),
            ],
            child: const ApiKeySetupScreen(provider: ApiProvider.openRouter),
          ),
        );
        await tester.pump();
        await tester.enterText(find.byType(TextField), 'dummy-test-key');
        await tester.tap(find.text('Save & Validate'));
        for (var i = 0; i < 5; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        if (rejected) {
          expect(
            find.text('This key was rejected by OpenRouter.'),
            findsWidgets,
          );
          expect(repository.saved, isNull);
        } else {
          expect(repository.saved, 'dummy-test-key');
          expect(find.text('Key saved. Not yet verified.'), findsWidgets);
          expect(find.text('API key is configured'), findsNothing);
        }
        expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      },
    );
  }
}
