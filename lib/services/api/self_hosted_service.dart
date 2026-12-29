// SPDX-License-Identifier: MIT
import 'dart:async';

import 'provider_api_key.dart';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../../core/network/http_client_factory.dart';
import '../../core/errors/exceptions.dart';
import '../../core/errors/provider_authentication.dart';
import '../../core/async/bounded.dart';
import '../../features/chat/domain/ai_safety_policy.dart';
import '../../features/self_hosted/domain/models/self_hosted_endpoint.dart';
import '../../services/logging/app_logger.dart';
import '../debug_control/session_logger.dart';
import '../logging/failure_diagnosis.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import '../models/capability_error_classifier.dart';
import 'api_logging_interceptor.dart';
import 'sse/sse_decoder.dart';
import 'streaming_chunk.dart';
import 'openrouter/model_retry_scope.dart';
import 'openrouter/openrouter_errors.dart' show detectErrorCode;

import '../privacy/ai_transfer_client_admission.dart';
import '../privacy/ai_transfer_consent_scope.dart';

/// Service for communicating with OpenAI-compatible self-hosted LLM servers
/// (Ollama, llama.cpp, vLLM, LM Studio, LocalAI, text-generation-webui, etc.).
class SelfHostedService {
  final Dio _dio;
  late final ProviderApiKey _credential;
  final AiTransferClientAdmission? consentAdmission;
  final String baseUrl;
  final String? endpointId;
  final String? routingRevision;

  /// Receives inputs this server rejected (e.g. Ollama's "does not support
  /// tools"), so the catalog stops offering them for that model.
  final CapabilityRejectionReporter? capabilityRejections;

  AiTransferRoute get transferRoute => directAiTransferRoute(
    id: 'self-hosted',
    name: 'Self-hosted server',
    baseUrl: _dio.options.baseUrl,
    endpointId: endpointId,
    routingRevision: routingRevision,
  );

  SelfHostedService({
    required this.baseUrl,
    String? apiKey,
    bool storedCredential = false,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
    this.consentAdmission,
    this.endpointId,
    this.routingRevision,
    this.capabilityRejections,
    Future<bool> Function()? endpointIsCurrent,
  }) : _dio = dio ?? httpClientFactory() {
    final hasConfiguredKey =
        apiKey != null && (storedCredential || apiKey.isNotEmpty);
    _credential = hasConfiguredKey
        ? ProviderApiKey.load(
            apiKey,
            provider: 'self_hosted',
            storedCredential: storedCredential,
            invalidKey: () => SelfHostedException(
              'Authentication failed. Check your API key.',
              code: 'auth_error',
            ),
          )
        : const ProviderApiKey.absent();
    apiKey = _credential.headerValue;
    final transportIssue = SelfHostedEndpoint.validateTransport(
      baseUrl,
      // Rejected stored keys cannot reach HTTP: every operation first calls
      // requireValid. Keep local HTTP endpoints buildable for that recovery.
      hasApiKey: _credential.headerValue.isNotEmpty,
    );
    if (transportIssue != null) {
      throw SelfHostedTransportException(transportIssue);
    }

    _dio.options = BaseOptions(
      baseUrl: baseUrl,
      connectTimeout: const Duration(seconds: 15),
      receiveTimeout: const Duration(seconds: 300),
      headers: {
        'Content-Type': 'application/json',
        if (apiKey.isNotEmpty) 'Authorization': 'Bearer $apiKey',
      },
    );

    _dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: consentAdmission,
        resolveRoute: (_) async => transferRoute,
      ),
    );

    _dio.httpClientAdapter = AiTransferAdmissionAdapter(
      _dio.httpClientAdapter,
      finalAdmission: endpointIsCurrent == null
          ? null
          : (options) async {
              // Probes and generation share the same live endpoint authority. No
              // redirect may forward a credential or payload beyond this admission.
              options.followRedirects = false;
              try {
                if (!await endpointIsCurrent()) {
                  throw const AiTransferAdmissionException(
                    AiTransferAdmissionFailure.contextChanged,
                  );
                }
              } catch (error, stackTrace) {
                AppLogger.instance.event(
                  LogEvents.uiPrivacySettingBlocked,
                  fields: {
                    'setting': LogValue.token('self_hosted_endpoint'),
                    ...failureReasonFields(
                      error,
                      fallbackCode: AppErrorCode.aiTransferUnavailable,
                    ),
                  },
                  error: error,
                  stackTrace: stackTrace,
                  localErrorDetail: false,
                );
                rethrow;
              }
            },
    );
    ApiLoggingInterceptor.attachTo(_dio);
    SessionLogger.attachIfActive(_dio);
  }

  /// Fetch available models from the server.
  Future<List<SelfHostedModel>> getModels({
    required String endpointId,
    required String endpointName,
  }) async {
    _credential.requireValid();
    final cancelToken = CancelToken();
    try {
      // Discovery must not inherit the long budget needed for generation.
      // The wall deadline also bounds interceptors and trickling responses.
      final response = await bounded(
        _dio.get(
          '/models',
          cancelToken: cancelToken,
          options: Options(
            receiveTimeout: const Duration(seconds: 10),
            sendTimeout: const Duration(seconds: 10),
          ),
        ),
        within: const Duration(seconds: 10),
        onTimeout: LogEvents.apiHttpRequestTimedOut,
        reportError: (error, elapsed) {
          // Dio failures retain the interceptor/caller reporting owner. Only
          // this wall deadline bypasses Dio and needs a separate outcome.
          if (error is TimeoutException) {
            AppLogger.instance.event(
              LogEvents.apiHttpRequestTimedOut,
              fields: {
                'operation': LogValue.token('model_catalog'),
                'provider': LogValue.token('self_hosted'),
                'endpointId': LogValue.token(endpointId),
                ...failureReasonFields(
                  error,
                  fallbackCode: AppErrorCode.providerTimeout,
                ),
                'elapsedMs': LogValue.elapsed(elapsed),
              },
              error: error,
              localErrorDetail: false,
            );
          }
        },
      );
      final data = response.data['data'] as List? ?? [];

      final models = data
          .map(
            (json) => SelfHostedModel.fromJson(
              json as Map<String, dynamic>,
              endpointId: endpointId,
              endpointName: endpointName,
            ),
          )
          .toList();

      models.sort((a, b) => a.id.compareTo(b.id));

      AppLogger.instance.event(
        LogEvents.apiModelCatalogOk,
        fields: {
          'provider': LogValue.token('self_hosted'),
          'modelCount': LogValue.count(models.length),
        },
      );
      return models;
    } on DioException catch (e) {
      throw _handleError(e);
    } finally {
      // Release the socket on wall timeout instead of leaving a request behind.
      cancelToken.cancel();
    }
  }

  /// Test connection to the server. Returns model count on success.
  Future<ConnectionTestResult> testConnection({
    required String endpointId,
    required String endpointName,
  }) async {
    try {
      _credential.requireValid();
      // log-hygiene: ignore key_load already reports the invalid stored credential once; return the connection UI failure.
    } on SelfHostedException catch (error) {
      return ConnectionTestResult.failure(
        message: error.userMessage,
        failureCode: error.code == 'auth_error'
            ? ConnectionTestFailureCode.authentication
            : null,
      );
    }
    try {
      // Use a short timeout for test connection
      final response = await _dio.get(
        '/models',
        options: Options(receiveTimeout: const Duration(seconds: 10)),
      );
      final data = response.data['data'] as List? ?? [];

      AppLogger.instance.event(
        LogEvents.apiConnectionTestOk,
        fields: {
          'provider': LogValue.token('self_hosted'),
          'modelCount': LogValue.count(data.length),
        },
      );
      return ConnectionTestResult.success(modelCount: data.length);
    } on DioException catch (e) {
      final error = _handleError(e);
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: {
          'operation': LogValue.token('connection_test'),
          'provider': LogValue.token('self_hosted'),
          'errorCode': LogValue.errorCode(error.errorCode),
        },
        error: e,
      );
      return ConnectionTestResult.failure(
        message: error.userMessage,
        // The legacy auth_error category also includes generic HTTP 403 policy
        // failures. Only explicit credential rejection changes the UI copy.
        failureCode:
            e.response?.statusCode == 401 ||
                isProviderKeyRejection(e.response?.statusCode, e.response?.data)
            ? ConnectionTestFailureCode.authentication
            : null,
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.apiProviderDegraded,
        fields: {
          'operation': LogValue.token('connection_test'),
          'provider': LogValue.token('self_hosted'),
          'errorCode': LogValue.errorCode(AppErrorCode.apiUnclassified),
        },
        error: e,
      );
      return ConnectionTestResult.failure(message: 'Unexpected error: $e');
    }
  }

  /// Send a streaming chat completion request.
  ///
  /// Mirrors the SSE parsing pattern from OpenAI, with additional
  /// support for tool calls and reasoning tokens used by some
  /// self-hosted models.
  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    Set<AiTransferData> sourceData = const {},
    required String modelId,
    required List<Map<String, dynamic>> messages,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? frequencyPenalty,
    double? presencePenalty,
    List<Map<String, dynamic>>? tools,
    CancelToken? cancelToken,
  }) async* {
    _credential.requireValid();
    final recordUsage = SessionLogger.providerUsageRecorder();
    try {
      final requestMessages = jsonMessagesWithAiSafetyPolicy(messages);
      final body = <String, dynamic>{
        'model': modelId,
        'messages': requestMessages,
        'stream': true,
        'temperature': ?temperature,
        'max_tokens': ?maxTokens,
        'reasoning_effort': ?reasoningEffort,
        'top_p': ?topP,
        'top_k': ?topK,
        'frequency_penalty': ?frequencyPenalty,
        'presence_penalty': ?presencePenalty,
        if (tools != null && tools.isNotEmpty) 'tools': tools,
      };

      final response = await _dio.post<ResponseBody>(
        '/chat/completions',
        data: body,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          extra: {
            apiCallerParsesStreamFailureOption: true,
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: sourceData,
          },
        ),
      );

      final stream = response.data!.stream;

      // Accumulate tool calls across chunks (streamed incrementally)
      final toolCallAccumulator = <int, _ToolCallAccumulator>{};
      var terminal = false;
      var toolCallsCompleted = false;

      List<Map<String, dynamic>>? completeTools(String? reason) {
        if (reason == 'tool_calls') {
          // Providers may repeat the terminal event to attach usage. The
          // executable cohort is sealed after its first complete validation.
          if (toolCallsCompleted) return null;
          final completed = requireCompletedFunctionToolCalls(
            toolCallAccumulator.values.map((a) => a.toJson()),
          );
          toolCallsCompleted = true;
          toolCallAccumulator.clear();
          return completed;
        }
        if (reason != null && toolCallAccumulator.isNotEmpty) {
          throw const FormatException('Unfinished function call cohort');
        }
        return null;
      }

      await for (final payload in decodeSseDataPayloads(stream)) {
        final data = payload;
        if (data.isEmpty || data == 'ping') continue;
        if (data == '[DONE]') {
          // Yield accumulated tool calls if any
          if (toolCallAccumulator.isNotEmpty) {
            yield StreamingChunk(
              toolCalls: requireCompletedFunctionToolCalls(
                toolCallAccumulator.values.map((a) => a.toJson()),
              ),
              finishReason: 'tool_calls',
            );
          }
          return;
        }

        TokenUsage? usage;
        var metadataEmitted = false;
        try {
          final json = jsonDecode(data) as Map<String, dynamic>;
          // Extract usage (may appear in final chunks)
          final usageJson = json['usage'] as Map<String, dynamic>?;
          if (usageJson != null) {
            final prompt = _parseTokenCount(usageJson['prompt_tokens']);
            final completion = _parseTokenCount(usageJson['completion_tokens']);
            final total = _parseTokenCount(usageJson['total_tokens']);
            if (prompt != null || completion != null || total != null) {
              usage = TokenUsage(
                promptTokens: prompt ?? 0,
                completionTokens: completion ?? 0,
                totalTokens: total ?? 0,
              );
            }
          }
          recordUsage(usage);
          if (json.containsKey('error')) {
            throw SelfHostedException(
              'The provider rejected the response.',
              code: 'api_error',
              providerCode: json['error'] is Map
                  ? (json['error'] as Map)['code']?.toString()
                  : null,
            );
          }

          final rawUsage = json['usage'];
          if (rawUsage is Map) {
            final details = rawUsage['completion_tokens_details'];
            if (details is Map) {
              ModelRetryScope.captureReasoningTokens(
                details['reasoning_tokens'],
              );
            }
          }
          final choices = json['choices'] as List?;
          if (choices == null || choices.isEmpty) {
            if (usage != null) yield StreamingChunk(usage: usage);
            continue;
          }

          final choice = choices[0] as Map<String, dynamic>;
          final delta = choice['delta'] as Map<String, dynamic>?;
          final finishReason = choice['finish_reason'] as String?;
          if (finishReason != null) {
            if (!isSupportedChatFinishReason(finishReason)) {
              if (usage != null) {
                metadataEmitted = true;
                yield StreamingChunk(usage: usage);
              }
              throw SelfHostedException(
                'The provider did not complete the response.',
                code: 'api_error',
              );
            }
            terminal = true;
          }

          if (delta == null) {
            // Final chunk may have only finish_reason
            if (finishReason != null) {
              yield StreamingChunk(
                toolCalls: completeTools(finishReason),
                finishReason: finishReason,
                usage: usage,
              );
            } else if (usage != null) {
              yield StreamingChunk(usage: usage);
            }
            continue;
          }

          // Extract content
          final content = delta['content'] as String?;

          // Extract reasoning (various field names)
          String? reasoning = delta['reasoning'] as String?;
          reasoning ??= delta['reasoning_content'] as String?;

          // Accumulate tool calls (streamed incrementally)
          final toolCallDeltas = delta['tool_calls'] as List?;
          if (toolCallsCompleted &&
              toolCallDeltas != null &&
              toolCallDeltas.isNotEmpty) {
            throw const FormatException(
              'Function call cohort already completed',
            );
          }
          if (toolCallDeltas != null) {
            for (final tc in toolCallDeltas) {
              final tcMap = tc as Map<String, dynamic>;
              final fn = tcMap['function'] as Map?;
              if ((tcMap['id'] as String? ?? '').isNotEmpty ||
                  (fn?['name'] as String? ?? '').isNotEmpty ||
                  (fn?['arguments'] as String? ?? '').isNotEmpty) {
                ModelRetryScope.toolDelta();
              }
              final index = tcMap['index'] as int? ?? 0;
              if (index < 0) {
                throw const FormatException('Invalid function call index');
              }
              toolCallAccumulator
                  .putIfAbsent(index, () => _ToolCallAccumulator())
                  .accumulate(tcMap);
            }
          }

          final completed = completeTools(finishReason);
          // A final event can contain both answer text and tool calls. Validate
          // and emit the whole cohort together, without depending on DONE.
          if ((content != null && content.isNotEmpty) ||
              (reasoning != null && reasoning.isNotEmpty) ||
              usage != null ||
              completed != null ||
              finishReason != null) {
            yield StreamingChunk(
              content: content,
              reasoning: reasoning,
              usage: usage,
              finishReason: finishReason,
              toolCalls: completed,
            );
          }
        } on InvalidCompletedFunctionToolCalls {
          if (usage != null && !metadataEmitted) {
            yield StreamingChunk(usage: usage);
          }
          throw _InvalidSelfHostedFunctionCompletion();
        } on SelfHostedException {
          if (usage != null && !metadataEmitted) {
            yield StreamingChunk(usage: usage);
          }
          rethrow;
        } catch (error) {
          if (usage != null && !metadataEmitted) {
            yield StreamingChunk(usage: usage);
          }
          AppLogger.instance.event(
            LogEvents.apiProviderFailed,
            fields: {
              ...apiProviderFailureFields(
                operation: 'self_hosted_stream_chunk',
                provider: 'self_hosted',
                modelId: modelId,
                errorCode: AppErrorCode.providerApiError,
              ),
              'reason': LogValue.token('malformed_stream_chunk'),
              'errorRuntimeType': LogValue.errorType(error),
            },
          );
          throw SelfHostedException(
            'Malformed stream chunk',
            code: 'api_error',
          );
        }
      }
      if (!terminal && !(cancelToken?.isCancelled ?? false)) {
        throw SelfHostedException(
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
      final endpoint = endpointId;
      if (endpoint != null) {
        await capabilityRejections?.reportDioFailure(
          e,
          modelKey: capabilityModelKey('selfHosted', '$endpoint/$modelId'),
          requested: requestedCapabilitiesFromChatMessages(
            messages,
            tools: tools != null && tools.isNotEmpty,
          ),
        );
      }
      // The body is still a byte stream here; decode it so the server's own
      // message survives into the error.
      Object? payload;
      try {
        payload = await providerErrorPayload(e, provider: 'self_hosted');
      } finally {
        // The interceptor deferred a streamed 403 to this parser and stays
        // the owner of its single HTTP failure event. Only a reviewed key
        // discriminator makes the refusal a credential failure.
        ApiLoggingInterceptor.completeStreamFailure(
          e,
          modelUnavailable: false,
          parsedDiagnosis:
              isProviderKeyRejection(e.response?.statusCode, payload)
              ? providerKeyRejectionDiagnosis
              : directProviderAccessDeniedDiagnosis,
        );
      }
      throw _handleError(e, body: payload);
    }
  }

  // Validate before toInt: non-finite values throw and would drop content too.
  static int? _parseTokenCount(Object? value) {
    if (value is! num || !value.isFinite || value < 0 || value > 1000000000) {
      return null;
    }
    return value.toInt();
  }

  /// [body] replaces the response data when the caller decoded a streamed
  /// error body.
  SelfHostedException _handleError(DioException e, {Object? body}) {
    if (e.error is AiTransferAdmissionException) throw e.error!;
    if (e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.unknown) {
      // Connection refused - server probably not running
      final message = e.message ?? '';
      if (message.contains('Connection refused') ||
          message.contains('ECONNREFUSED') ||
          message.contains('No address associated') ||
          message.contains('Failed host lookup')) {
        return SelfHostedException(
          'Could not connect to server. '
          'Make sure it is running and the URL is correct.',
          code: 'connection_refused',
        );
      }
      return SelfHostedException(
        'Network error: ${e.message}',
        code: 'network_error',
      );
    }

    if (e.type == DioExceptionType.connectionTimeout) {
      return SelfHostedException(
        'Connection timed out. Check the server URL and '
        'make sure the server is reachable.',
        code: 'timeout',
      );
    }

    if (e.type == DioExceptionType.receiveTimeout) {
      return SelfHostedException(
        'Response timed out. The model may be loading or '
        'the server is too slow.',
        code: 'timeout',
      );
    }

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
      } else if (data is Map && data['message'] is String) {
        // vLLM and other FastAPI servers: {"object":"error","message":...}.
        message = data['message'] as String;
        providerCode = data['code']?.toString();
      }

      SelfHostedException responseError(
        String description, {
        String? code,
        bool credentialRejected = false,
      }) => SelfHostedException(
        description,
        code: code,
        statusCode: statusCode,
        providerCode: providerCode,
        credentialRejected: credentialRejected,
      );
      if (isProviderKeyRejection(statusCode, data)) {
        return SelfHostedException(
          'Invalid API key',
          code: 'auth_error',
          statusCode: statusCode,
          credentialRejected: true,
        );
      }

      // A plain 403 keeps its auth_error code for logs, but does not name the
      // key: it reaches the default branch with credentialRejected false.
      switch (statusCode) {
        case 401:
          return responseError(
            'Authentication failed. Check your API key.',
            code: 'auth_error',
            credentialRejected: true,
          );
        case 404:
          return responseError(
            'Endpoint not found. Check the server URL '
            '(should end with /v1).',
            code: 'not_found',
          );
        case 503:
          return responseError(
            'Server unavailable. The model may still be loading.',
            code: 'service_unavailable',
          );
        default:
          return responseError(
            message,
            code: detectErrorCode(message, null, statusCode),
          );
      }
    }

    return SelfHostedException(
      'Network error: ${e.message}',
      code: 'network_error',
    );
  }
}

/// Accumulates streamed tool call deltas into a complete tool call.
class _ToolCallAccumulator {
  String? id;
  String? type;
  String? functionName;
  StringBuffer functionArguments = StringBuffer();

  void accumulate(Map<String, dynamic> delta) {
    if (delta['type'] != null && delta['type'] != 'function') {
      throw const FormatException('Unsupported function call type');
    }
    if (delta['id'] != null) id = delta['id'] as String;
    if (delta['type'] != null) type = delta['type'] as String;
    final function_ = delta['function'] as Map<String, dynamic>?;
    if (function_ != null) {
      if (function_['name'] != null) {
        functionName = function_['name'] as String;
      }
      if (function_['arguments'] != null) {
        functionArguments.write(function_['arguments'] as String);
      }
    }
  }

  Map<String, dynamic> toJson() => {
    'id': id ?? '',
    'type': type ?? 'function',
    'function': {
      'name': functionName ?? '',
      'arguments': functionArguments.toString(),
    },
  };
}

/// Expected failures that connection-test callers can localize.
enum ConnectionTestFailureCode { authentication }

/// Result of a connection test.
class ConnectionTestResult {
  final bool isSuccess;
  final int? modelCount;
  final String? message;
  final ConnectionTestFailureCode? failureCode;

  const ConnectionTestResult._({
    required this.isSuccess,
    this.modelCount,
    this.message,
    this.failureCode,
  });

  factory ConnectionTestResult.success({required int modelCount}) {
    return ConnectionTestResult._(isSuccess: true, modelCount: modelCount);
  }

  factory ConnectionTestResult.failure({
    required String message,
    ConnectionTestFailureCode? failureCode,
  }) {
    return ConnectionTestResult._(
      isSuccess: false,
      message: message,
      failureCode: failureCode,
    );
  }
}

/// Exception thrown by self-hosted service.
class SelfHostedException
    with LoggableError
    implements Exception, ProviderCredentialRefusal {
  final String message;
  final String? code;

  /// HTTP status retained for retry admission and precise failure traces.
  final int? statusCode;

  /// Provider quota/context code, separate from the display error category.
  final String? providerCode;

  @override
  final bool credentialRejected;

  SelfHostedException(
    this.message, {
    this.code,
    this.statusCode,
    this.providerCode,
    this.credentialRejected = false,
  });

  @override
  String get errorCode => switch (code) {
    'auth_error' => AppErrorCode.providerAuthenticationFailed,
    'service_unavailable' => AppErrorCode.providerServiceUnavailable,
    'not_found' => AppErrorCode.providerInvalidRequest,
    'invalid_request' => AppErrorCode.providerInvalidRequest,
    'timeout' => AppErrorCode.providerTimeout,
    'connection_refused' => AppErrorCode.providerNetworkError,
    'network_error' => AppErrorCode.providerNetworkError,
    'context_length_exceeded' => AppErrorCode.providerContextLengthExceeded,
    'payment_required' => AppErrorCode.providerPaymentRequired,
    'rate_limit' => AppErrorCode.providerRateLimited,
    'api_error' => AppErrorCode.providerApiError,
    _ => AppErrorCode.apiUnclassified,
  };

  @override
  Map<String, LogValue> get fields => {
    if (code case final code?) 'providerCode': LogValue.token(code),
    if (statusCode case final statusCode?)
      'statusCode': LogValue.number(statusCode),
  };

  String get userMessage => message;

  @override
  String toString() {
    final suffix = code == null ? '' : ' (code=$code)';
    return 'SelfHostedException: $message$suffix';
  }
}

/// Keeps provider error handling while distinguishing a refused call cohort.
class _InvalidSelfHostedFunctionCompletion extends SelfHostedException
    implements CompletedFunctionCallFailure {
  _InvalidSelfHostedFunctionCompletion()
    : super('Malformed stream chunk', code: 'api_error');
}
