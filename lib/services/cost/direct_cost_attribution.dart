// SPDX-License-Identifier: MIT
import '../../core/utils/hash_utils.dart';
import '../../features/models/data/repositories/model_repository.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../storage/secure_storage_service.dart';

/// The cost-ledger key bucket for a generation billed by [provider] directly.
///
/// Chat and agent turns share it, so one direct key's spend lands in one
/// bucket whichever surface made the call. The raw key is never stored.
Future<String> directProviderCostKeyHash(
  SecureStorageService storage,
  ApiProviderType provider,
) async {
  final storageProvider = switch (provider) {
    ApiProviderType.openAi => ApiProvider.openAi,
    ApiProviderType.google => ApiProvider.google,
    _ => null,
  };
  final bucket = 'direct_${provider.name}';
  if (storageProvider == null) return '$bucket:unknown';

  try {
    final apiKey = await storage.getApiKey(storageProvider);
    if (apiKey == null || apiKey.isEmpty) return '$bucket:unknown';
    return hashApiKeyForCostBucket(bucket: bucket, apiKey: apiKey);
  } catch (error) {
    AppLogger.instance.event(
      LogEvents.analyticsCostAttributionDegraded,
      fields: {'provider': LogValue.name(provider)},
      error: error,
    );
    return '$bucket:unknown';
  }
}
