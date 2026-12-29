// SPDX-License-Identifier: MIT
import 'dart:async';

import 'provider_api_key.dart';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/constants/api_constants.dart';
import '../../core/errors/exceptions.dart';
import '../../core/errors/provider_authentication.dart';
import '../../features/chat/domain/ai_safety_policy.dart';
import '../../features/models/data/capabilities/model_family_id.dart';
import '../debug_control/session_logger.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../models/capability_error_classifier.dart';
import 'api_logging_interceptor.dart';
import 'openrouter/model_retry_scope.dart';
import 'openrouter/openrouter_errors.dart' show parseRetryAfter;
import 'sse/sse_decoder.dart';
import 'streaming_chunk.dart';

import '../privacy/ai_transfer_client_admission.dart';
import '../privacy/ai_transfer_consent_scope.dart';

/// Model information from OpenAI
class OpenAIModel {
  final String id;
  final String name;
  final String ownedBy;
  final int? contextLength;

  const OpenAIModel({
    required this.id,
    required this.name,
    required this.ownedBy,
    this.contextLength,
  });

  factory OpenAIModel.fromJson(Map<String, dynamic> json) {
    final modelId = json['id'] as String;

    // Estimate context length based on model name
    int? contextLength;
    if (modelId.contains('gpt-4o')) {
      contextLength = 128000;
    } else if (modelId.contains('gpt-4-turbo')) {
      contextLength = 128000;
    } else if (modelId.contains('gpt-4')) {
      contextLength = 8192;
    } else if (modelId.contains('gpt-3.5-turbo-16k')) {
      contextLength = 16384;
    } else if (modelId.contains('gpt-3.5')) {
      contextLength = 4096;
    }

    return OpenAIModel(
      id: modelId,
      name: _formatModelName(modelId),
      ownedBy: json['owned_by'] as String? ?? 'openai',
      contextLength: contextLength,
    );
  }

  static String _formatModelName(String id) {
    // Convert model ID to display name
    return id
        .replaceAll('-', ' ')
        .split(' ')
        .map(
          (word) => word.isNotEmpty
              ? '${word[0].toUpperCase()}${word.substring(1)}'
              : word,
        )
        .join(' ');
  }

  bool get supportsVision =>
      id.contains('gpt-4o') || id.contains('gpt-4-vision');
}

/// Chat message for OpenAI API
class OpenAIChatMessage {
  final String role;
  final Set<AiTransferData> sourceData;
  final dynamic content; // Can be String or List for vision
  final List<Map<String, dynamic>>? toolCalls;
  final String? toolCallId;

  const OpenAIChatMessage({
    required this.role,
    this.sourceData = const {},
    required this.content,
    this.toolCalls,
    this.toolCallId,
  });

  Map<String, dynamic> toJson() => {
    'role': role,
    if (role != 'assistant' ||
        toolCalls == null ||
        toolCalls!.isEmpty ||
        content is! String ||
        (content as String).isNotEmpty)
      'content': content,
    if (toolCalls != null && toolCalls!.isNotEmpty) 'tool_calls': toolCalls,
    if (toolCallId != null) 'tool_call_id': toolCallId,
  };
}

/// HTTP client for OpenAI's chat-completion API.
///
/// Direct provider (talks to `api.openai.com`) — use [OpenRouterService]
/// when the user routes through OpenRouter, this service only when
/// they've configured an OpenAI API key directly. Covers the standard
/// chat-completions surface plus model listing via [getModels].
///
class OpenAIService {
  final Dio _dio;
  final AiTransferClientAdmission? consentAdmission;
  final ProviderApiKey _credential;
  String get _apiKey => _credential.headerValue;

  /// Receives inputs this provider rejected, so the catalog stops offering
  /// them for that model.
  final CapabilityRejectionReporter? capabilityRejections;

  AiTransferRoute get transferRoute => directAiTransferRoute(
    id: 'openai',
    name: 'OpenAI',
    baseUrl: _dio.options.baseUrl,
  );

  OpenAIService({
    required String apiKey,
    bool storedCredential = false,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    this.consentAdmission,
    this.capabilityRejections,
  }) : _credential = ProviderApiKey.load(
         apiKey,
         provider: 'openai',
         storedCredential: storedCredential,
         invalidKey: () =>
             OpenAIException('Invalid API key', code: 'auth_error'),
       ),
       _dio = dio ?? httpClientFactory() {
    _dio.options = BaseOptions(
      baseUrl: ApiConstants.openAiBaseUrl,
      connectTimeout: ApiConstants.connectionTimeout,
      receiveTimeout: ApiConstants.receiveTimeout,
      headers: {
        'Authorization': 'Bearer $_apiKey',
        'Content-Type': 'application/json',
      },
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

  /// Fetch available models
  Future<List<OpenAIModel>> getModels() async {
    _credential.requireValid();
    try {
      final response = await _dio.get('/models');
      final data = response.data['data'] as List;

      // Filter to only chat models
      final chatModels = data
          .map((json) => OpenAIModel.fromJson(json as Map<String, dynamic>))
          .where((model) => isChatModelId(model.id))
          .toList();

      // Sort by name
      chatModels.sort((a, b) => a.name.compareTo(b.name));

      return chatModels;
    } on DioException catch (e) {
      final error = _handleError(e);
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: apiProviderFailureFields(
          operation: 'openai_model_list',
          provider: 'openai',
          statusCode: e.response?.statusCode,
          dioExceptionType: e.type,
          errorCode: error.errorCode,
        ),
        error: e,
      );
      throw error;
    }
  }

  /// Whether [modelId] is a chat-completions model worth listing: a GPT or
  /// o-series family member, minus variants the chat endpoint cannot serve
  /// (realtime, speech, transcription, Responses-only) and legacy snapshots.
  /// Embeddings, Whisper, DALL-E, gpt-image and moderation ids name no chat
  /// family and are dropped by the parse itself.
  static bool isChatModelId(String modelId) {
    final parsed = ParsedModelId.parse('openai', modelId);
    if (parsed == null) return false;
    if (parsed.tags.any(_nonChatTags.contains)) return false;
    return !_legacySnapshots.any(modelId.contains);
  }

  static const _nonChatTags = {
    'instruct',
    'realtime',
    'tts',
    'transcribe',
    // Responses-API-only variants.
    'pro',
    'codex',
    'deep',
  };

  static const _legacySnapshots = ['0301', '0314', '0613'];

  /// Send a streaming chat completion request
  /// Returns StreamingChunk which may contain both content and reasoning
  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<OpenAIChatMessage> messages,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    CancelToken? cancelToken,
  }) async* {
    _credential.requireValid();
    final recordUsage = SessionLogger.providerUsageRecorder();
    try {
      final requestMessages = _messagesWithAiSafetyPolicy(messages);
      final family = ParsedModelId.parse('openai', modelId);
      final reasoningModel = family != null && familySupportsReasoning(family);
      // Reasoning consumes the same completion budget as visible output.
      // Sampling is unsupported on o-series and on active GPT reasoning.
      // Only explicitly disabled reasoning on the documented newer GPT
      // family admits a requested temperature; aliases fail conservatively.
      final samplingAllowed =
          !reasoningModel ||
          (family.family == 'gpt' &&
              family.version != null &&
              family.version! >= ModelVersion.parse('5.1') &&
              reasoningEffort == 'none');
      final response = await _dio.post<ResponseBody>(
        '/chat/completions',
        cancelToken: cancelToken,
        data: {
          'model': modelId,
          'messages': requestMessages.map((m) => m.toJson()).toList(),
          'stream': true,
          'stream_options': {'include_usage': true},
          if (samplingAllowed) 'temperature': ?temperature,
          'max_completion_tokens': ?maxTokens,
          // Note: OpenAI o1 models use 'reasoning_effort' parameter directly
          'reasoning_effort': ?reasoningEffort,
        },
        options: Options(
          responseType: ResponseType.stream,
          extra: {
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: {
              for (final message in messages) ...message.sourceData,
            },
          },
        ),
      );

      final stream = response.data!.stream;
      var terminal = false;

      await for (final payload in decodeSseDataPayloads(stream)) {
        final data = payload;
        if (data == '[DONE]') return;
        if (data.isEmpty || data == 'ping') continue;

        try {
          final json = jsonDecode(data) as Map<String, dynamic>;
          if (json.containsKey('error')) {
            // An accepted response may fail without a choices array. Do not
            // copy provider-controlled content into diagnostics or silently
            // turn its following DONE into success.
            throw OpenAIException(
              'The provider rejected the response.',
              code: 'api_error',
              providerCode: json['error'] is Map
                  ? (json['error'] as Map)['code']?.toString()
                  : null,
            );
          }
          final generationId = json['id'] as String?;
          final rawUsage = json['usage'] as Map<String, dynamic>?;
          final outputDetails = rawUsage?['completion_tokens_details'];
          if (outputDetails is Map) {
            ModelRetryScope.captureReasoningTokens(
              outputDetails['reasoning_tokens'],
            );
          }
          final usage = rawUsage == null
              ? null
              : TokenUsage(
                  promptTokens:
                      (rawUsage['prompt_tokens'] as num?)?.toInt() ?? 0,
                  completionTokens:
                      (rawUsage['completion_tokens'] as num?)?.toInt() ?? 0,
                  totalTokens: (rawUsage['total_tokens'] as num?)?.toInt() ?? 0,
                );
          recordUsage(usage);
          final choices = json['choices'] as List?;
          if (choices == null || choices.isEmpty) {
            if (generationId != null || usage != null) {
              yield StreamingChunk(generationId: generationId, usage: usage);
            }
            continue;
          }

          final choice = choices[0] as Map<String, dynamic>;
          final finishReason = choice['finish_reason'] as String?;
          if (finishReason != null) {
            if (!isSupportedChatFinishReason(finishReason)) {
              if (generationId != null || usage != null) {
                yield StreamingChunk(generationId: generationId, usage: usage);
              }
              throw OpenAIException(
                'The provider did not complete the response.',
                code: 'api_error',
              );
            }
            terminal = true;
          }
          final delta = choice['delta'] as Map<String, dynamic>?;
          if (delta == null) {
            if (generationId != null || usage != null || finishReason != null) {
              yield StreamingChunk(
                generationId: generationId,
                usage: usage,
                finishReason: finishReason,
              );
            }
            continue;
          }

          final content = delta['content'] as String?;

          // Extract reasoning (OpenAI o1 models may use different fields)
          String? reasoning = delta['reasoning'] as String?;
          reasoning ??= delta['reasoning_content'] as String?;

          if ((content != null && content.isNotEmpty) ||
              (reasoning != null && reasoning.isNotEmpty) ||
              generationId != null ||
              usage != null ||
              finishReason != null) {
            yield StreamingChunk(
              content: content,
              reasoning: reasoning,
              generationId: generationId,
              usage: usage,
              finishReason: finishReason,
            );
          }
        } on OpenAIException {
          rethrow;
        } catch (error) {
          AppLogger.instance.event(
            LogEvents.apiProviderFailed,
            fields: apiProviderFailureFields(
              operation: 'openai_stream_chunk',
              provider: 'openai',
              modelId: modelId,
              errorCode: AppErrorCode.providerApiError,
            ),
          );
          throw OpenAIException('Malformed stream chunk', code: 'api_error');
        }
      }
      if (!terminal && !(cancelToken?.isCancelled ?? false)) {
        throw OpenAIException(
          'The response ended before completion.',
          code: 'network_error',
        );
      }
    } on DioException catch (e) {
      // A cancellation we asked for is not a provider failure: end the stream
      // quietly so nothing is logged, shown, or retried.
      if (e.type == DioExceptionType.cancel &&
          (cancelToken?.isCancelled ?? false)) {
        return;
      }
      await capabilityRejections?.reportDioFailure(
        e,
        modelKey: capabilityModelKey('openAi', modelId),
        requested: requestedCapabilitiesFromChatMessages(
          messages.map((message) => message.toJson()),
        ),
      );
      // The body is still a byte stream here; decode it so the provider's
      // own message survives into the error.
      final error = _handleError(
        e,
        body: await providerErrorPayload(e, provider: 'openai'),
      );
      AppLogger.instance.event(
        LogEvents.apiProviderFailed,
        fields: apiProviderFailureFields(
          operation: 'openai_stream',
          provider: 'openai',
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

  List<OpenAIChatMessage> _messagesWithAiSafetyPolicy(
    List<OpenAIChatMessage> messages,
  ) {
    if (!includeAiSafetyPolicy) return messages;
    final alreadyInjected = messages.any(
      (message) =>
          message.role == 'system' &&
          containsAiSafetyPolicyPrompt(message.content),
    );
    if (alreadyInjected) return messages;

    return <OpenAIChatMessage>[
      const OpenAIChatMessage(role: 'system', content: aiSafetySystemPrompt),
      ...messages,
    ];
  }

  /// [body] replaces the response data when the caller decoded a streamed
  /// error body.
  OpenAIException _handleError(DioException e, {Object? body}) {
    if (e.error is AiTransferAdmissionException) throw e.error!;
    if (e.response != null) {
      final statusCode = e.response!.statusCode;
      final data = body ?? e.response!.data;

      String message = 'Request failed';
      String? providerCode;
      if (data is Map && data['error'] != null) {
        final error = data['error'];
        if (error is Map) {
          message = error['message'] as String? ?? message;
          providerCode = error['code']?.toString();
        } else if (error is String) {
          message = error;
        }
      }

      OpenAIException responseError(
        String description, {
        String? code,
        Duration? retryAfter,
        Duration? requestedWait,
      }) => OpenAIException(
        description,
        code: code,
        statusCode: statusCode,
        providerCode: providerCode,
        retryAfter: retryAfter,
        requestedWait: requestedWait,
        credentialRejected: code == 'auth_error',
      );
      if (isProviderKeyRejection(statusCode, data)) {
        return OpenAIException(
          'Invalid API key',
          code: 'auth_error',
          statusCode: statusCode,
          credentialRejected: true,
        );
      }

      // Only 401 is an auth error here; a plain 403 stays a generic failure.
      switch (statusCode) {
        case 401:
          return responseError('Invalid API key', code: 'auth_error');
        case 429:
          final headers = e.response!.headers;
          final retryAfter = parseRetryAfter(headers);
          return responseError(
            'Rate limit exceeded',
            code: 'rate_limit',
            retryAfter: retryAfter,
            // An unreadable header is logged once, by the first read.
            requestedWait: retryAfter == null
                ? null
                : parseRetryAfter(headers, bound: null),
          );
        case 503:
          return responseError(
            'Service unavailable',
            code: 'service_unavailable',
          );
        default:
          return responseError(message, code: 'api_error');
      }
    }

    if (e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.sendTimeout) {
      return OpenAIException('Connection timeout', code: 'timeout');
    }
    if (e.type == DioExceptionType.receiveTimeout) {
      return OpenAIException('Response timeout', code: 'timeout');
    }

    return OpenAIException(
      'Network error: ${e.message}',
      code: 'network_error',
    );
  }
}

/// Exception thrown by OpenAI service
class OpenAIException
    with LoggableError
    implements Exception, ProviderCredentialRefusal {
  final String message;
  final String? code;

  /// HTTP status retained for retry admission and precise failure traces.
  final int? statusCode;

  /// Provider quota/context code, separate from the display error category.
  final String? providerCode;

  /// The wait a 429 named in `Retry-After`, bounded to 0-60 s; null when the
  /// header was absent or unreadable.
  final Duration? retryAfter;

  /// The whole wait behind [retryAfter], only for telling the person; null
  /// when there was none or a [Duration] cannot hold it.
  final Duration? requestedWait;

  /// Whether the key's plan or quota is used up, as opposed to a short rate
  /// window that clears after [retryAfter].
  bool get quotaExhausted => providerCode == 'insufficient_quota';

  @override
  final bool credentialRejected;

  OpenAIException(
    this.message, {
    this.code,
    this.statusCode,
    this.providerCode,
    this.retryAfter,
    this.requestedWait,
    this.credentialRejected = false,
  });

  @override
  String get errorCode => switch (code) {
    'auth_error' => AppErrorCode.providerAuthenticationFailed,
    'rate_limit' => AppErrorCode.providerRateLimited,
    'service_unavailable' => AppErrorCode.providerServiceUnavailable,
    'timeout' => AppErrorCode.providerTimeout,
    'network_error' => AppErrorCode.providerNetworkError,
    'api_error' => AppErrorCode.providerApiError,
    _ => AppErrorCode.apiUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    if (code case final code?) 'providerCode': LogValue.token(code),
  };

  @override
  String toString() => 'OpenAIException: $message';
}
