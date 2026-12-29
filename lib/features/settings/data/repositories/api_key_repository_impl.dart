// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import '../../../../core/network/http_client_factory.dart';
import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/api/api_logging_interceptor.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/storage/secure_storage_service.dart';
import '../../domain/entities/api_key.dart';
import '../../domain/repositories/api_key_repository.dart';

/// Storage-backed implementation of [ApiKeyRepository].
///
/// API keys are persisted via [SecureStorageService] (OS keychain on
/// macOS/iOS, Credential Manager on Windows, Keystore on Android) — never
/// in SharedPreferences or the Drift database. The in-memory
/// [_keyAddedAt] map tracks when each provider's key was last saved so
/// the UI can show "added today" / "added N days ago" without round-
/// tripping to secure storage.
///
/// The bundled [Dio] instance is reserved for provider-side validation
/// calls (e.g. probing `/key` to verify a freshly-pasted key).
class ApiKeyRepositoryImpl implements ApiKeyRepository {
  final SecureStorageService _storage;
  final Dio _dio;
  final Set<CancelToken> _validations = {};

  /// Retiring the account-scoped repository retires its transports as well.
  void cancelPendingValidations() {
    for (final token in _validations.toList()) {
      token.cancel();
    }
  }

  // Track when keys were added (in-memory, refreshed on app start)
  final Map<ApiProvider, DateTime> _keyAddedAt = {};

  ApiKeyRepositoryImpl({
    required SecureStorageService storage,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
  }) : _storage = storage,
       _dio =
           dio ??
           httpClientFactory(
             BaseOptions(
               connectTimeout: InteractionBudgets.provider,
               sendTimeout: InteractionBudgets.provider,
               receiveTimeout: InteractionBudgets.provider,
             ),
           ) {
    ApiLoggingInterceptor.attachTo(_dio);
  }

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {
    await _storage.saveApiKey(provider, key);
    _keyAddedAt[provider] = DateTime.now();
  }

  @override
  Future<String?> getApiKey(ApiProvider provider) async {
    return _storage.getApiKey(provider);
  }

  @override
  Future<void> deleteApiKey(ApiProvider provider) async {
    await _storage.deleteApiKey(provider);
    _keyAddedAt.remove(provider);
  }

  @override
  Future<bool> hasApiKey(ApiProvider provider) async {
    return _storage.hasApiKey(provider);
  }

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key, {
    CancelToken? cancelToken,
  }) async {
    if (!isHeaderSafeApiKey(key)) {
      // No such key can be valid. As a bearer header, dart:io would refuse
      // it only after connecting, with the key in the FormatException text.
      AppLogger.instance.event(
        LogEvents.settingsApiKeyValidationDegraded,
        fields: {
          'provider': LogValue.name(provider),
          'reason': LogValue.token('key_invalid_characters'),
          'errorCode': LogValue.errorCode(
            AppErrorCode.operationInvalidArgument,
          ),
        },
      );
      return const ApiKeyInvalid('Invalid API key');
    }
    final token = cancelToken ?? CancelToken();
    _validations.add(token);
    try {
      return await bounded(
        _validate(provider, key, token),
        within: InteractionBudgets.provider,
        onTimeout: LogEvents.settingsApiKeyValidationDegraded,
        fields: {'provider': LogValue.name(provider)},
      );
    } finally {
      // Future.timeout does not own the HTTP request. Retire the exact
      // transport on all terminal paths, including an expired outer owner.
      token.cancel();
      _validations.remove(token);
    }
  }

  Future<ApiKeyValidationResult> _validate(
    ApiProvider provider,
    String key,
    CancelToken token,
  ) async {
    try {
      switch (provider) {
        case ApiProvider.openRouter:
          return await _validateOpenRouterKey(key, token);
        case ApiProvider.openAi:
          return await _validateOpenAiKey(key, token);
        case ApiProvider.google:
          return await _validateGoogleKey(key, token);
      }
    } catch (e) {
      // bounded in validateApiKey owns the exported terminal diagnostic.
      // Keep transport causes intact: the controller must distinguish a real
      // timeout from a lost connection before deciding whether it can save.
      if (e is DioException &&
          e.error is! SocketException &&
          (e.type == DioExceptionType.connectionTimeout ||
              e.type == DioExceptionType.sendTimeout ||
              e.type == DioExceptionType.receiveTimeout)) {
        throw TimeoutException('API key validation timed out');
      }
      rethrow;
    }
  }

  @override
  Future<List<ApiKey>> getConfiguredKeys() async {
    final keys = <ApiKey>[];
    for (final provider in ApiProvider.values) {
      if (await hasApiKey(provider)) {
        keys.add(
          ApiKey(
            provider: provider,
            addedAt: _keyAddedAt[provider] ?? DateTime.now(),
            isValid: true,
          ),
        );
      }
    }
    return keys;
  }

  Future<ApiKeyValidationResult> _validateOpenRouterKey(
    String key,
    CancelToken token,
  ) async {
    final response = await _dio.get(
      'https://openrouter.ai/api/v1/key',
      cancelToken: token,
      options: Options(
        sendTimeout: InteractionBudgets.provider,
        receiveTimeout: InteractionBudgets.provider,
        headers: {'Authorization': 'Bearer $key'},
        validateStatus: (status) => true,
      ),
    );

    if (response.statusCode == 200) {
      return const ApiKeyValid();
    }
    _reportRefusal(
      ApiProvider.openRouter,
      response.statusCode,
      keyRejected: response.statusCode == 401 || response.statusCode == 403,
    );
    if (response.statusCode == 401) {
      return const ApiKeyInvalid('Invalid API key');
    } else if (response.statusCode == 403) {
      return const ApiKeyCheckRefused('API key does not have access');
    } else {
      return ApiKeyValidationError(
        'Unexpected response: ${response.statusCode}',
      );
    }
  }

  Future<ApiKeyValidationResult> _validateOpenAiKey(
    String key,
    CancelToken token,
  ) async {
    final response = await _dio.get(
      'https://api.openai.com/v1/models',
      cancelToken: token,
      options: Options(
        sendTimeout: InteractionBudgets.provider,
        receiveTimeout: InteractionBudgets.provider,
        headers: {'Authorization': 'Bearer $key'},
        validateStatus: (status) => true,
      ),
    );

    if (response.statusCode == 200) {
      return const ApiKeyValid();
    }
    _reportRefusal(
      ApiProvider.openAi,
      response.statusCode,
      keyRejected: response.statusCode == 401,
    );
    if (response.statusCode == 401) {
      return const ApiKeyInvalid('Invalid API key');
    } else {
      return ApiKeyValidationError(
        'Unexpected response: ${response.statusCode}',
      );
    }
  }

  Future<ApiKeyValidationResult> _validateGoogleKey(
    String key,
    CancelToken token,
  ) async {
    final response = await _dio.get(
      'https://generativelanguage.googleapis.com/v1beta/models',
      cancelToken: token,
      queryParameters: {'key': key},
      options: Options(
        sendTimeout: InteractionBudgets.provider,
        receiveTimeout: InteractionBudgets.provider,
        validateStatus: (status) => true,
      ),
    );

    if (response.statusCode == 200) {
      return const ApiKeyValid();
    }
    final keyRejected =
        response.statusCode == 400 || response.statusCode == 403;
    _reportRefusal(
      ApiProvider.google,
      response.statusCode,
      keyRejected: keyRejected,
    );
    if (keyRejected) {
      return const ApiKeyInvalid('Invalid API key');
    } else {
      return ApiKeyValidationError(
        'Unexpected response: ${response.statusCode}',
      );
    }
  }

  /// A non-200 answer arrives as a normal response, so no transport failure
  /// is logged for it. A refused key in a user-started check is expected
  /// input, not a provider failure: it gets one settings validation event.
  /// Only the provider and the status are recorded, never the key or URL.
  void _reportRefusal(
    ApiProvider provider,
    int? statusCode, {
    required bool keyRejected,
  }) {
    AppLogger.instance.event(
      LogEvents.settingsApiKeyValidationDegraded,
      fields: {
        'provider': LogValue.name(provider),
        'reason': LogValue.token(
          keyRejected ? 'key_rejected' : 'unexpected_status',
        ),
        'statusCode': LogValue.count(statusCode ?? 0),
        'errorCode': LogValue.errorCode(
          keyRejected
              ? AppErrorCode.providerAuthenticationFailed
              : AppErrorCode.providerApiError,
        ),
      },
    );
  }
}
