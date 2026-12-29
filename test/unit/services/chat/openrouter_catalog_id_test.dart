// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/chat/openrouter_catalog_id.dart';

void main() {
  test('maps direct vendor ids into the OpenRouter namespace', () {
    expect(
      openRouterCatalogId(ApiProviderType.google, 'gemini-3.8-flash'),
      'google/gemini-3.8-flash',
    );
    expect(
      openRouterCatalogId(ApiProviderType.google, 'models/Gemini-2.5-Pro'),
      'google/gemini-2.5-pro',
    );
    expect(
      openRouterCatalogId(ApiProviderType.openAi, 'gpt-4o'),
      'openai/gpt-4o',
    );
    expect(openRouterCatalogId(ApiProviderType.google, 'models/'), isNull);
    expect(
      openRouterCatalogId(ApiProviderType.openRouter, 'google/gemini'),
      isNull,
    );
    expect(openRouterCatalogId(ApiProviderType.selfHosted, 'e/m'), isNull);
  });

  test('finds only the OpenRouter entry for the same model', () {
    const direct = UnifiedModel(
      id: 'gemini-3.8-flash',
      name: 'Gemini 3.8 Flash',
      provider: ApiProviderType.google,
    );
    const twin = UnifiedModel(
      id: 'google/gemini-3.8-flash',
      name: 'Gemini 3.8 Flash',
      provider: ApiProviderType.openRouter,
    );
    const catalog = [
      direct,
      UnifiedModel(
        id: 'google/gemini-3.8-flash-lite',
        name: 'Lite',
        provider: ApiProviderType.openRouter,
      ),
      twin,
    ];

    expect(findOpenRouterCatalogTwin(catalog, direct), same(twin));
    expect(findOpenRouterCatalogTwin(const [direct], direct), isNull);
  });
}
