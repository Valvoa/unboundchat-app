// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/network/http_client_factory.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_provider.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../shared/providers/pending_identity_action.dart';
import '../../../../shared/providers/connectivity_provider.dart';
import '../../../models/data/repositories/model_repository.dart';
import '../../data/providers/settings_sync_controller.dart';
import '../../data/repositories/api_key_repository_impl.dart';
import '../../domain/entities/api_key.dart';
import '../../domain/repositories/api_key_repository.dart';
import '../../../../services/storage/secure_storage_service.dart';

/// Provider for the API key repository
final apiKeyRepositoryProvider = Provider<ApiKeyRepository>((ref) {
  final storage = ref.watch(secureStorageProvider);
  final repository = ApiKeyRepositoryImpl(
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    storage: storage,
  );
  ref.onDispose(repository.cancelPendingValidations);
  return repository;
});

/// Provider for configured API keys
final configuredApiKeysProvider = FutureProvider<List<ApiKey>>((ref) async {
  final repository = ref.watch(apiKeyRepositoryProvider);
  final storage = ref.watch(secureStorageProvider);
  final keys = await repository.getConfiguredKeys();
  return Future.wait(
    keys.map(
      (key) async => key.copyWith(
        isValid:
            key.isValid &&
            !await _isKeyUnverified(repository, storage, key.provider),
      ),
    ),
  );
});

/// Provider to check if a specific provider has an API key
final hasApiKeyProvider = FutureProvider.family<bool, ApiProvider>((
  ref,
  provider,
) async {
  try {
    final repository = ref.watch(apiKeyRepositoryProvider);
    return await repository.hasApiKey(provider);
  } catch (error, stackTrace) {
    AppLogger.instance.event(
      LogEvents.settingsApiKeyStatusLoadFailed,
      fields: {'provider': LogValue.name(provider)},
      error: error,
      stackTrace: stackTrace,
    );
    rethrow;
  }
});

/// Provider to get the API key for a specific provider
final apiKeyProvider = FutureProvider.family<String?, ApiProvider>((
  ref,
  provider,
) async {
  final repository = ref.watch(apiKeyRepositoryProvider);
  return repository.getApiKey(provider);
});

String _verificationStorageKey(ApiProvider provider) =>
    'api_key_verification_${provider.name}';

String _keyFingerprint(String key) =>
    sha256.convert(utf8.encode(key)).toString();

/// A saved key whose last validation could not reach a verdict.
final apiKeyUnverifiedProvider = FutureProvider.family<bool, ApiProvider>((
  ref,
  provider,
) async {
  final repository = ref.watch(apiKeyRepositoryProvider);
  final storage = ref.watch(secureStorageProvider);
  // Sync already invalidates presence; follow that refresh even when a
  // replacement leaves the provider configured.
  final hasKey = ref.watch(hasApiKeyProvider(provider).future);
  if (!await hasKey) return false;
  return _isKeyUnverified(repository, storage, provider);
});

Future<bool> _isKeyUnverified(
  ApiKeyRepository repository,
  SecureStorageService storage,
  ApiProvider provider,
) async {
  final key = await repository.getApiKey(provider);
  if (key == null) return false;
  final String? marker;
  try {
    marker = await storage.read(_verificationStorageKey(provider));
  } catch (error) {
    // An unreadable record must not turn every configured key into an
    // error; the key keeps the status it had before verification existed.
    AppLogger.instance.event(
      LogEvents.settingsApiKeyValidationDegraded,
      fields: {
        'provider': LogValue.name(provider),
        'phase': LogValue.token('verification_read'),
      },
      error: error,
    );
    return false;
  }
  // Only a recorded inconclusive or rejected check marks the current key.
  // Keys saved before verification existed, or synced from another device,
  // carry no marker and keep the status they always had.
  final fingerprint = _keyFingerprint(key);
  return marker == 'unverified:$fingerprint' ||
      marker == 'rejected:$fingerprint';
}

/// A rejected check of the currently stored key, whose proof was revoked.
class ApiKeyStoredKeyRejected extends ApiKeyInvalid {
  const ApiKeyStoredKeyRejected(super.message);
}

/// An unavailable network never permits saving a candidate key.
class ApiKeyValidationOffline extends ApiKeyValidationError {
  const ApiKeyValidationOffline() : super('');
}

/// A bounded check with an available network but no verdict in time.
class ApiKeyValidationTimedOut extends ApiKeyValidationError {
  const ApiKeyValidationTimedOut() : super('');
}

/// State notifier for managing API key operations
class ApiKeyNotifier extends AsyncNotifier<void> {
  late ApiKeyRepository _repository;
  final Set<CancelToken> _validations = {};

  @override
  void build() {
    _repository = ref.watch(apiKeyRepositoryProvider);
    ref.onDispose(() {
      for (final token in _validations.toList()) {
        token.cancel();
      }
    });
  }

  Future<ApiKeyValidationResult> saveAndValidate(
    ApiProvider provider,
    String rawKey,
  ) async {
    // The checked, saved and handed-off key must be one and the same value.
    final key = normalizeApiKeyInput(rawKey);
    final pendingAction = ref.read(pendingIdentityActionProvider);
    var validating = false;
    state = const AsyncValue.loading();
    try {
      final repository = _repository;
      if (ref.read(networkStatusProvider) == NetworkStatus.offline) {
        const result = ApiKeyValidationOffline();
        state = AsyncValue.error(result, StackTrace.current);
        return result;
      }
      ApiKeyValidationResult result;
      final validationToken = CancelToken();
      _validations.add(validationToken);
      validating = true;
      try {
        // The concrete repository owns its deadline and terminal diagnostic.
        // Alternate repositories still need the controller's bounded owner.
        result = repository is ApiKeyRepositoryImpl
            ? await repository.validateApiKey(
                provider,
                key,
                cancelToken: validationToken,
              )
            : await bounded<ApiKeyValidationResult>(
                Future.sync(() => repository.validateApiKey(provider, key)),
                within: InteractionBudgets.provider,
                onTimeout: LogEvents.settingsApiKeyValidationDegraded,
                fields: {'provider': LogValue.name(provider)},
              );
        // log-hygiene: ignore timeout reported by bounded via LogEvents.settingsApiKeyValidationDegraded
      } on TimeoutException {
        // No verdict in time: the key is kept, marked unverified. Any other
        // failure stays a visible validation error and saves nothing.
        result = const ApiKeyValidationTimedOut();
      } finally {
        validationToken.cancel();
        _validations.remove(validationToken);
      }
      validating = false;
      if (!ref.mounted || !identical(repository, _repository)) {
        throw const LocalDataWorkAdmissionException();
      }
      if (result is ApiKeyValidationTimedOut &&
          ref.read(networkStatusProvider) != NetworkStatus.online) {
        result = ref.read(networkStatusProvider) == NetworkStatus.offline
            ? const ApiKeyValidationOffline()
            : const ApiKeyValidationError('');
      }
      if (result is ApiKeyValidationError &&
          result is! ApiKeyValidationTimedOut) {
        state = AsyncValue.error(result, StackTrace.current);
        return result;
      }
      if (result is ApiKeyValid || result is ApiKeyValidationTimedOut) {
        await _saveApiKey(provider, key, verified: result is ApiKeyValid);
        if (!ref.mounted || !identical(repository, _repository)) {
          throw const LocalDataWorkAdmissionException();
        }
        if (result is ApiKeyValid && pendingAction != null) {
          ref
              .read(pendingIdentityActionProvider.notifier)
              .stageInFlightApiKey(
                expected: pendingAction,
                provider: provider,
                key: key,
              );
        }
      }
      if (result is ApiKeyInvalid &&
          await _revokeRejectedKey(repository, provider, key)) {
        state = const AsyncValue.data(null);
        return ApiKeyStoredKeyRejected(result.message);
      }
      state = const AsyncValue.data(null);
      return result;
    } on LocalDataWorkAdmissionException {
      rethrow;
    } catch (error, stackTrace) {
      if (error is DioException && CancelToken.isCancel(error)) {
        // bounded reports cancellation; retiring an owner is not a failed
        // credential check and must never save its candidate.
        return const ApiKeyValidationError('');
      }
      // Validation's bounded owner already reports failures and deadlines.
      // Failures after validation (such as saving) still belong to this UI.
      if (!validating) {
        AppLogger.instance.event(
          LogEvents.settingsApiKeyValidationFailed,
          fields: {
            'provider': LogValue.name(provider),
            'failureKind': LogValue.errorType(error),
          },
          stackTrace: stackTrace,
        );
      }
      final offline =
          error is SocketException ||
          (error is DioException &&
              (error.type == DioExceptionType.connectionError ||
                  error.error is SocketException));
      final result = offline
          ? const ApiKeyValidationOffline()
          : const ApiKeyValidationError('');
      if (ref.mounted) state = AsyncValue.error(result, stackTrace);
      return result;
    }
  }

  Future<bool> _revokeRejectedKey(
    ApiKeyRepository repository,
    ApiProvider provider,
    String rejectedKey,
  ) async {
    final storage = ref.read(secureStorageProvider);
    final storedKey = await repository.getApiKey(provider);
    if (!ref.mounted || !identical(repository, _repository)) {
      throw const LocalDataWorkAdmissionException();
    }
    // Rejecting a replacement must not revoke a different working key.
    if (storedKey != rejectedKey) return false;
    await storage.write(
      _verificationStorageKey(provider),
      'rejected:${_keyFingerprint(rejectedKey)}',
    );
    if (!ref.mounted || !identical(repository, _repository)) {
      throw const LocalDataWorkAdmissionException();
    }
    ref.invalidate(apiKeyUnverifiedProvider(provider));
    ref.invalidate(configuredApiKeysProvider);
    return true;
  }

  Future<void> saveForIdentityHandoff(ApiProvider provider, String key) async {
    state = const AsyncValue.loading();
    try {
      await _saveApiKey(provider, key);
      state = const AsyncValue.data(null);
    } catch (error, stackTrace) {
      if (ref.mounted) state = AsyncValue.error(error, stackTrace);
      rethrow;
    }
  }

  Future<void> _saveApiKey(
    ApiProvider provider,
    String key, {
    bool verified = false,
  }) async {
    final repository = _repository;
    final storage = ref.read(secureStorageProvider);
    // A failed marker write must not leave a new offline key looking verified.
    await storage.write(
      _verificationStorageKey(provider),
      '${verified ? 'verified' : 'unverified'}:${_keyFingerprint(key)}',
    );
    if (!ref.mounted || !identical(repository, _repository)) {
      throw const LocalDataWorkAdmissionException();
    }
    await repository.saveApiKey(provider, key);
    if (!ref.mounted || !identical(repository, _repository)) {
      throw const LocalDataWorkAdmissionException();
    }
    ref.invalidate(apiKeyUnverifiedProvider(provider));
    ref.invalidate(hasApiKeyProvider(provider));
    ref.invalidate(apiKeyProvider(provider));
    ref.invalidate(configuredApiKeysProvider);
    // Invalidate model-related providers so they re-read the API key.
    ref.invalidate(asyncOpenRouterServiceProvider);
    ref.invalidate(asyncOpenAIServiceProvider);
    ref.invalidate(asyncGeminiServiceProvider);
    ref.invalidate(hasAnyApiKeyProvider);
    ref.invalidate(configuredProvidersProvider);
    // Refresh model list to reflect the new API key.
    ref.invalidate(modelsNotifierProvider);
    _reloadModelCatalog('key_saved');

    // Sync API keys to cloud if sync is ready.
    await _syncApiKeysToCloud();
  }

  Future<void> deleteKey(ApiProvider provider) async {
    state = const AsyncValue.loading();
    try {
      final storage = ref.read(secureStorageProvider);
      await _repository.deleteApiKey(provider);
      await storage.delete(_verificationStorageKey(provider));
      ref.invalidate(apiKeyUnverifiedProvider(provider));
      ref.invalidate(hasApiKeyProvider(provider));
      ref.invalidate(apiKeyProvider(provider));
      ref.invalidate(configuredApiKeysProvider);
      // Invalidate model-related providers
      ref.invalidate(asyncOpenRouterServiceProvider);
      ref.invalidate(asyncOpenAIServiceProvider);
      ref.invalidate(asyncGeminiServiceProvider);
      ref.invalidate(hasAnyApiKeyProvider);
      ref.invalidate(configuredProvidersProvider);
      // Refresh model list to reflect removed API key
      ref.invalidate(modelsNotifierProvider);
      _reloadModelCatalog('key_deleted');

      // Sync API keys to cloud if sync is ready
      await _syncApiKeysToCloud();

      state = const AsyncValue.data(null);
    } catch (e, st) {
      state = AsyncValue.error(e, st);
    }
  }

  /// The rebuilt catalog starts empty and loads nothing by itself; reload it
  /// without making the key change wait for the network.
  void _reloadModelCatalog(String operation) {
    runDetachedAction(
      event: LogEvents.modelCatalogRefreshFailed,
      action: () => ref.read(modelsNotifierProvider.notifier).fetchModels(),
      fields: {'operation': LogValue.token(operation)},
    );
  }

  /// Push API keys to cloud if sync is configured
  Future<void> _syncApiKeysToCloud() async {
    try {
      final isSyncReady = ref.read(isSyncReadyProvider);
      if (!isSyncReady) {
        AppLogger.instance.event(
          LogEvents.settingsApiKeySyncTrace,
          fields: {'state': LogValue.token('not_ready')},
        );
        return;
      }

      await ref.read(settingsSyncControllerProvider).pushApiKeysIfReady();
    } catch (e) {
      // Don't fail the save operation if sync fails
      AppLogger.instance.event(LogEvents.settingsApiKeySyncDegraded, error: e);
    }
  }
}

final apiKeyNotifierProvider = AsyncNotifierProvider<ApiKeyNotifier, void>(
  ApiKeyNotifier.new,
);
