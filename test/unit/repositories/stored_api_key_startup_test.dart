// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/data/repositories/self_hosted_endpoint_repository.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_api_key_edit.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_read_cache.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

const _legacyKey = ' \t\r\n\u200B';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<String> logs;

  setUp(() {
    SecureStorageReadCache.clearAll();
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    expect(logs.join(), isNot(contains('valid-fixture-key')));
    expect(logs.join(), isNot(contains('\u200B')));
  });

  Matcher getAuthenticationFailure() => isA<LoggableError>().having(
    (error) => error.errorCode,
    'recoverable authentication code',
    AppErrorCode.providerAuthenticationFailed,
  );

  for (final provider in ApiProvider.values) {
    final slot = switch (provider) {
      ApiProvider.openRouter => 'api_key_openrouter',
      ApiProvider.openAi => 'api_key_openai',
      ApiProvider.google => 'api_key_google',
    };
    test('older-build ${provider.name} key starts without provider error or '
        'free-tier fallback', () async {
      // Seed the platform store directly: current save/import validation must
      // not hide credentials that an older build already persisted.
      FlutterSecureStorage.setMockInitialValues({slot: _legacyKey});
      final storage = SecureStorageService();
      var freeTierReads = 0;
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          freeTierOpenRouterServiceProvider.overrideWith((ref) async {
            freeTierReads++;
            throw StateError('unexpected free-tier fallback');
          }),
        ],
      );
      addTearDown(container.dispose);
      expect(await storage.hasApiKey(provider), isTrue);
      expect(await storage.getConfiguredProviders(), contains(provider));
      final serviceProvider = switch (provider) {
        ApiProvider.openRouter => asyncOpenRouterServiceProvider,
        ApiProvider.openAi => asyncOpenAIServiceProvider,
        ApiProvider.google => asyncGeminiServiceProvider,
      };
      expect(await container.read(serviceProvider.future), isNotNull);
      expect(container.read(serviceProvider).hasError, isFalse);
      final Future<Object?> request;
      switch (provider) {
        case ApiProvider.openRouter:
          final client = (await container.read(
            asyncOpenRouterServiceProvider.future,
          ))!;
          expect(client.isFreeTier, isFalse);
          request = client.getModels();
        case ApiProvider.openAi:
          request = (await container.read(
            asyncOpenAIServiceProvider.future,
          ))!.getModels();
        case ApiProvider.google:
          request = (await container.read(
            asyncGeminiServiceProvider.future,
          ))!.getModels();
      }
      await expectLater(
        request,
        throwsA(
          provider == ApiProvider.openRouter
              ? isA<OpenRouterException>().having(
                  (error) => error.userMessage,
                  'existing settings recovery message',
                  'Invalid API key. Please check your API key in settings.',
                )
              : getAuthenticationFailure(),
        ),
      );
      expect(freeTierReads, 0);
      expect(
        logs.where((line) => line.contains('phase=key_load')),
        hasLength(1),
      );
      expect(logs.join(), contains('errorCode=provider_authentication_failed'));
      expect(await storage.getApiKey(provider), _legacyKey);
    });

    test(
      '${provider.name} save refuses whitespace and trims invisible edges',
      () async {
        final storage = SecureStorageService();
        await storage.saveApiKey(provider, '\u200B valid-fixture-key\r\n');
        expect(await storage.getApiKey(provider), 'valid-fixture-key');
        await expectLater(
          storage.saveApiKey(provider, _legacyKey),
          throwsA(isA<Exception>()),
        );
        expect(await storage.getApiKey(provider), 'valid-fixture-key');
        expect(
          logs.join(),
          contains('errorCode=provider_authentication_failed'),
        );
      },
    );
  }

  test(
    'backup import rejects whitespace before replacing any stored key',
    () async {
      final storage = SecureStorageService();
      await storage.saveApiKey(ApiProvider.openRouter, 'valid-fixture-key');
      await expectLater(
        storage.importAllApiKeys({'api_key_openrouter': _legacyKey}),
        throwsA(isA<SecureStorageException>()),
      );
      expect(await storage.exportAllApiKeys(), {
        'api_key_openrouter': 'valid-fixture-key',
      });
      expect(
        logs.where((line) => line.contains('phase=key_load')),
        hasLength(1),
      );
      expect(logs.join(), contains('errorCode=provider_authentication_failed'));
      await storage.importAllApiKeys({
        'api_key_openrouter': '\u200B updated-fixture-key\r\n',
      });
      expect(
        await storage.getApiKey(ApiProvider.openRouter),
        'updated-fixture-key',
      );
    },
  );

  for (final scheme in ['https', 'http']) {
    test(
      'older-build self-hosted $scheme key survives migration and starts recoverably',
      () async {
        final endpoint = SelfHostedEndpoint(
          id: 'legacy-endpoint',
          name: 'Fixture',
          baseUrl: '$scheme://localhost:1234/v1',
          createdAt: DateTime.utc(2026),
        );
        SharedPreferences.setMockInitialValues({
          'self_hosted_endpoints': jsonEncode([endpoint.toJson()]),
        });
        FlutterSecureStorage.setMockInitialValues({
          'self_hosted_key_${endpoint.id}': _legacyKey,
        });
        final container = ProviderContainer(
          overrides: [
            secureStorageProvider.overrideWithValue(SecureStorageService()),
          ],
        );
        addTearDown(container.dispose);
        await container.read(selfHostedEndpointsProvider.future);
        final client = (await container.read(
          selfHostedServiceProvider(endpoint.id).future,
        ))!;
        expect(
          container.read(selfHostedServiceProvider(endpoint.id)).hasError,
          isFalse,
        );
        await expectLater(
          client.getModels(
            endpointId: endpoint.id,
            endpointName: endpoint.name,
          ),
          throwsA(getAuthenticationFailure()),
        );
        final result = await client.testConnection(
          endpointId: endpoint.id,
          endpointName: endpoint.name,
        );
        expect(result.isSuccess, isFalse);
        expect(result.message, 'Authentication failed. Check your API key.');
        expect(
          logs.where((line) => line.contains('phase=key_load')),
          hasLength(1),
        );
      },
    );
  }

  test(
    'self-hosted save and replacement refuse whitespace and trim edges',
    () async {
      final repository = SelfHostedEndpointRepository(
        secureStorage: SecureStorageService(),
      );
      final endpoint = await repository.addEndpoint(
        name: 'Fixture',
        baseUrl: 'https://localhost:1234/v1',
        apiKey: '\u200B valid-fixture-key\r\n',
      );
      expect(await repository.getApiKey(endpoint.id), 'valid-fixture-key');
      await expectLater(
        repository.addEndpoint(
          name: 'Invalid',
          baseUrl: endpoint.baseUrl,
          apiKey: _legacyKey,
        ),
        throwsA(getAuthenticationFailure()),
      );
      await expectLater(
        repository.updateEndpoint(
          endpoint,
          apiKeyEdit: SelfHostedApiKeyEdit.replace(_legacyKey),
        ),
        throwsA(getAuthenticationFailure()),
      );
      expect(await repository.getApiKey(endpoint.id), 'valid-fixture-key');
      expect(await repository.getEndpoints(), hasLength(1));
      expect(
        logs.where((line) => line.contains('phase=key_load')),
        hasLength(2),
      );
    },
  );
}
