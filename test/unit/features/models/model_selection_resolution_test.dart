// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:dio/dio.dart';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/test_models.dart';
import '../../../helpers/mock_services.dart' show MockOpenRouterService;

final class _MockSelfHostedService extends Mock implements SelfHostedService {}

void main() {
  group('selectedModelProvider resolution logging', () {
    late List<String> logs;

    setUp(() {
      logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
    });

    tearDown(() {
      AppLogger.instance.clearSessionSink();
    });

    test('does not warn "send will be blocked" while the model list is still '
        'loading (empty list)', () {
      final container = ProviderContainer(
        overrides: [
          isOnlineProvider.overrideWithValue(true),
          modelsProvider.overrideWithValue(const []),
          zdrEnabledProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      container.read(selectedModelKeyProvider.notifier).state =
          'openRouter:openai/gpt-4o';

      final model = container.read(selectedModelProvider);

      expect(model, isNull);
      // The key fix: no alarming "send will be blocked" warning fires while
      // the model list is merely still loading.
      expect(logs.join('\n'), isNot(contains('WARNING')));
    });

    test('still warns when the list is populated but the key is genuinely '
        'absent', () {
      final container = ProviderContainer(
        overrides: [
          modelsProvider.overrideWithValue(const [testModelGpt4o]),
          zdrEnabledProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      container.read(selectedModelKeyProvider.notifier).state =
          'openRouter:absent/model';

      final model = container.read(selectedModelProvider);

      expect(model, isNull);
      expect(logs.join('\n'), contains('WARNING'));
    });

    test('resolves a present key without any warning', () {
      final container = ProviderContainer(
        overrides: [
          modelsProvider.overrideWithValue(const [testModelGpt4o]),
          zdrEnabledProvider.overrideWithValue(false),
        ],
      );
      addTearDown(container.dispose);
      container.read(selectedModelKeyProvider.notifier).state =
          testModelGpt4o.uniqueKey;

      final model = container.read(selectedModelProvider);

      expect(model, isNotNull);
      expect(model!.id, testModelGpt4o.id);
      expect(logs.join('\n'), isNot(contains('WARNING')));
    });
  });

  test('newer user selection survives an older refusal refresh', () async {
    final service = MockOpenRouterService();
    final pending = Completer<List<OpenRouterModel>>();
    when(() => service.isFreeTier).thenReturn(false);
    var catalogReads = 0;
    when(() => service.getModelsWithZdrInfo()).thenAnswer((_) {
      if (++catalogReads > 1) return pending.future;
      return Future.value([
        OpenRouterModel.fromJson({
          'id': testModelGpt4o.id,
          'name': testModelGpt4o.name,
          'top_provider': {'context_length': 8192},
        }),
      ]);
    });
    final container = ProviderContainer(
      overrides: [
        isOnlineProvider.overrideWithValue(false),
        zdrEnabledProvider.overrideWithValue(false),
        enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
        asyncOpenRouterServiceProvider.overrideWith((_) async => service),
        asyncOpenAIServiceProvider.overrideWith((_) async => null),
        asyncGeminiServiceProvider.overrideWith((_) async => null),
        asyncCodexServiceProvider.overrideWith((_) async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(modelsNotifierProvider.notifier).fetchModels();
    container.read(selectedModelKeyProvider.notifier).state =
        'openRouter:vendor/retired';
    final refresh = container
        .read(modelsNotifierProvider.notifier)
        .refreshRefusedModel(service, 'vendor/retired');
    container.read(selectedModelKeyProvider.notifier).state =
        testModelGpt4o.uniqueKey;
    pending.complete([]);
    await refresh;
    expect(container.read(selectedModelKeyProvider), testModelGpt4o.uniqueKey);
    expect(container.read(selectedModelProvider)?.id, testModelGpt4o.id);
  });

  test(
    'stored conversation persona and last-used batch keys remain unresolved',
    () async {
      final dio = Dio();
      final service = OpenRouterService.freeTier(
        deviceId: 'synthetic-device',
        admissionToken: 'synthetic-admission',
        dio: dio,
      );
      dio.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            handler.resolve(
              Response(
                requestOptions: options,
                data: {
                  'data': [
                    for (final suffix in ['', ':batch'])
                      {
                        'id': 'vendor/model$suffix',
                        'name': 'Model',
                        'top_provider': {'context_length': 8192},
                      },
                  ],
                },
              ),
            );
          },
        ),
      );
      addTearDown(() => dio.close(force: true));
      final container = ProviderContainer(
        overrides: [
          isOnlineProvider.overrideWithValue(false),
          zdrEnabledProvider.overrideWithValue(false),
          asyncOpenRouterServiceProvider.overrideWith((_) async => service),
          asyncOpenAIServiceProvider.overrideWith((_) async => null),
          asyncGeminiServiceProvider.overrideWith((_) async => null),
          asyncCodexServiceProvider.overrideWith((_) async => null),
          enabledSelfHostedEndpointsProvider.overrideWithValue(const []),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelsNotifierProvider.notifier).fetchModels();
      for (final source in ['conversation', 'persona', 'last_used']) {
        container.read(selectedModelKeyProvider.notifier).state =
            'openRouter:vendor/model:batch';
        expect(container.read(selectedModelProvider), isNull, reason: source);
      }
      container.read(selectedModelKeyProvider.notifier).state =
          'openRouter:vendor/model';
      expect(container.read(selectedModelProvider)?.id, 'vendor/model');
    },
  );

  test(
    'account change resets selection and fences an old catalog load',
    () async {
      final accountA = LocalDataIdentity.authenticated('catalog-account-a');
      final accountB = LocalDataIdentity.authenticated('catalog-account-b');
      final endpointA = SelfHostedEndpoint(
        id: 'endpoint-a',
        name: 'Account A server',
        baseUrl: 'https://a.invalid/v1',
        createdAt: DateTime.utc(2026, 9, 8),
      );
      final endpointB = SelfHostedEndpoint(
        id: 'endpoint-b',
        name: 'Account B server',
        baseUrl: 'https://b.invalid/v1',
        createdAt: DateTime.utc(2026, 9, 8),
      );
      final serviceA = _MockSelfHostedService();
      final serviceB = _MockSelfHostedService();
      final resultA = Completer<List<SelfHostedModel>>();
      final resultB = Completer<List<SelfHostedModel>>();
      when(
        () => serviceA.getModels(
          endpointId: endpointA.id,
          endpointName: endpointA.name,
        ),
      ).thenAnswer((_) => resultA.future);
      when(
        () => serviceB.getModels(
          endpointId: endpointB.id,
          endpointName: endpointB.name,
        ),
      ).thenAnswer((_) => resultB.future);

      final container = ProviderContainer(
        overrides: [
          isOnlineProvider.overrideWithValue(true),
          asyncOpenRouterServiceProvider.overrideWith(
            (_) async => null as OpenRouterService?,
          ),
          asyncOpenAIServiceProvider.overrideWith(
            (_) async => null as OpenAIService?,
          ),
          asyncGeminiServiceProvider.overrideWith(
            (_) async => null as GeminiService?,
          ),
          asyncCodexServiceProvider.overrideWith(
            (_) async => null as CodexService?,
          ),
          enabledSelfHostedEndpointsProvider.overrideWith((ref) {
            final identity = ref.watch(localDataIdentityProvider);
            return [identity == accountA ? endpointA : endpointB];
          }),
          selfHostedServiceProvider.overrideWith((_, endpointId) async {
            return endpointId == endpointA.id ? serviceA : serviceB;
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountA);
      container.listen(modelsNotifierProvider, (_, _) {});
      final accountAFetch = container
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: true);
      await untilCalled(
        () => serviceA.getModels(
          endpointId: endpointA.id,
          endpointName: endpointA.name,
        ),
      );
      container.read(selectedModelKeyProvider.notifier).state =
          'selfHosted:${endpointA.id}/model-a';

      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountB);

      expect(container.read(selectedModelKeyProvider), isNull);
      expect(container.read(modelsNotifierProvider).models, isEmpty);

      final accountBFetch = container
          .read(modelsNotifierProvider.notifier)
          .fetchModels(forceRefresh: true);
      await untilCalled(
        () => serviceB.getModels(
          endpointId: endpointB.id,
          endpointName: endpointB.name,
        ),
      );
      resultB.complete([
        SelfHostedModel(
          id: 'model-b',
          endpointId: endpointB.id,
          endpointName: endpointB.name,
        ),
      ]);
      await accountBFetch;
      resultA.complete([
        SelfHostedModel(
          id: 'model-a',
          endpointId: endpointA.id,
          endpointName: endpointA.name,
        ),
      ]);
      await accountAFetch;

      expect(
        container
            .read(modelsNotifierProvider)
            .models
            .map((model) => model.name),
        ['Model B'],
      );
    },
  );
}
