// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/local_data/local_data_identity.dart';
import '../../features/self_hosted/data/providers/self_hosted_providers.dart';
import '../analytics/engagement_analytics_service.dart';
import 'secure_storage_service.dart';

/// Provider for the secure storage service
final secureStorageProvider = Provider<SecureStorageService>((ref) {
  return SecureStorageService(
    engagement: ref.watch(engagementAnalyticsServiceProvider),
    localDataIdentity: ref.watch(localDataIdentityProvider),
  );
});

/// Provider to check if any API key or self-hosted endpoint is configured
final hasAnyApiKeyProvider = FutureProvider<bool>((ref) async {
  // A known enabled endpoint is already a usable send path, even if the
  // credential vault is temporarily unavailable for other providers.
  if (ref.watch(hasEnabledSelfHostedEndpointsProvider)) return true;
  final storage = ref.watch(secureStorageProvider);
  final providers = await storage.getConfiguredProviders();
  if (providers.isNotEmpty) return true;
  return await storage.readCodexCredentials() != null;
});

/// Provider to get list of configured providers
final configuredProvidersProvider = FutureProvider<List<ApiProvider>>((
  ref,
) async {
  final storage = ref.watch(secureStorageProvider);
  return storage.getConfiguredProviders();
});
