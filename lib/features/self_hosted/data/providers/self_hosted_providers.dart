// SPDX-License-Identifier: MIT
import '../../../../core/network/http_client_factory.dart';
import '../../../../services/privacy/ai_transfer_consent_provider.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import '../../../../core/local_data/local_data_identity.dart';

import '../../../../services/storage/secure_storage_provider.dart';
import '../../../self_hosted/domain/models/self_hosted_api_key_edit.dart';
import '../../../self_hosted/domain/models/self_hosted_endpoint.dart';
import '../../data/repositories/self_hosted_endpoint_repository.dart';
import '../../../../services/api/self_hosted_service.dart';
import '../../../../services/models/capability_error_classifier.dart';

/// Provider for the self-hosted endpoint repository.
final selfHostedEndpointRepositoryProvider =
    Provider<SelfHostedEndpointRepository>((ref) {
      final secureStorage = ref.watch(secureStorageProvider);
      return SelfHostedEndpointRepository(
        secureStorage: secureStorage,
        identity: ref.watch(localDataIdentityProvider),
      );
    });

/// State notifier that manages the list of self-hosted endpoints.
class SelfHostedEndpointsNotifier
    extends AsyncNotifier<List<SelfHostedEndpoint>> {
  late SelfHostedEndpointRepository _repository;

  @override
  Future<List<SelfHostedEndpoint>> build() {
    _repository = ref.watch(selfHostedEndpointRepositoryProvider);
    return _repository.getEndpoints();
  }

  Future<void> _load() async {
    try {
      final endpoints = await _repository.getEndpoints();
      state = AsyncValue.data(endpoints);
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  Future<void> refresh() async => _load();

  Future<SelfHostedEndpoint> addEndpoint({
    required String name,
    required String baseUrl,
    String? apiKey,
  }) async {
    final endpoint = await _repository.addEndpoint(
      name: name,
      baseUrl: baseUrl,
      apiKey: apiKey,
    );
    await _load();
    return endpoint;
  }

  Future<void> updateEndpoint(
    SelfHostedEndpoint updated, {
    required SelfHostedApiKeyEdit apiKeyEdit,
  }) async {
    await _repository.updateEndpoint(updated, apiKeyEdit: apiKeyEdit);
    await _load();
  }

  Future<void> deleteEndpoint(String endpointId) async {
    await _repository.deleteEndpoint(endpointId);
    await _load();
  }

  Future<void> toggleEndpoint(String endpointId, bool isEnabled) async {
    await _repository.toggleEndpoint(endpointId, isEnabled);
    await _load();
  }
}

/// Provider for the list of self-hosted endpoints.
final selfHostedEndpointsProvider =
    AsyncNotifierProvider<
      SelfHostedEndpointsNotifier,
      List<SelfHostedEndpoint>
    >(SelfHostedEndpointsNotifier.new);

/// Provider for enabled self-hosted endpoints only.
final enabledSelfHostedEndpointsProvider = Provider<List<SelfHostedEndpoint>>((
  ref,
) {
  final endpointsAsync = ref.watch(selfHostedEndpointsProvider);
  return endpointsAsync.whenOrNull(
        data: (endpoints) => endpoints.where((e) => e.isEnabled).toList(),
      ) ??
      [];
});

/// Provider for a SelfHostedService instance for a given endpoint ID.
final selfHostedServiceProvider =
    FutureProvider.family<SelfHostedService?, String>((ref, endpointId) async {
      final repository = ref.watch(selfHostedEndpointRepositoryProvider);
      final endpointsAsync = ref.watch(selfHostedEndpointsProvider);

      final endpoints = endpointsAsync.whenOrNull(data: (e) => e);
      if (endpoints == null) return null;

      SelfHostedEndpoint? endpoint;
      for (final e in endpoints) {
        if (e.id == endpointId) {
          endpoint = e;
          break;
        }
      }

      if (endpoint == null || !endpoint.isEnabled) return null;

      if (ref.watch(aiTransferConsentApplePlatformProvider)) {
        endpoint = await repository.ensureConsentRoutingRevision(endpointId);
        if (endpoint == null || !endpoint.isEnabled) return null;
      }
      final apiKey = await repository.getApiKey(endpointId);
      final capturedEndpoint = endpoint;
      Future<bool> endpointIsCurrent() async {
        if (!ref.mounted) return false;
        final current = await repository.isEndpointCurrent(
          capturedEndpoint,
          apiKey,
        );
        return ref.mounted && current;
      }

      return SelfHostedService(
        httpClientFactory: ref.watch(httpClientFactoryProvider),
        baseUrl: endpoint.baseUrl,
        storedCredential: true,
        apiKey: apiKey,
        endpointId: endpointId,
        routingRevision: endpoint.routingRevision,
        capabilityRejections: ref.watch(capabilityRejectionReporterProvider),
        endpointIsCurrent: endpointIsCurrent,
        consentAdmission: createAiTransferClientAdmission(
          ref,
          endpointIsCurrent,
        ),
      );
    });

/// Provider to check if any enabled self-hosted endpoints exist.
final hasEnabledSelfHostedEndpointsProvider = Provider<bool>((ref) {
  final endpoints = ref.watch(enabledSelfHostedEndpointsProvider);
  return endpoints.isNotEmpty;
});
