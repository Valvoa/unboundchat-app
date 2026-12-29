// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/providers/model_capability_overrides_provider.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/models/domain/model_capability.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/features/self_hosted/domain/models/self_hosted_endpoint.dart';
import 'package:unboundchat/services/api/codex_service.dart';
import 'package:unboundchat/services/api/gemini_service.dart';
import 'package:unboundchat/services/api/openai_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/self_hosted_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../../helpers/test_provider_overrides.dart'
    show SettlementTimerProbe;

final _privacy = StateProvider<bool>((_) => false);

class _Router extends Mock implements OpenRouterService {}

class _Direct extends Mock implements OpenAIService {}

class _Local extends Mock implements SelfHostedService {}

class _Google extends Mock implements GeminiService {}

class _Overrides extends ModelCapabilityOverridesNotifier {
  @override
  ModelCapabilityOverrides build() => ModelCapabilityOverrides.none;

  void replace(ModelCapabilityOverrides overrides) => state = overrides;
}

OpenRouterModel _routerModel({bool zdr = false}) => OpenRouterModel.fromJson({
  'id': 'openai/catalog-probe',
  'name': 'Catalog probe',
  'pricing': {'prompt': '0', 'completion': '0'},
  'architecture': {
    'input_modalities': ['text', 'image', 'audio'],
  },
}).copyWithZdr(zdr);

SelfHostedEndpoint _endpoint(int index) => SelfHostedEndpoint(
  id: 'local-$index',
  name: 'PRIVATE_CATALOG_CANARY',
  baseUrl: 'http://localhost:1234/v1',
  createdAt: DateTime(2026),
);

ProviderContainer _container(
  List<Override> overrides, {
  OpenRouterService? router,
  OpenAIService? direct,
  List<SelfHostedEndpoint> endpoints = const [],
}) {
  final container = ProviderContainer(
    retry: (count, error) => null,
    overrides: [
      isOnlineProvider.overrideWith((_) => false),
      zdrEnabledProvider.overrideWith((ref) => ref.watch(_privacy)),
      modelCapabilityOverridesProvider.overrideWith(_Overrides.new),
      asyncOpenRouterServiceProvider.overrideWith((_) async => router),
      asyncOpenAIServiceProvider.overrideWith((_) async => direct),
      asyncCodexServiceProvider.overrideWith((_) async => null),
      if (!overrides.any((o) => o.origin == asyncGeminiServiceProvider))
        asyncGeminiServiceProvider.overrideWith((_) async => null),
      if (!overrides.any((o) => o.origin == enabledSelfHostedEndpointsProvider))
        enabledSelfHostedEndpointsProvider.overrideWithValue(endpoints),
      ...overrides,
    ],
  );
  addTearDown(container.dispose);
  return container;
}

void main() {
  testWidgets('refusal refresh re-resolves direct provider capabilities', (
    tester,
  ) async {
    final router = _Router();
    when(() => router.isFreeTier).thenReturn(false);
    var vision = true;
    when(router.getModelsWithZdrInfo).thenAnswer(
      (_) async => [
        for (final id in [
          'openai/catalog-probe',
          'google/gemini-catalog-probe',
        ])
          OpenRouterModel.fromJson({
            'id': id,
            'name': id,
            'architecture': {
              'input_modalities': ['text', if (vision) 'image'],
            },
            'supported_parameters': [if (vision) 'reasoning'],
          }),
      ],
    );
    final direct = _Direct();
    when(direct.getModels).thenAnswer(
      (_) async => const [
        OpenAIModel(
          id: 'catalog-probe',
          name: 'Direct probe',
          ownedBy: 'openai',
        ),
      ],
    );
    final google = _Google();
    when(google.getModels).thenAnswer(
      (_) async => const [
        GeminiModel(
          id: 'gemini-catalog-probe',
          name: 'Google probe',
          thinking: true,
        ),
      ],
    );
    final container = _container(
      [asyncGeminiServiceProvider.overrideWith((_) async => google)],
      router: router,
      direct: direct,
    );
    final notifier = container.read(modelsNotifierProvider.notifier);
    await notifier.fetchModels();
    List<UnifiedModel> directModels() => container
        .read(allModelsProvider)
        .where((model) => model.provider != ApiProviderType.openRouter)
        .toList();
    expect(directModels(), hasLength(2));
    expect(directModels().every((model) => model.supportsVision), isTrue);
    expect(directModels().every((model) => model.supportsReasoning), isTrue);
    vision = false;
    await notifier.refreshRefusedModel(router, 'vendor/retired');
    expect(directModels().every((model) => !model.supportsVision), isTrue);
    expect(
      directModels()
          .singleWhere((model) => model.provider == ApiProviderType.google)
          .supportsReasoning,
      isTrue,
    );
    expect(
      directModels()
          .singleWhere((model) => model.provider == ApiProviderType.openAi)
          .supportsReasoning,
      isFalse,
    );
    verify(direct.getModels).called(1);
    verify(google.getModels).called(1);
    container.dispose();
    await tester.pump();
  });

  testWidgets('partial refresh retains cached Google until deconfigured', (
    tester,
  ) async {
    final direct = _Direct();
    when(direct.getModels).thenAnswer(
      (_) async => const [
        OpenAIModel(id: 'gpt-4o', name: 'GPT', ownedBy: 'openai'),
      ],
    );
    final google = _Google();
    when(google.getModels).thenAnswer(
      (_) async => const [GeminiModel(id: 'gemini-2.5-flash', name: 'Gemini')],
    );
    var configured = true;
    final container = _container([
      asyncGeminiServiceProvider.overrideWith(
        (_) async => configured ? google : null,
      ),
    ], direct: direct);
    final notifier = container.read(modelsNotifierProvider.notifier);
    await notifier.fetchModels();
    container.read(selectedModelKeyProvider.notifier).state =
        'google:gemini-2.5-flash';
    expect(container.read(selectedModelProvider), isNotNull);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final pending = Completer<List<GeminiModel>>();
    when(google.getModels).thenAnswer((_) => pending.future);
    final refresh = notifier.fetchModels(forceRefresh: true);
    await tester.pump();
    expect(container.read(selectedModelProvider), isNotNull);
    pending.completeError(StateError('transient'));
    await refresh;
    expect(container.read(allModelsProvider), hasLength(2));
    expect(container.read(selectedModelProvider), isNotNull);
    expect(
      container.read(modelsNotifierProvider).failure,
      ModelCatalogFailure.providerErrors,
    );
    expect(
      logs,
      contains(
        allOf(
          contains('event=model.catalog_provider.failed'),
          contains('provider=google'),
        ),
      ),
    );
    configured = false;
    container.invalidate(asyncGeminiServiceProvider);
    await notifier.fetchModels(forceRefresh: true);
    expect(container.read(allModelsProvider).map((m) => m.provider), [
      ApiProviderType.openAi,
    ]);
    expect(container.read(selectedModelProvider), isNull);
    container.dispose();
    await tester.pump();
  });

  for (final change in ['remove', 'disable', 'reroute']) {
    testWidgets('cached local catalog is dropped immediately on $change', (
      tester,
    ) async {
      final direct = _Direct();
      when(direct.getModels).thenAnswer(
        (_) async => const [
          OpenAIModel(id: 'gpt-4o', name: 'GPT', ownedBy: 'openai'),
        ],
      );
      final local = _Local();
      var endpoint = _endpoint(0);
      var enabled = [endpoint];
      when(
        () => local.getModels(
          endpointId: endpoint.id,
          endpointName: endpoint.name,
        ),
      ).thenAnswer(
        (_) async => [
          SelfHostedModel(
            id: 'cached',
            endpointId: endpoint.id,
            endpointName: endpoint.name,
          ),
        ],
      );
      final container = _container([
        enabledSelfHostedEndpointsProvider.overrideWith((_) => enabled),
        selfHostedServiceProvider(endpoint.id).overrideWith((_) async => local),
      ], direct: direct);
      final notifier = container.read(modelsNotifierProvider.notifier);
      await notifier.fetchModels();
      expect(container.read(allModelsProvider), hasLength(2));
      when(
        () => local.getModels(
          endpointId: endpoint.id,
          endpointName: endpoint.name,
        ),
      ).thenThrow(StateError('transient'));
      await notifier.fetchModels(forceRefresh: true);
      expect(container.read(allModelsProvider), hasLength(2));
      if (change == 'reroute') {
        endpoint = endpoint.copyWith(baseUrl: 'http://localhost:9876/v1');
        enabled = [endpoint];
      } else {
        enabled = [];
      }
      container.invalidate(enabledSelfHostedEndpointsProvider);
      await tester.pump();
      expect(container.read(allModelsProvider).map((m) => m.provider), [
        ApiProviderType.openAi,
      ]);
      expect(container.read(modelsNotifierProvider).lastFetched, isNull);
      final pending = Completer<List<OpenAIModel>>();
      when(direct.getModels).thenAnswer((_) => pending.future);
      final refresh = notifier.fetchModels(forceRefresh: true);
      expect(container.read(allModelsProvider).map((m) => m.provider), [
        ApiProviderType.openAi,
      ]);
      pending.complete(const [
        OpenAIModel(id: 'gpt-4o', name: 'GPT', ownedBy: 'openai'),
      ]);
      await refresh;
      expect(container.read(allModelsProvider).map((m) => m.provider), [
        ApiProviderType.openAi,
      ]);
      container.dispose();
      await tester.pump();
    });
  }

  testWidgets('disabled endpoint cannot republish late discovery models', (
    tester,
  ) async {
    final endpoint = _endpoint(0);
    var enabled = [endpoint];
    final local = _Local();
    final response = Completer<List<SelfHostedModel>>();
    when(
      () =>
          local.getModels(endpointId: endpoint.id, endpointName: endpoint.name),
    ).thenAnswer((_) => response.future);
    final container = _container([
      enabledSelfHostedEndpointsProvider.overrideWith((_) => enabled),
      selfHostedServiceProvider(endpoint.id).overrideWith((_) async => local),
    ]);
    final notifier = container.read(modelsNotifierProvider.notifier);
    final pending = notifier.fetchModels();
    await tester.pump();
    enabled = [];
    container.invalidate(enabledSelfHostedEndpointsProvider);
    await tester.pump();
    response.complete([
      SelfHostedModel(
        id: 'late',
        endpointId: endpoint.id,
        endpointName: endpoint.name,
      ),
    ]);
    await pending;
    expect(container.read(allModelsProvider), isEmpty);
    container.dispose();
    await tester.pump();
  });

  testWidgets(
    'healthy catalog and selection publish during twelve local stalls',
    (tester) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final router = _Router();
        when(
          () => router.getModelsWithZdrInfo(),
        ).thenAnswer((_) async => [_routerModel(zdr: true)]);
        final endpoints = List.generate(13, _endpoint);
        final pending = <Completer<List<SelfHostedModel>>>[];
        var started = 0;
        final container = _container(
          [
            for (final endpoint in endpoints)
              selfHostedServiceProvider(endpoint.id).overrideWith((_) async {
                final service = _Local();
                when(
                  () => service.getModels(
                    endpointId: endpoint.id,
                    endpointName: endpoint.name,
                  ),
                ).thenAnswer((_) {
                  started++;
                  if (endpoint.id == 'local-3') {
                    return Future.value([
                      SelfHostedModel(
                        id: 'local-model',
                        endpointId: endpoint.id,
                        endpointName: endpoint.name,
                      ),
                    ]);
                  }
                  final response = Completer<List<SelfHostedModel>>();
                  pending.add(response);
                  return response.future;
                });
                return service;
              }),
          ],
          router: router,
          endpoints: endpoints,
        );
        final notifier = container.read(modelsNotifierProvider.notifier);
        final load = notifier.fetchModels();
        var finished = false;
        unawaited(load.then((_) => finished = true));
        container.read(selectedModelKeyProvider.notifier).state =
            'openRouter:openai/catalog-probe';
        await clock.flushMicrotasks();
        expect(finished, isFalse);
        expect(container.read(modelsNotifierProvider).isLoading, isFalse);
        expect(
          container.read(selectedModelProvider)?.id,
          'openai/catalog-probe',
        );
        expect(container.read(allModelsProvider), hasLength(2));
        // Four stalled requests occupy the pool; a healthy fourth endpoint
        // already freed its slot for the fifth, without waiting for a timeout.
        expect(started, 5);
        expect(pending, hasLength(4));
        container.read(_privacy.notifier).state = true;
        await clock.flushMicrotasks();
        expect(container.read(modelsProvider).map((m) => m.provider), [
          ApiProviderType.openRouter,
        ]);
        for (final expectedStarted in [9, 13, 13]) {
          await clock.elapse(const Duration(seconds: 15));
          expect(started, expectedStarted);
        }
        expect(finished, isTrue);
        await load;
        expect(container.read(modelsNotifierProvider).models, hasLength(2));
        final timeouts = logs.where(
          (line) => line.contains('event=model.catalog_provider.timed_out'),
        );
        expect(timeouts, hasLength(12));
        expect(
          timeouts.every((line) => line.contains('endpointId=local_')),
          isTrue,
        );
        expect(logs.join(), isNot(contains('PRIVATE_CATALOG_CANARY')));
        // Late results must not append models to the completed attempt.
        for (final response in pending) {
          response.complete([
            const SelfHostedModel(
              id: 'late',
              endpointId: 'retired',
              endpointName: 'private',
            ),
          ]);
        }
        await clock.flushMicrotasks();
        expect(container.read(allModelsProvider), hasLength(2));
        container.dispose();
        expect(clock.pendingTimers, isEmpty);
      });
    },
  );

  testWidgets('late OpenRouter enriches already usable direct capabilities', (
    tester,
  ) async {
    final router = _Router();
    final pending = Completer<List<OpenRouterModel>>();
    when(() => router.getModelsWithZdrInfo()).thenAnswer((_) => pending.future);
    final direct = _Direct();
    when(() => direct.getModels()).thenAnswer(
      (_) async => [
        const OpenAIModel(
          id: 'catalog-probe',
          name: 'Probe',
          ownedBy: 'openai',
        ),
      ],
    );
    final container = _container([], router: router, direct: direct);
    final load = container.read(modelsNotifierProvider.notifier).fetchModels();
    await tester.pump();
    expect(
      container.read(allModelsProvider).single.provider,
      ApiProviderType.openAi,
    );
    expect(container.read(modelsNotifierProvider).isLoading, isFalse);
    expect(container.read(allModelsProvider).single.supportsVision, isFalse);
    final overrides =
        container.read(modelCapabilityOverridesProvider.notifier) as _Overrides;
    overrides.replace(
      ModelCapabilityOverrides(
        learnedRejections: {
          'openAi:catalog-probe': {ModelCapability.audio: DateTime(2026)},
        },
        user: {
          'openAi:catalog-probe': {ModelCapability.tools: true},
        },
      ),
    );
    pending.complete([_routerModel()]);
    await load;
    final model = container
        .read(allModelsProvider)
        .singleWhere((model) => model.provider == ApiProviderType.openAi);
    expect(model.supportsVision, isTrue);
    expect(
      model.capabilities?.decisionFor(ModelCapability.vision)?.source,
      CapabilitySource.openRouterCatalog,
    );
    expect(model.supportsAudio, isFalse);
    expect(
      model.capabilities?.decisionFor(ModelCapability.audio)?.source,
      CapabilitySource.learnedRejection,
    );
    expect(model.supportsTools, isFalse);
    expect(container.read(openRouterCatalogIndexProvider).length, 1);
    container.dispose();
    await tester.pump();
  });

  for (final boundary in ['account', 'dispose', 'deadline']) {
    testWidgets('$boundary fences pending lookup and queued endpoints', (
      tester,
    ) async {
      await SettlementTimerProbe(tester.pump).run((clock) async {
        final pending = Completer<SelfHostedService?>();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var lookups = 0;
        final endpoints = List.generate(8, _endpoint);
        final container = _container([
          for (final endpoint in endpoints)
            selfHostedServiceProvider(endpoint.id).overrideWith((_) {
              lookups++;
              return pending.future;
            }),
        ], endpoints: endpoints);
        final subscription = container.listen(
          modelsNotifierProvider,
          (_, _) {},
        );
        final load = container
            .read(modelsNotifierProvider.notifier)
            .fetchModels();
        var settled = false;
        unawaited(load.then((_) => settled = true));
        await clock.flushMicrotasks();
        expect(lookups, 4);
        if (boundary == 'account') {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(
                LocalDataIdentity.authenticated('next-synthetic-account'),
              );
          await clock.flushMicrotasks();
        } else if (boundary == 'dispose') {
          container.dispose();
        } else {
          await clock.elapse(const Duration(seconds: 15));
          expect(lookups, 8);
          await clock.elapse(const Duration(seconds: 15));
          await load;
          expect(
            container.read(modelsNotifierProvider).failure,
            ModelCatalogFailure.providerErrors,
          );
          expect(
            logs.where(
              (line) => line.contains('event=model.catalog_provider.timed_out'),
            ),
            hasLength(8),
          );
        }
        if (boundary != 'deadline') {
          await clock.flushMicrotasks();
          expect(
            settled,
            isTrue,
            reason: 'retirement settles without discovery',
          );
          expect(clock.pendingTimers, isEmpty);
        }
        final service = _Local();
        pending.complete(service);
        await clock.flushMicrotasks();
        await load;
        verifyNever(
          () => service.getModels(
            endpointId: any(named: 'endpointId'),
            endpointName: any(named: 'endpointName'),
          ),
        );
        if (boundary != 'deadline') expect(lookups, 4);
        if (boundary != 'dispose') {
          expect(container.read(allModelsProvider), isEmpty);
          subscription.close();
          container.dispose();
        }
        expect(clock.pendingTimers, isEmpty);
      });
    });
  }
}
