// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/services/agent/runtime/provider/fallback_model_resolver.dart';

void main() {
  const model = UnifiedModel(
    id: 'vendor/plain',
    name: 'Plain',
    provider: ApiProviderType.openRouter,
    supportsTools: false,
  );
  const auto = UnifiedModel(
    id: 'openrouter/auto',
    name: 'Auto',
    provider: ApiProviderType.openRouter,
    supportsTools: false,
  );
  final resolver = Provider((ref) => FallbackModelResolver(ref));
  for (final present in [false, true]) {
    test('fallback requires catalog membership: $present', () async {
      final container = ProviderContainer(
        overrides: [
          allModelsProvider.overrideWithValue([if (present) auto]),
        ],
      );
      addTearDown(container.dispose);
      expect(
        await container.read(resolver).fallbackFor(model),
        present ? same(auto) : isNull,
      );
    });
  }
}
