// SPDX-License-Identifier: MIT
import 'dart:async';

import 'provider_api_key.dart';
import 'dart:convert';
import 'dart:io' show HttpDate, HttpException;
import 'dart:math' as math;

import 'package:dio/dio.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/constants/api_constants.dart';
import '../../core/errors/exceptions.dart';
import '../../core/errors/provider_authentication.dart';
import '../../features/chat/domain/ai_safety_policy.dart';
import '../debug_control/session_logger.dart';
import '../../features/models/domain/model_capability.dart';
import '../logging/app_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../models/capability_error_classifier.dart';
import 'api_logging_interceptor.dart';
import 'sse/sse_decoder.dart';
import 'streaming_chunk.dart';
import 'openrouter/model_retry_scope.dart';
import 'openrouter/openrouter_errors.dart' show maxDurationSeconds;

import '../privacy/ai_transfer_client_admission.dart';
import '../privacy/ai_transfer_consent_scope.dart';

part 'gemini_usage.dart';

/// Model information from Google Gemini API
class GeminiModel {
  final String id;
  final String name;
  final String? description;
  final int? inputTokenLimit;
  final int? outputTokenLimit;
  final List<String> supportedMethods;

  /// ListModels' `thinking` field: whether the model supports thinking.
  /// Null when the API omits it.
  final bool? thinking;

  const GeminiModel({
    required this.id,
    required this.name,
    this.description,
    this.inputTokenLimit,
    this.outputTokenLimit,
    this.supportedMethods = const [],
    this.thinking,
  });

  factory GeminiModel.fromJson(Map<String, dynamic> json) {
    // Model name comes as "models/gemini-2.0-flash" - extract just the ID
    final fullName = json['name'] as String? ?? '';
    final id = fullName.startsWith('models/')
        ? fullName.substring(7)
        : fullName;

    return GeminiModel(
      id: id,
      name: json['displayName'] as String? ?? id,
      description: json['description'] as String?,
      inputTokenLimit: json['inputTokenLimit'] as int?,
      outputTokenLimit: json['outputTokenLimit'] as int?,
      supportedMethods:
          (json['supportedGenerationMethods'] as List<dynamic>?)
              ?.cast<String>() ??
          [],
      thinking: switch (json['thinking']) {
        final bool thinking => thinking,
        _ => null,
      },
    );
  }

  /// Check if model supports streaming chat
  bool get supportsStreaming =>
      supportedMethods.contains('streamGenerateContent');

  /// Check if model supports regular chat
  bool get supportsChat => supportedMethods.contains('generateContent');

  /// Context length (input limit)
  int? get contextLength => inputTokenLimit;

  // Input capabilities and, when [thinking] is absent, reasoning are decided
  // by `ModelCapabilityResolver` from the family table and the OpenRouter
  // catalog, never from id substrings.
}

/// Image attachment for Gemini API
class GeminiImageAttachment {
  final String base64Data;
  final String mimeType;

  const GeminiImageAttachment({
    required this.base64Data,
    required this.mimeType,
  });
}

/// File attachment for Gemini API
class GeminiFileAttachment {
  final String base64Data;
  final String mimeType;
  final String fileName;

  const GeminiFileAttachment({
    required this.base64Data,
    required this.mimeType,
    required this.fileName,
  });
}

/// Chat message for Gemini API requests
class GeminiChatMessage {
  final String role;
  final Set<AiTransferData> sourceData; // 'user' or 'model'
  final String content;
  final List<GeminiImageAttachment> images;
  final List<GeminiFileAttachment> files;

  const GeminiChatMessage({
    required this.role,
    this.sourceData = const {},
    required this.content,
    this.images = const [],
    this.files = const [],
  });

  /// Convert to Gemini API format
  Map<String, dynamic> toJson() {
    final parts = <Map<String, dynamic>>[];

    // Add images first (Gemini prefers media before text)
    for (final image in images) {
      parts.add({
        'inline_data': {'mime_type': image.mimeType, 'data': image.base64Data},
      });
    }

    // Add files
    for (final file in files) {
      parts.add({
        'inline_data': {'mime_type': file.mimeType, 'data': file.base64Data},
      });
    }

    // Add text content
    if (content.isNotEmpty) {
      parts.add({'text': content});
    }

    return {'role': role, 'parts': parts};
  }
}

/// Bounded retry for Gemini-direct streams that Google rejects as overloaded.
///
/// Google answers intermittent capacity problems with HTTP 503 (and 500), or
/// 429 when a quota window is momentarily full. A request is retried only
/// while nothing has been streamed to the caller, so a retry can never
/// duplicate or splice visible output.
class GeminiRetryPolicy {
  const GeminiRetryPolicy({
    this.maxAttempts = 3,
    this.baseDelay = const Duration(seconds: 1),
    this.maxDelay = const Duration(seconds: 8),
    this.maxRetryAfter = const Duration(seconds: 20),
  });

  /// Total attempts, including the first request.
  final int maxAttempts;
  final Duration baseDelay;
  final Duration maxDelay;

  /// A longer `Retry-After` is not worth holding an interactive send for;
  /// the caller gets the error (and may fail over) instead.
  final Duration maxRetryAfter;

  /// Exponential backoff with equal jitter for the retry after [attempt]
  /// failed attempts. [unitRandom] is in `[0, 1)`.
  Duration backoff(int attempt, double unitRandom) {
    final exponent = math.min(attempt - 1, 16);
    final ceiling = math.min(
      baseDelay.inMicroseconds * math.pow(2, exponent),
      maxDelay.inMicroseconds.toDouble(),
    );
    final half = ceiling / 2;
    return Duration(microseconds: (half + half * unitRandom).round());
  }
}

/// HTTP client for Google's Gemini chat-completion API.
///
/// Direct provider (talks to `generativelanguage.googleapis.com`) — use
/// [OpenRouterService] when the user has an OpenRouter key, this service
/// only when they've configured a Google API key directly. Exposes both
/// streaming and non-streaming chat plus model listing via [getModels].
///
/// Multimodal: accepts inline images via [GeminiImageAttachment] and
/// files (PDFs / docs) via [GeminiFileAttachment]. Reasoning models are
/// detected from the model id pattern; audio support is feature-flagged
/// per model.
class GeminiService {
  final Dio _dio;
  final AiTransferClientAdmission? consentAdmission;

  /// Receives inputs Google refused as unsupported by the model, so the
  /// capability resolver stops offering them for it.
  final CapabilityRejectionReporter? capabilityRejections;
  final ProviderApiKey _credential;
  String get _apiKey => _credential.headerValue;
  final GeminiRetryPolicy _retryPolicy;
  final Future<void> Function(Duration) _delay;
  final math.Random _random;
  final DateTime Function() _now;

  AiTransferRoute get transferRoute => directAiTransferRoute(
    id: 'google',
    name: 'Google',
    baseUrl: _dio.options.baseUrl,
  );

  /// [delay], [random] and [now] are test seams for the retry backoff.
  GeminiService({
    required String apiKey,
    bool storedCredential = false,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    this.consentAdmission,
    this.capabilityRejections,
    GeminiRetryPolicy retryPolicy = const GeminiRetryPolicy(),
    Future<void> Function(Duration)? delay,
    math.Random? random,
    DateTime Function()? now,
  }) : _credential = ProviderApiKey.load(
         apiKey,
         provider: 'google',
         storedCredential: storedCredential,
         invalidKey: () =>
             GeminiException('Invalid API key', code: 'auth_error'),
       ),
       _dio = dio ?? httpClientFactory(),
       _retryPolicy = retryPolicy,
       _delay = delay ?? Future<void>.delayed,
       _random = random ?? math.Random(),
       _now = now ?? DateTime.now {
    _dio.options = BaseOptions(
      baseUrl: ApiConstants.googleBaseUrl,
      connectTimeout: ApiConstants.connectionTimeout,
      receiveTimeout: ApiConstants.receiveTimeout,
    );

    _dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: consentAdmission,
        resolveRoute: (_) async => transferRoute,
      ),
    );

    _dio.httpClientAdapter = AiTransferAdmissionAdapter(_dio.httpClientAdapter);
    ApiLoggingInterceptor.attachTo(_dio);
    SessionLogger.attachIfActive(_dio);
  }

  /// Fetch available Gemini models
  Future<List<GeminiModel>> getModels() async {
    _credential.requireValid();
    try {
      final geminiModels = <GeminiModel>[];
      final seenTokens = <String>{};
      String? pageToken;
      // A broken or unbounded catalog must not publish a partial snapshot.
      const maxPages = 100;
      for (var page = 0; page < maxPages; page++) {
        final response = await _dio.get(
          '/models',
          queryParameters: {'key': _apiKey, 'pageToken': ?pageToken},
        );
        final data = response.data;
        final models = data is Map ? data['models'] : null;
        if (models is! List) {
          throw GeminiException('Request failed', code: 'api_error');
        }
        geminiModels.addAll(
          models
              .map((json) => GeminiModel.fromJson(json as Map<String, dynamic>))
              .where((model) => model.supportsChat || model.supportsStreaming)
              .where((model) => model.id.contains('gemini')),
        );
        final next = data['nextPageToken'];
        if (next == null || next == '') break;
        if (next is! String || !seenTokens.add(next) || page == maxPages - 1) {
          throw GeminiException('Request failed', code: 'api_error');
        }
        pageToken = next;
      }

      AppLogger.instance.event(
        LogEvents.apiModelCatalogOk,
        fields: {
          'provider': LogValue.token('gemini'),
          'modelCount': LogValue.count(geminiModels.length),
        },
      );

      return geminiModels;
    } catch (e) {
      // This catalog operation owns reporting, including malformed pages.
      final error = e is DioException
          ? _handleError(e)
          : e is GeminiException
          ? e
          : GeminiException('Request failed', code: 'api_error');
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: apiProviderFailureFields(
          operation: 'gemini_model_list',
          provider: 'gemini',
          statusCode: e is DioException ? e.response?.statusCode : null,
          dioExceptionType: e is DioException ? e.type : null,
          errorCode: error.errorCode,
        ),
        error: error,
      );
      throw error;
    }
  }

  /// Send a non-streaming chat completion request
  Future<String> sendMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<GeminiChatMessage> messages,
    String? systemPrompt,
    double? temperature,
    int? maxTokens,
  }) async {
    _credential.requireValid();
    final recordUsage = SessionLogger.providerUsageRecorder();
    final requestStartedAt = _now().toUtc();
    try {
      final requestData = _buildRequestData(
        messages: messages,
        systemPrompt: systemPrompt,
        temperature: temperature,
        maxTokens: maxTokens,
      );

      final response = await _dio.post(
        '/models/$modelId:generateContent',
        options: Options(
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: {
              for (final message in messages) ...message.sourceData,
            },
          },
        ),
        queryParameters: {'key': _apiKey},
        data: requestData,
      );

      final rawUsage = response.data is Map
          ? response.data['usageMetadata']
          : null;
      if (rawUsage is Map<String, dynamic>) {
        recordUsage(
          _GeminiUsageAccumulator(
            requestStartedAt: requestStartedAt,
            hasAudioInput: false,
          ).accept(rawUsage),
        );
      }
      return _extractContent(response.data);
    } on GeminiException catch (error) {
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: apiProviderFailureFields(
          operation: 'gemini_message',
          provider: 'gemini',
          modelId: modelId,
          errorCode: error.errorCode,
        ),
        error: error,
      );
      rethrow;
    } on DioException catch (e) {
      final error = _handleError(e);
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: apiProviderFailureFields(
          operation: 'gemini_message',
          provider: 'gemini',
          modelId: modelId,
          statusCode: e.response?.statusCode,
          dioExceptionType: e.type,
          errorCode: error.errorCode,
        ),
        error: e,
      );
      throw error;
    }
  }

  /// Send a streaming chat completion request.
  ///
  /// An overloaded or rate-limited rejection is retried per the service's
  /// [GeminiRetryPolicy], but only before the first chunk reaches the caller.
  /// Cancelling [cancelToken] during a backoff ends the stream quietly
  /// without sending another request.
  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<GeminiChatMessage> messages,
    String? systemPrompt,
    double? temperature,
    int? maxTokens,
    CancelToken? cancelToken,
  }) async* {
    _credential.requireValid();
    final requestData = _buildRequestData(
      messages: messages,
      systemPrompt: systemPrompt,
      temperature: temperature,
      maxTokens: maxTokens,
    );

    for (var attempt = 1; ; attempt++) {
      var emitted = false;
      try {
        await for (final chunk in _streamAttempt(
          transferPurpose: transferPurpose,
          transferOperation: transferOperation,
          requestIsCurrent: requestIsCurrent,
          modelId: modelId,
          messages: messages,
          requestData: requestData,
          cancelToken: cancelToken,
        )) {
          emitted = true;
          yield chunk;
        }
        return;
      } on _GeminiAttemptFailure catch (failure) {
        final error = failure.error;
        final wait =
            ModelRetryScope.callerOwnsRetries ||
                emitted ||
                attempt >= _retryPolicy.maxAttempts
            ? null
            : _retryDelay(error, attempt);
        if (wait == null) {
          AppLogger.instance.event(
            LogEvents.apiProviderFailed,
            fields: {
              ...apiProviderFailureFields(
                operation: 'gemini_stream',
                provider: 'gemini',
                modelId: modelId,
                statusCode: error.statusCode,
                dioExceptionType: failure.dioType,
                errorCode: error.errorCode,
              ),
              'attempt': LogValue.count(attempt),
            },
            error: error is GeminiHttpAccessDenied
                ? error
                : failure.cause ?? error,
          );
          throw error;
        }
        AppLogger.instance.event(
          LogEvents.apiProviderDegraded,
          fields: {
            ...apiProviderFailureFields(
              operation: 'gemini_stream_retry',
              provider: 'gemini',
              modelId: modelId,
              statusCode: error.statusCode,
              dioExceptionType: failure.dioType,
              errorCode: error.errorCode,
            ),
            'attempt': LogValue.count(attempt),
            'backoffMs': LogValue.elapsed(wait),
          },
        );
        if (!await _waitUnlessCancelled(wait, cancelToken)) return;
      }
    }
  }

  /// How long to wait before retrying [error], or null when it must surface.
  Duration? _retryDelay(GeminiException error, int attempt) {
    if (!error.rejectedBeforeOutput) return null;
    if (error.code == 'service_error') {
      return _retryPolicy.backoff(attempt, _random.nextDouble());
    }
    if (error.code != 'rate_limit') return null;
    final retryAfter = error.retryAfter;
    if (retryAfter == null) {
      return _retryPolicy.backoff(attempt, _random.nextDouble());
    }
    return retryAfter > _retryPolicy.maxRetryAfter ? null : retryAfter;
  }

  /// Waits for [duration]; false when [cancelToken] fired first.
  Future<bool> _waitUnlessCancelled(
    Duration duration,
    CancelToken? cancelToken,
  ) async {
    if (cancelToken == null) {
      await _delay(duration);
      return true;
    }
    if (cancelToken.isCancelled) return false;
    await Future.any<Object?>([_delay(duration), cancelToken.whenCancel]);
    return !cancelToken.isCancelled;
  }

  /// One HTTP request. Failures surface as [_GeminiAttemptFailure] so the
  /// retry loop decides whether they are logged as final.
  ///
  /// Every attempt is marked [apiCallerRetriesFailureOption]: its HTTP failure
  /// is a warning in [ApiLoggingInterceptor], and [streamMessage] logs the
  /// terminal failure itself, once, in every build.
  Stream<StreamingChunk> _streamAttempt({
    required AiTransferPurpose? transferPurpose,
    required AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<GeminiChatMessage> messages,
    required Map<String, dynamic> requestData,
    required CancelToken? cancelToken,
  }) async* {
    final recordUsage = SessionLogger.providerUsageRecorder();
    var emitted = false;
    try {
      AppLogger.instance.event(
        LogEvents.apiMessageStreamTrace,
        fields: {
          'provider': LogValue.token('gemini'),
          'modelId': LogValue.token(modelId),
          'phase': LogValue.token('starting'),
        },
      );

      final requestStartedAt = _now().toUtc();
      final response = await _dio.post<ResponseBody>(
        '/models/$modelId:streamGenerateContent',
        queryParameters: {
          'key': _apiKey,
          'alt': 'sse', // Request SSE format
        },
        data: requestData,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: {
              for (final message in messages) ...message.sourceData,
            },
            apiCallerRetriesFailureOption: true,
            apiCallerParsesStreamFailureOption: true,
          },
        ),
      );

      final stream = response.data!.stream;
      final usageAccumulator = _GeminiUsageAccumulator(
        requestStartedAt: requestStartedAt,
        hasAudioInput: messages.any(
          (message) => message.files.any(
            (file) => file.mimeType.toLowerCase().startsWith('audio/'),
          ),
        ),
      );
      var terminal = false;

      await for (final payload in decodeSseDataPayloads(stream)) {
        final data = payload;
        if (data == '[DONE]') break;
        if (data.isEmpty || data == 'ping') continue;

        try {
          final json = jsonDecode(data) as Map<String, dynamic>;

          // Check for error
          if (json.containsKey('error')) {
            _reportStreamedCapabilityRejection(
              json['error'],
              modelId,
              messages,
            );
            throw _streamedError(json['error'], rejectedBeforeOutput: !emitted);
          }

          // Extract usage metadata
          final usageMetadata = json['usageMetadata'] as Map<String, dynamic>?;
          ModelRetryScope.captureReasoningTokens(
            usageMetadata?['thoughtsTokenCount'],
          );
          usageAccumulator.observeAdditionalCharges(
            (json['candidates'] as List?)?.any(
                  (candidate) =>
                      candidate is Map &&
                      candidate['groundingMetadata'] != null,
                ) ??
                false,
          );
          final usage = usageAccumulator.accept(usageMetadata ?? const {});
          recordUsage(usage);

          // Extract text and reasoning from candidates when present.
          String? textContent;
          String? reasoning;
          String? finishReason;
          var blocked = false;
          final feedback = json['promptFeedback'] as Map<String, dynamic>?;
          final promptBlock = feedback?['blockReason'] as String?;
          if (promptBlock != null &&
              promptBlock != 'BLOCK_REASON_UNSPECIFIED') {
            blocked = true;
            finishReason = 'content_filter';
          }
          final candidates = json['candidates'] as List?;
          if (candidates != null && candidates.isNotEmpty) {
            final candidate = candidates[0] as Map<String, dynamic>;
            final candidateFinish = candidate['finishReason'] as String?;
            if (candidateFinish != null &&
                candidateFinish != 'FINISH_REASON_UNSPECIFIED') {
              finishReason = switch (candidateFinish) {
                'STOP' => 'stop',
                'MAX_TOKENS' => 'length',
                'SAFETY' ||
                'RECITATION' ||
                'BLOCKLIST' ||
                'PROHIBITED_CONTENT' ||
                'SPII' ||
                'IMAGE_SAFETY' ||
                'IMAGE_PROHIBITED_CONTENT' => 'content_filter',
                _ => 'error',
              };
              terminal = true;
              blocked = blocked || finishReason == 'content_filter';
            }
            final content = candidate['content'] as Map<String, dynamic>?;
            final parts = content?['parts'] as List?;

            if (parts != null && parts.isNotEmpty) {
              for (final part in parts) {
                if (part is Map) {
                  final text = part['text'] as String?;
                  if (text != null) {
                    // Check if this is thinking/reasoning content
                    final thought = part['thought'] as bool?;
                    if (thought == true) {
                      reasoning = (reasoning ?? '') + text;
                    } else {
                      textContent = (textContent ?? '') + text;
                    }
                  }
                }
              }
            }
          }

          if (textContent != null ||
              reasoning != null ||
              usage != null ||
              finishReason != null) {
            emitted = true;
            yield StreamingChunk(
              content: textContent,
              reasoning: reasoning,
              usage: usage,
              finishReason: finishReason,
            );
          }
          if (blocked) {
            throw _GeminiAttemptFailure(
              GeminiException(
                'The provider blocked this response.',
                code: 'content_policy_violation',
              ),
            );
          }
          if (finishReason == 'error') {
            throw _GeminiAttemptFailure(
              GeminiException(
                'The provider could not complete this response.',
                code: 'api_error',
              ),
            );
          }
        } catch (e) {
          if (e is _GeminiAttemptFailure) rethrow;
          throw _GeminiAttemptFailure(
            GeminiException('Malformed stream chunk', code: 'api_error'),
          );
        }
      }

      if (!terminal && !(cancelToken?.isCancelled ?? false)) {
        throw _GeminiAttemptFailure(
          GeminiException(
            'The response ended before completion.',
            code: 'network_error',
          ),
        );
      }

      // Usage is emitted as each authoritative frame arrives, including a
      // choices-less final frame. Do not fabricate a duplicate at byte EOF.
    } on DioException catch (e) {
      // A cancellation we asked for is not a provider failure: end the stream
      // quietly so nothing is logged, shown, or retried.
      if (e.type == DioExceptionType.cancel &&
          (cancelToken?.isCancelled ?? false)) {
        return;
      }
      GeminiException? failure;
      try {
        // A 403 cannot establish a rejected capability. Leave its stream for
        // the provider error parser, which can recognize a key refusal.
        if (e.response?.statusCode != 403) {
          await capabilityRejections?.reportDioFailure(
            e,
            modelKey: capabilityModelKey('google', modelId),
            requested: _requestedCapabilities(messages),
          );
        }
        failure = _handleError(
          e,
          body: await providerErrorPayload(e, provider: 'gemini'),
          streaming: true,
        );
        throw _GeminiAttemptFailure(failure, dioType: e.type, cause: e);
      } finally {
        ApiLoggingInterceptor.completeStreamFailure(
          e,
          modelUnavailable: false,
          parsedDiagnosis: switch (failure) {
            GeminiHttpAccessDenied() => directProviderAccessDeniedDiagnosis,
            GeminiException(credentialRejected: true) =>
              providerKeyRejectionDiagnosis,
            _ => null,
          },
        );
      }
    }
  }

  /// Inputs [messages] carry as inline media.
  static Set<ModelCapability> _requestedCapabilities(
    List<GeminiChatMessage> messages,
  ) => requestedCapabilitiesFromMimeTypes([
    for (final message in messages) ...[
      for (final image in message.images) image.mimeType,
      for (final file in message.files) file.mimeType,
    ],
  ]);

  /// Reports an error object streamed inside a 200 response when it refuses
  /// an input the request carried.
  void _reportStreamedCapabilityRejection(
    Object? error,
    String modelId,
    List<GeminiChatMessage> messages,
  ) {
    final reporter = capabilityRejections;
    if (reporter == null) return;
    final status = error is Map ? error['code'] : null;
    reporter.reportErrorBody(
      statusCode: status is num ? status.toInt() : null,
      body: jsonEncode(error),
      modelKey: capabilityModelKey('google', modelId),
      requested: _requestedCapabilities(messages),
    );
  }

  /// Maps an error object Google streams inside a 200 response.
  _GeminiAttemptFailure _streamedError(
    Object? error, {
    required bool rejectedBeforeOutput,
  }) {
    final details = error is Map ? error : const {};
    final message = details['message'] as String? ?? 'Unknown error';
    final status = details['code'];
    final statusCode = status is num ? status.toInt() : null;
    final code = switch ((statusCode, details['status'])) {
      (503 || 500, _) || (_, 'UNAVAILABLE') => 'service_error',
      (429, _) || (_, 'RESOURCE_EXHAUSTED') => 'rate_limit',
      _ => 'api_error',
    };
    return _GeminiAttemptFailure(
      code == 'api_error'
          ? GeminiException(message, code: code, statusCode: statusCode)
          : GeminiException(
              _providerStatusMessage(code, statusCode),
              code: code,
              statusCode: statusCode,
              rejectedBeforeOutput: rejectedBeforeOutput,
            ),
    );
  }

  /// Build request data for Gemini API
  Map<String, dynamic> _buildRequestData({
    required List<GeminiChatMessage> messages,
    String? systemPrompt,
    double? temperature,
    int? maxTokens,
  }) {
    final data = <String, dynamic>{
      'contents': messages.map((m) => m.toJson()).toList(),
    };

    final requestSystemPrompt = systemPromptWithAiSafetyPolicy(systemPrompt);
    if (requestSystemPrompt != null && requestSystemPrompt.isNotEmpty) {
      data['systemInstruction'] = {
        'parts': [
          {'text': requestSystemPrompt},
        ],
      };
    }

    // Add generation config
    final generationConfig = <String, dynamic>{};
    if (temperature != null) generationConfig['temperature'] = temperature;
    if (maxTokens != null) generationConfig['maxOutputTokens'] = maxTokens;

    if (generationConfig.isNotEmpty) {
      data['generationConfig'] = generationConfig;
    }

    return data;
  }

  /// Extract text content from response
  String _extractContent(Map<String, dynamic> data) {
    final candidates = data['candidates'] as List?;
    if (candidates == null || candidates.isEmpty) {
      throw GeminiException('No response from model');
    }

    final content = candidates[0]['content'] as Map<String, dynamic>?;
    final parts = content?['parts'] as List?;

    if (parts == null || parts.isEmpty) {
      throw GeminiException('No content in response');
    }

    final textParts = parts
        .whereType<Map>()
        .map((p) => p['text'] as String?)
        .where((t) => t != null)
        .join('');

    return textParts;
  }

  GeminiException _handleError(
    DioException e, {
    Object? body,
    bool streaming = false,
  }) {
    if (e.error is AiTransferAdmissionException) throw e.error!;
    if (e.response != null) {
      final statusCode = e.response!.statusCode;
      final data = body ?? e.response!.data;

      if (isProviderKeyRejection(statusCode, data)) {
        return GeminiException(
          'Invalid API key',
          code: 'auth_error',
          statusCode: statusCode,
          credentialRejected: true,
        );
      }

      if (streaming && statusCode == 403) return GeminiHttpAccessDenied();

      final message = switch (data) {
        {'error': {'message': final String text}} => text,
        {'error': final String text} => text,
        _ => 'Request failed',
      };

      switch (statusCode) {
        case 400:
          return GeminiException(
            'Invalid request: $message',
            code: 'invalid_request',
            statusCode: statusCode,
          );
        case 401:
        case 403:
          return GeminiException(
            'Invalid API key or access denied',
            code: 'auth_error',
            statusCode: statusCode,
            // A bare 403 may be a network block page, not a wrong key.
            credentialRejected: statusCode == 401,
          );
        case 404:
          return GeminiException(
            'Model not found: $message',
            code: 'not_found',
            statusCode: statusCode,
          );
        case 429:
          return GeminiException(
            _providerStatusMessage('rate_limit', statusCode),
            code: 'rate_limit',
            statusCode: statusCode,
            retryAfter: _parseRetryAfter(e.response!.headers),
            rejectedBeforeOutput: true,
          );
        case 500:
        case 502:
        case 503:
        case 504:
          return GeminiException(
            _providerStatusMessage('service_error', statusCode),
            code: 'service_error',
            statusCode: statusCode,
            rejectedBeforeOutput: true,
          );
        default:
          return GeminiException(
            message,
            code: 'api_error',
            statusCode: statusCode,
          );
      }
    }

    if (e.type == DioExceptionType.connectionTimeout) {
      return GeminiException('Connection timeout', code: 'timeout');
    }
    if (e.type == DioExceptionType.receiveTimeout) {
      return GeminiException('Response timeout', code: 'timeout');
    }
    if (e.type == DioExceptionType.sendTimeout) {
      return GeminiException('Request timeout', code: 'timeout');
    }
    if (e.type == DioExceptionType.cancel) {
      return GeminiException('Request cancelled', code: 'network_error');
    }
    if (e.type == DioExceptionType.connectionError) {
      return GeminiException(
        'Network error: connection failed',
        code: 'network_error',
      );
    }
    if (e.type == DioExceptionType.badCertificate) {
      return GeminiException(
        'Network error: secure connection failed',
        code: 'network_error',
      );
    }

    final detail = e.message?.trim();

    return GeminiException(
      'Network error: ${detail == null || detail.isEmpty ? 'request failed' : detail}',
      code: 'network_error',
    );
  }

  /// Seconds or an HTTP date, per RFC 9110; null when absent or unreadable,
  /// [GeminiException.waitPastDuration] for more than a [Duration] holds.
  Duration? _parseRetryAfter(Headers headers) {
    final raw = headers.value('retry-after')?.trim();
    if (raw == null || raw.isEmpty) return null;
    final seconds = int.tryParse(raw);
    if (seconds != null) {
      if (seconds > maxDurationSeconds) return GeminiException.waitPastDuration;
      return seconds < 0 ? null : Duration(seconds: seconds);
    }
    try {
      final wait = HttpDate.parse(raw).difference(_now().toUtc());
      return wait.isNegative ? Duration.zero : wait;
    } on HttpException catch (error) {
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: apiProviderFailureFields(
          operation: 'gemini_retry_after',
          provider: 'gemini',
          errorCode: AppErrorCode.apiUnclassified,
        ),
        error: error,
      );
      return null;
    }
  }
}

/// English fallback naming Google, so a Google outage is never mistaken for
/// an OpenRouter one. Chat shows the localized equivalent.
String _providerStatusMessage(String code, int? statusCode) {
  final status = statusCode == null ? '' : ' $statusCode';
  return code == 'rate_limit'
      ? 'Google Gemini returned$status: too many requests. '
            'Please wait a moment and try again.'
      : 'Google Gemini returned$status: the service is busy or temporarily '
            'unavailable. Please try again in a moment.';
}

/// One failed request inside [GeminiService.streamMessage]'s retry loop.
final class _GeminiAttemptFailure implements Exception {
  _GeminiAttemptFailure(this.error, {this.dioType, this.cause});

  final GeminiException error;
  final DioExceptionType? dioType;
  final Object? cause;
}

/// Exception thrown by Gemini service
class GeminiException
    with LoggableError
    implements Exception, ProviderCredentialRefusal {
  final String message;
  final String? code;

  /// HTTP status Google answered with, when it rejected the request.
  final int? statusCode;

  @override
  final bool credentialRejected;

  /// Stands for a `Retry-After` of more seconds than a [Duration] holds: past
  /// every retry ceiling, and longer than any wait that can be read.
  static const waitPastDuration = Duration(
    seconds: maxDurationSeconds,
    milliseconds: 1,
  );

  /// Google's `Retry-After`, when a 429 carried one, for deciding on a retry.
  final Duration? retryAfter;

  /// The wait behind [retryAfter] to tell the person; null when there was
  /// none or a [Duration] cannot hold it.
  Duration? get requestedWait =>
      retryAfter == waitPastDuration ? null : retryAfter;

  /// Google refused the request before streaming any output, so it produced
  /// no generation and nothing is billed for it.
  final bool rejectedBeforeOutput;

  GeminiException(
    this.message, {
    this.code,
    this.statusCode,
    this.retryAfter,
    this.rejectedBeforeOutput = false,
    this.credentialRejected = false,
  });

  /// A capacity rejection another route to the same model may still serve.
  bool get isTransientCapacityRejection =>
      rejectedBeforeOutput && (code == 'service_error' || code == 'rate_limit');

  @override
  String get errorCode => switch (code) {
    'auth_error' => AppErrorCode.providerAuthenticationFailed,
    'rate_limit' => AppErrorCode.providerRateLimited,
    'service_error' => AppErrorCode.providerServiceUnavailable,
    'invalid_request' => AppErrorCode.providerInvalidRequest,
    'not_found' => AppErrorCode.providerModelNotFound,
    'timeout' => AppErrorCode.providerTimeout,
    'network_error' => AppErrorCode.providerNetworkError,
    'api_error' => AppErrorCode.providerApiError,
    'content_policy_violation' => AppErrorCode.providerContentPolicyViolation,
    _ => AppErrorCode.apiUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    if (code case final code?) 'providerCode': LogValue.token(code),
    if (statusCode case final statusCode?)
      'statusCode': LogValue.number(statusCode),
  };

  /// User-friendly error message
  String get userMessage {
    switch (code) {
      case 'auth_error':
        return 'Invalid Google API key. Please check your settings.';
      case 'rate_limit':
        return _providerStatusMessage('rate_limit', statusCode);
      case 'service_error':
        return _providerStatusMessage('service_error', statusCode);
      case 'timeout':
        return 'Request timed out. Please try again.';
      case 'network_error':
        return 'Network error. Please check your connection.';
      default:
        return message;
    }
  }

  @override
  String toString() => 'GeminiException: $message (code: $code)';
}

/// A direct streaming HTTP 403 with no confirmed credential rejection.
final class GeminiHttpAccessDenied extends GeminiException {
  GeminiHttpAccessDenied()
    : super(
        'Invalid API key or access denied',
        code: 'auth_error',
        statusCode: 403,
      );

  @override
  String get errorCode => AppErrorCode.providerApiError;

  @override
  Map<String, LogValue> get fields => {
    ...super.fields,
    'reason': LogValue.token(directProviderAccessDeniedDiagnosis.reason),
  };
}
