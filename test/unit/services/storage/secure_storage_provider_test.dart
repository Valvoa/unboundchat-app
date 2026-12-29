// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/self_hosted/data/providers/self_hosted_providers.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _UnavailableStorage extends SecureStorageService {
  int reads = 0;

  @override
  Future<List<ApiProvider>> getConfiguredProviders() async {
    reads++;
    throw ApiKeyConfigurationReadException();
  }
}

class _CodexOnlyStorage extends SecureStorageService {
  @override
  Future<List<ApiProvider>> getConfiguredProviders() async => const [];

  @override
  Future<String?> readCodexCredentials() async => 'connected';
}

void main() {
  test('ChatGPT subscription alone is a configured send path', () async {
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(_CodexOnlyStorage()),
        hasEnabledSelfHostedEndpointsProvider.overrideWithValue(false),
      ],
    );
    addTearDown(container.dispose);
    expect(await container.read(hasAnyApiKeyProvider.future), isTrue);
  });

  for (final hasSelfHosted in [true, false]) {
    test('vault unavailable with enabled self-hosted=$hasSelfHosted', () async {
      final storage = _UnavailableStorage();
      final container = ProviderContainer(
        retry: (_, _) => null,
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          hasEnabledSelfHostedEndpointsProvider.overrideWithValue(
            hasSelfHosted,
          ),
        ],
      );
      addTearDown(container.dispose);
      if (hasSelfHosted) {
        expect(await container.read(hasAnyApiKeyProvider.future), isTrue);
        expect(storage.reads, 0);
      } else {
        await expectLater(
          container.read(hasAnyApiKeyProvider.future),
          throwsA(isA<ApiKeyConfigurationReadException>()),
        );
        expect(storage.reads, 1);
      }
    });
  }
}
