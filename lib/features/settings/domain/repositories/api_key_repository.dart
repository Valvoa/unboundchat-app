// SPDX-License-Identifier: MIT
import '../../../../services/storage/secure_storage_service.dart';
import '../entities/api_key.dart';

/// Abstract repository for API key management
abstract class ApiKeyRepository {
  /// Add or update an API key
  Future<void> saveApiKey(ApiProvider provider, String key);

  /// Get API key for a provider (returns null if not set)
  Future<String?> getApiKey(ApiProvider provider);

  /// Delete API key for a provider
  Future<void> deleteApiKey(ApiProvider provider);

  /// Check if API key exists for a provider
  Future<bool> hasApiKey(ApiProvider provider);

  /// Validate an API key with the provider's API
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  );

  /// Get all configured API key metadata (not the keys themselves)
  Future<List<ApiKey>> getConfiguredKeys();
}
