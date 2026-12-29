// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/config/app_config.dart';
import '../../core/config/supabase_public_key.dart';
import '../../core/constants/api_constants.dart';
import '../analytics/supabase_config.dart';
import '../api/api_logging_interceptor.dart';
import '../api/openrouter_service.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';

/// Server-pinned model used for free-tier conversation naming requests.
const freeTierNamingModelId = 'google/gemini-3.5-flash-lite';

/// Purpose tag recognized by the free-tier proxy for naming requests.
const freeTierNamingPurpose = 'naming';

/// Whether the server-backed free tier can currently accept a message.
enum FreeTierAvailability { available, exhausted, unavailable, unknown }

/// Free tier usage status from the edge function
class FreeTierStatus {
  final int messagesUsed;
  final int messagesLimit;
  final double costUsd;
  final double costLimit;
  final bool isExhausted;
  final bool? available;

  /// Whether the status is unknown because the request timed out.
  final bool timedOut;
  final DateTime? resetsAt;

  const FreeTierStatus({
    required this.messagesUsed,
    this.messagesLimit = 10,
    required this.costUsd,
    this.costLimit = 0.50,
    required this.isExhausted,
    this.available = true,
    this.resetsAt,
    this.timedOut = false,
  });

  int get messagesRemaining =>
      (messagesLimit - messagesUsed).clamp(0, messagesLimit);

  bool get hasMessagesRemaining => !isExhausted && messagesRemaining > 0;

  FreeTierAvailability get availability {
    if (available == null) return FreeTierAvailability.unknown;
    if (!available!) return FreeTierAvailability.unavailable;
    if (isExhausted) return FreeTierAvailability.exhausted;
    return FreeTierAvailability.available;
  }

  factory FreeTierStatus.zero() =>
      const FreeTierStatus(messagesUsed: 0, costUsd: 0, isExhausted: false);

  factory FreeTierStatus.exhausted() =>
      const FreeTierStatus(messagesUsed: 10, costUsd: 0, isExhausted: true);

  factory FreeTierStatus.unknown() => const FreeTierStatus(
    messagesUsed: 0,
    costUsd: 0,
    isExhausted: false,
    available: null,
  );

  factory FreeTierStatus.timedOut() => const FreeTierStatus(
    messagesUsed: 0,
    costUsd: 0,
    isExhausted: false,
    available: null,
    timedOut: true,
  );

  factory FreeTierStatus.unavailable() => const FreeTierStatus(
    messagesUsed: 0,
    costUsd: 0,
    isExhausted: false,
    available: false,
  );

  factory FreeTierStatus.fromJson(Map<String, dynamic> json) {
    final resetsAtValue = json['resets_at'];
    DateTime? resetsAt;
    if (resetsAtValue != null) {
      if (resetsAtValue is! String) {
        throw const FormatException('resets_at must be an ISO timestamp');
      }
      resetsAt = DateTime.tryParse(resetsAtValue);
      if (resetsAt == null) {
        throw const FormatException('resets_at must be an ISO timestamp');
      }
    }

    return FreeTierStatus(
      messagesUsed: json['messages_used'] as int? ?? 0,
      messagesLimit: json['messages_limit'] as int? ?? 10,
      costUsd: (json['cost_usd'] as num?)?.toDouble() ?? 0,
      costLimit: (json['cost_limit'] as num?)?.toDouble() ?? 0.20,
      isExhausted: json['is_exhausted'] as bool? ?? false,
      available: json['available'] as bool? ?? true,
      resetsAt: resetsAt,
    );
  }

  @override
  String toString() =>
      'FreeTierStatus(used: $messagesUsed/$messagesLimit, '
      'cost: \$$costUsd/\$$costLimit, availability: $availability, '
      'resetsAt: $resetsAt)';
}

/// Client service for the free tier proxy edge function.
///
/// Provides limited free access to AI models through a Supabase
/// Edge Function that holds a shared OpenRouter API key.
class FreeTierService {
  final Dio _dio;
  final String _deviceId;
  final String? _admissionToken;
  final _logger = AppLogger.instance;

  FreeTierService({
    required String deviceId,
    String? admissionToken,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
  }) : _deviceId = deviceId,
       _admissionToken = admissionToken,
       _dio =
           dio ??
           httpClientFactory(
             BaseOptions(
               baseUrl: ApiConstants.freeTierProxyBaseUrl,
               connectTimeout: ApiConstants.connectionTimeout,
               receiveTimeout: ApiConstants.receiveTimeout,
               headers: {
                 'Content-Type': 'application/json',
                 ...SupabasePublicKey(SupabaseConfig.supabaseAnonKey).headers(),
               },
             ),
           ) {
    ApiLoggingInterceptor.attachTo(_dio);
  }

  Map<String, String> get _deviceHeaders => {
    'X-Device-Id': _deviceId,
    'X-Free-Tier-Admission': ?_admissionToken,
  };

  /// Requests a server-issued installation capability. The caller persists it
  /// in encrypted platform storage and sends it on subsequent proxy requests.
  Future<String> issueAdmission({required String nonce}) async {
    if (!AppConfig.kServerFreeTierEnabled) {
      throw OpenRouterException(
        'Free tier is unavailable.',
        code: ApiErrorCode.freeTierUnavailable,
      );
    }
    final response = await _dio.post<Map<String, dynamic>>(
      '/admission',
      options: Options(
        headers: {
          'X-Device-Id': _deviceId,
          'X-Free-Tier-Admission-Nonce': nonce,
        },
      ),
    );
    final token = response.data?['admission_token'];
    if (token is! String || !RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
      throw const FormatException('Invalid free-tier admission response');
    }
    return token;
  }

  /// Get current free tier usage status
  Future<FreeTierStatus> getStatus() async {
    if (!AppConfig.kServerFreeTierEnabled) {
      return FreeTierStatus.unavailable();
    }
    try {
      final response = await _dio.get(
        '/status',
        options: Options(headers: _deviceHeaders),
      );
      final status = FreeTierStatus.fromJson(
        response.data as Map<String, dynamic>,
      );
      _logger.event(
        LogEvents.authFreeTierStatusTrace,
        fields: {
          'availability': LogValue.name(status.availability),
          'used': LogValue.count(status.messagesUsed),
          'limit': LogValue.count(status.messagesLimit),
          'exhausted': LogValue.flag(status.isExhausted),
        },
      );
      return status;
    } catch (e, stackTrace) {
      final timedOut = _isStatusTimeout(e);
      _logger.event(
        timedOut
            ? LogEvents.authFreeTierStatusTimedOut
            : LogEvents.authFreeTierStatusFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return timedOut ? FreeTierStatus.timedOut() : FreeTierStatus.unknown();
    }
  }

  /// Get filtered model list available in free tier
  Future<List<OpenRouterModel>> getModels() async {
    if (!AppConfig.kServerFreeTierEnabled) {
      return const <OpenRouterModel>[];
    }
    try {
      final response = await _dio.get('/models');
      final data = response.data as Map<String, dynamic>;
      final modelList = data['data'] as List<dynamic>? ?? [];

      final models = modelList
          .map((json) => OpenRouterModel.fromJson(json as Map<String, dynamic>))
          .toList();

      _logger.event(
        LogEvents.authFreeTierModelsOk,
        fields: {'modelCount': LogValue.count(models.length)},
      );
      return models;
    } catch (e, stackTrace) {
      _logger.event(
        LogEvents.authFreeTierModelsFailed,
        error: e,
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      rethrow;
    }
  }
}

bool _isStatusTimeout(Object error) =>
    error is TimeoutException ||
    error is DioException &&
        (error.type == DioExceptionType.connectionTimeout ||
            error.type == DioExceptionType.sendTimeout ||
            error.type == DioExceptionType.receiveTimeout);
