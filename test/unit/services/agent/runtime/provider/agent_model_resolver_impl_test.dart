// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/provider/agent_model_resolver_impl.dart';
import 'package:unboundchat/services/api/openrouter/openrouter_client.dart';

final _resolverProvider = Provider<AgentModelResolverImpl>(
  (ref) => AgentModelResolverImpl(ref),
);

void main() {
  test(
    'confirmed tool-capable auto fallback keeps its own catalog data',
    () async {
      const auto = UnifiedModel(
        id: 'openrouter/auto',
        name: 'Auto',
        provider: ApiProviderType.openRouter,
        supportsTools: true,
      );
      final container = ProviderContainer(
        overrides: [
          allModelsProvider.overrideWithValue(const [auto]),
        ],
      );
      addTearDown(container.dispose);
      expect(
        await container
            .read(_resolverProvider)
            .fallbackFor(
              const UnifiedModel(
                id: 'supported/primary',
                name: 'Primary',
                provider: ApiProviderType.openRouter,
                supportsTools: true,
              ),
            ),
        same(auto),
      );
    },
  );

  test('tool fallback cannot borrow capabilities from the primary', () async {
    final container = ProviderContainer(
      overrides: [
        allModelsProvider.overrideWithValue(const [
          UnifiedModel(
            id: 'openrouter/auto',
            name: 'Auto',
            provider: ApiProviderType.openRouter,
          ),
        ]),
      ],
    );
    addTearDown(container.dispose);
    expect(
      await container
          .read(_resolverProvider)
          .fallbackFor(
            const UnifiedModel(
              id: 'supported/primary',
              name: 'Primary',
              provider: ApiProviderType.openRouter,
              supportsTools: true,
            ),
          ),
      isNull,
    );
  });

  const model = UnifiedModel(
    id: 'anthropic/test',
    name: 'Test',
    provider: ApiProviderType.openRouter,
    supportsTools: true,
  );

  test(
    'free-tier proxy uses the plain surface despite catalog tool support',
    () async {
      final container = ProviderContainer(
        overrides: [
          asyncOpenRouterServiceProvider.overrideWith(
            (_) async => OpenRouterService.freeTier(
              deviceId: '00000000-0000-4000-8000-000000000001',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      await container.read(asyncOpenRouterServiceProvider.future);
      expect(
        container.read(_resolverProvider).profileFor(model).supportsTools,
        isFalse,
      );
    },
  );

  test('a direct OpenRouter key retains the model tool surface', () async {
    final container = ProviderContainer(
      overrides: [
        asyncOpenRouterServiceProvider.overrideWith(
          (_) async => OpenRouterService(apiKey: 'fixture'),
        ),
      ],
    );
    addTearDown(container.dispose);
    await container.read(asyncOpenRouterServiceProvider.future);
    expect(
      container.read(_resolverProvider).profileFor(model).supportsTools,
      isTrue,
    );
  });
}
