// SPDX-License-Identifier: MIT
import '../../core/network/http_client_factory.dart';
import '../debug_control/session_logger.dart';
import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../features/chat/domain/web_search_settings.dart';
import '../../features/chat/domain/ai_safety_policy.dart';
import '../../core/errors/provider_authentication.dart';
import '../agent/runtime/contracts/prompt_types.dart';
import '../logging/failure_diagnosis.dart';
import '../models/capability_error_classifier.dart';
import '../privacy/ai_transfer_client_admission.dart';
import '../privacy/ai_transfer_consent_provider.dart';
import '../storage/secure_storage_provider.dart';
import 'api_logging_interceptor.dart';
import 'codex_auth_service.dart';
import 'model_server_tools.dart';
import 'openrouter_service.dart';
import 'openrouter/model_retry_scope.dart';
import 'sse/sse_decoder.dart';
import 'streaming_chunk.dart';

const _codexBase = 'https://chatgpt.com/backend-api/codex';

/// A model advertised to this ChatGPT account by the Codex catalog.
class CodexModel {
  const CodexModel({
    required this.id,
    required this.name,
    this.contextLength,
    this.supportsVision = false,
    this.supportsReasoning = false,
  });
  final String id;
  final String name;
  final int? contextLength;
  final bool supportsVision;
  final bool supportsReasoning;
}

final asyncCodexServiceProvider = FutureProvider<CodexService?>((ref) async {
  final auth = ref.watch(codexAuthProvider);
  final original = await auth.readCredentials();
  if (original == null) return null;
  final storage = ref.watch(secureStorageProvider);
  final originalCredentials = await storage.readCodexCredentials();
  if (originalCredentials == null) return null;
  return CodexService(
    auth: auth,
    httpClientFactory: ref.watch(httpClientFactoryProvider),
    consentAdmission: createAiTransferClientAdmission(ref, () async {
      final currentRaw = await storage.readCodexCredentials();
      if (currentRaw == null) return false;
      final accountId = original.accountId;
      return accountId != null
          ? CodexCredentials.decode(currentRaw)?.accountId == accountId
          : currentRaw == originalCredentials;
    }),
  );
});

/// Codex account backend adapter. This endpoint is a Codex client surface,
/// not the OpenAI Platform API; it never accepts an OpenAI API key.
class CodexService implements AgentModelService {
  CodexService({
    required this.auth,
    this.consentAdmission,
    Dio? dio,
    HttpClientFactory httpClientFactory = createHttpClient,
  }) : _dio =
           dio ??
           httpClientFactory(
             BaseOptions(
               baseUrl: _codexBase,
               connectTimeout: const Duration(seconds: 20),
               receiveTimeout: const Duration(minutes: 5),
             ),
           ) {
    _dio.interceptors.add(
      AiTransferAdmissionInterceptor(
        admission: consentAdmission,
        resolveRoute: (_) async => transferRoute,
      ),
    );
    _dio.httpClientAdapter = AiTransferAdmissionAdapter(_dio.httpClientAdapter);
    ApiLoggingInterceptor.attachTo(_dio);
  }

  final CodexAuthService auth;
  final Dio _dio;
  @override
  final AiTransferClientAdmission? consentAdmission;

  AiTransferRoute get transferRoute => directAiTransferRoute(
    id: 'chatgpt_codex',
    name: 'ChatGPT Codex',
    baseUrl: _codexBase,
  );

  Future<List<CodexModel>> getModels() async {
    final credentials = await auth.validCredentials();
    late final Response<Map<String, dynamic>> response;
    try {
      response = await _dio.get<Map<String, dynamic>>(
        '/models',
        queryParameters: const {'client_version': '0.150.0'},
        options: Options(headers: _headers(credentials)),
      );
    } on DioException catch (error) {
      throw StateError(
        'ChatGPT model catalog request failed (${error.response?.statusCode ?? 'network'}).',
      );
    }
    final entries = response.data?['models'];
    if (entries is! List) {
      throw StateError('ChatGPT model catalog is unavailable.');
    }
    return [
      for (final raw in entries)
        if (raw is Map &&
            raw['slug'] is String &&
            (raw['visibility'] == null || raw['visibility'] == 'list') &&
            raw['supported_in_api'] != false)
          CodexModel(
            id: raw['slug'] as String,
            name: (raw['display_name'] as String?) ?? raw['slug'] as String,
            contextLength: raw['context_window'] as int?,
            supportsVision:
                raw['supports_image_input'] == true ||
                (raw['input_modalities'] is List &&
                    (raw['input_modalities'] as List).contains('image')),
            supportsReasoning: raw['supports_reasoning_summaries'] == true,
          ),
    ];
  }

  @override
  Stream<StreamingChunk> streamMessage({
    AiTransferPurpose? transferPurpose,
    AiTransferConsentOperation? transferOperation,
    bool Function()? requestIsCurrent,
    required String modelId,
    required List<ChatMessage> messages,
    String? freeTierPurpose,
    double? temperature,
    int? maxTokens,
    String? reasoningEffort,
    double? topP,
    int? topK,
    double? minP,
    double? topA,
    double? frequencyPenalty,
    double? presencePenalty,
    double? repetitionPenalty,
    int? seed,
    List<String>? stopSequences,
    bool supportsImageGeneration = false,
    bool zdrEnabled = false,
    bool webSearchEnabled = false,
    WebSearchSettings? webSearchSettings,
    List<Map<String, dynamic>>? tools,
    List<ModelServerTool>? serverTools,
    void Function(ModelServerToolActivity)? onServerToolActivity,
    PromptCacheDirectives? promptCache,
    bool captureProviderReplay = false,
    CancelToken? cancelToken,
  }) async* {
    final recordUsage = SessionLogger.providerUsageRecorder();
    final credentials = await auth.validCredentials();
    final input = _input(messages);
    final safetyMessages =
        includeAiSafetyPolicy &&
            !messages.any(
              (m) =>
                  m.role == 'system' && containsAiSafetyPolicyPrompt(m.content),
            )
        ? <ChatMessage>[
            const ChatMessage(role: 'system', content: aiSafetySystemPrompt),
            ...messages,
          ]
        : messages;
    final instructions = safetyMessages
        .where(
          (message) => message.role == 'system' || message.role == 'developer',
        )
        .map((message) => message.content)
        .join('\n\n');
    final requestTools = _tools(tools ?? const []);
    for (final tool in serverTools ?? const <ModelServerTool>[]) {
      if (tool is ModelWebFetch) {
        throw UnsupportedError('ChatGPT Codex does not support web_fetch.');
      }
      if (tool is ModelWebSearch &&
          !requestTools.any((entry) => entry['type'] == 'web_search')) {
        requestTools.add(tool.toResponsesJson());
      }
    }
    if (webSearchEnabled &&
        !requestTools.any((tool) => tool['type'] == 'web_search')) {
      requestTools.add({'type': 'web_search'});
    }
    final nativeSearchRequested = requestTools.any(
      (tool) => tool['type'] == 'web_search',
    );
    final body = <String, dynamic>{
      'model': modelId,
      'instructions': instructions.isEmpty
          ? 'You are a helpful assistant.'
          : instructions,
      'input': input,
      'store': false,
      'stream': true,
      'prompt_cache_key': ?promptCache?.promptCacheKey,
      if (reasoningEffort != null && reasoningEffort != 'none')
        'include': ['reasoning.encrypted_content'],
      if (reasoningEffort != null && reasoningEffort != 'none')
        'reasoning': {'effort': reasoningEffort, 'summary': 'auto'},
      if (requestTools.isNotEmpty) ...{
        'tools': requestTools,
        'tool_choice': 'auto',
        'parallel_tool_calls': true,
      },
    };
    late final Response<ResponseBody> response;
    try {
      response = await _dio.post<ResponseBody>(
        '/responses',
        data: body,
        cancelToken: cancelToken,
        options: Options(
          responseType: ResponseType.stream,
          headers: {..._headers(credentials), 'Accept': 'text/event-stream'},
          extra: {
            apiCallerParsesStreamFailureOption: true,
            aiTransferPurposeOption: transferPurpose,
            aiTransferOperationOption: transferOperation,
            aiTransferRequestCurrentOption: ?requestIsCurrent,
            aiTransferSourceDataOption: {
              for (final message in messages) ...message.sourceData,
            },
          },
        ),
      );
    } on DioException catch (error) {
      if (error.error is AiTransferAdmissionException) throw error.error!;
      if (CancelToken.isCancel(error)) rethrow;
      if (error.response case final response?) {
        // Stream-mode HTTP errors carry bytes too. Retain their provider code
        // alongside the original transport verdict and Retry-After headers.
        Object? payload;
        try {
          payload = await providerErrorPayload(error, provider: 'chatgpt');
        } finally {
          // The interceptor deferred a streamed 403 to this parser and stays
          // the owner of its single HTTP failure event. Only a reviewed key
          // discriminator makes the refusal a credential failure.
          ApiLoggingInterceptor.completeStreamFailure(
            error,
            modelUnavailable: false,
            parsedDiagnosis:
                isProviderKeyRejection(response.statusCode, payload)
                ? providerKeyRejectionDiagnosis
                : directProviderAccessDeniedDiagnosis,
          );
        }
        throw error.copyWith(
          response: Response<Object?>(
            requestOptions: response.requestOptions,
            data: payload,
            statusCode: response.statusCode,
            statusMessage: response.statusMessage,
            headers: response.headers,
            extra: response.extra,
            redirects: response.redirects,
            isRedirect: response.isRedirect,
          ),
        );
      }
      rethrow;
    }
    final calls = <Map<String, dynamic>>[];
    var emittedText = false;
    var completedResponse = false;
    final citations = <String, WebSearchCitation>{};
    final searchIds = <String>{};
    final queries = <String>[];
    final reasoningItems = <Map<String, dynamic>>[];
    void recordSearch(Object? id, Object? action) {
      if (id is! String) return;
      var changed = searchIds.add(id);
      if (action is Map) {
        final candidates = [
          action['query'],
          if (action['queries'] is List) ...action['queries'] as List,
        ];
        for (final candidate in candidates) {
          if (candidate is String &&
              candidate.isNotEmpty &&
              !queries.contains(candidate)) {
            queries.add(candidate);
            changed = true;
          }
        }
      }
      if (changed) {
        onServerToolActivity?.call(
          ModelServerToolActivity(
            count: searchIds.length,
            queries: List.unmodifiable(queries),
          ),
        );
      }
    }

    await for (final payload in decodeSseDataPayloads(response.data!.stream)) {
      if (payload == '[DONE]') break;
      final Map<String, dynamic> event;
      try {
        event = jsonDecode(payload) as Map<String, dynamic>;
      } on Object {
        // Malformed JSON may have carried answer text: fail loudly rather
        // than return a silently truncated reply. Unknown but well-formed
        // event kinds are still ignored below.
        throw StateError('ChatGPT response stream is malformed.');
      }
      final kind = event['type'];
      if (kind == 'response.output_text.delta') {
        final delta = event['delta'];
        if (delta is String && delta.isNotEmpty) {
          emittedText = true;
          yield StreamingChunk(content: delta);
        }
      } else if (kind == 'response.output_text.annotation.added') {
        final annotation = event['annotation'];
        final parsed = ModelCitation.tryParse(annotation);
        if (parsed != null) {
          final citation = WebSearchCitation(
            url: parsed.url,
            title: parsed.title,
            startIndex: parsed.startIndex,
            endIndex: parsed.endIndex,
          );
          citations['${citation.url}:${citation.startIndex}:${citation.endIndex}'] =
              citation;
          yield StreamingChunk(citations: [citation], webSearchUsed: true);
        }
      } else if (kind == 'response.web_search_call.in_progress' ||
          kind == 'response.web_search_call.searching' ||
          kind == 'response.web_search_call.completed') {
        final item = event['item'];
        final id = event['item_id'] ?? (item is Map ? item['id'] : null);
        final action = item is Map ? item['action'] : null;
        recordSearch(id, action);
        yield const StreamingChunk(webSearchUsed: true);
      } else if (kind == 'response.function_call_arguments.delta') {
        final delta = event['delta'];
        if (delta is String && delta.isNotEmpty) ModelRetryScope.toolDelta();
      } else if (kind == 'response.output_item.added') {
        final item = event['item'];
        if (item is Map && item['type'] == 'function_call') {
          // Count creation without exposing partial calls to chat or tools.
          ModelRetryScope.toolDelta();
        }
        if (item is Map && item['type'] == 'web_search_call') {
          recordSearch(item['id'], item['action']);
        }
      } else if (kind == 'response.reasoning_summary_text.delta') {
        final delta = event['delta'];
        if (delta is String && delta.isNotEmpty) {
          yield StreamingChunk(reasoning: delta);
        }
      } else if (kind == 'response.output_item.done') {
        final item = event['item'];
        if (captureProviderReplay &&
            item is Map &&
            item['type'] == 'reasoning' &&
            item['encrypted_content'] is String) {
          reasoningItems.add(Map<String, dynamic>.from(item));
        }
        if (item is Map && item['type'] == 'web_search_call') {
          recordSearch(item['id'], item['action']);
        }
        if (item is Map && item['type'] == 'function_call') {
          calls.add({
            'id': item['call_id'],
            'type': 'function',
            'function': <String, dynamic>{
              'name': item['name'],
              'arguments': item['arguments'],
            },
          });
        }
      } else if (kind == 'response.completed') {
        completedResponse = true;
        final completed = event['response'];
        if (completed is Map) {
          for (final item
              in completed['output'] is List
                  ? completed['output'] as List
                  : const []) {
            if (item is Map && item['type'] == 'web_search_call') {
              recordSearch(item['id'], item['action']);
            }
            if (item is! Map || item['type'] != 'message') continue;
            for (final part
                in item['content'] is List
                    ? item['content'] as List
                    : const []) {
              if (part is! Map || part['annotations'] is! List) continue;
              for (final raw in part['annotations'] as List) {
                final parsed = ModelCitation.tryParse(raw);
                if (parsed == null) continue;
                final citation = WebSearchCitation(
                  url: parsed.url,
                  title: parsed.title,
                  startIndex: parsed.startIndex,
                  endIndex: parsed.endIndex,
                );
                citations['${citation.url}:${citation.startIndex}:${citation.endIndex}'] =
                    citation;
              }
            }
          }
          if (!emittedText) {
            for (final item
                in completed['output'] is List
                    ? completed['output'] as List
                    : const []) {
              if (item is! Map || item['type'] != 'message') continue;
              for (final part
                  in item['content'] is List
                      ? item['content'] as List
                      : const []) {
                if (part is Map &&
                    part['type'] == 'output_text' &&
                    part['text'] is String) {
                  yield StreamingChunk(content: part['text'] as String);
                }
              }
            }
          }
          final usage = completed['usage'];
          if (usage is Map) {
            final outputDetails = usage['output_tokens_details'];
            if (outputDetails is Map) {
              ModelRetryScope.captureReasoningTokens(
                outputDetails['reasoning_tokens'],
              );
            }
            final inputTokens = usage['input_tokens'] as int? ?? 0;
            final outputTokens = usage['output_tokens'] as int? ?? 0;
            final tokens = TokenUsage(
              promptTokens: inputTokens,
              completionTokens: outputTokens,
              totalTokens: inputTokens + outputTokens,
            );
            recordUsage(tokens);
            yield StreamingChunk(usage: tokens);
          }
        }
        yield StreamingChunk(
          citations: nativeSearchRequested && citations.isNotEmpty
              ? citations.values.toList()
              : null,
          webSearchUsed: citations.isNotEmpty || searchIds.isNotEmpty,
          toolCalls: calls.isEmpty
              ? null
              : requireCompletedFunctionToolCalls(calls),
          finishReason: calls.isEmpty ? 'stop' : 'tool_calls',
          providerReplay: reasoningItems.isEmpty
              ? null
              : {
                  'reasoning_items': List<Map<String, dynamic>>.unmodifiable(
                    reasoningItems,
                  ),
                },
        );
      } else if (kind == 'error' || kind == 'response.failed') {
        throw StateError('ChatGPT Codex response failed.');
      }
    }
    if (!completedResponse) {
      throw StateError('ChatGPT Codex response stream ended early.');
    }
  }

  static Map<String, String> _headers(CodexCredentials credentials) => {
    'Authorization': 'Bearer ${credentials.accessToken}',
    'Content-Type': 'application/json',
    'originator': 'unboundchat',
    'User-Agent': 'UnboundChat/1.0',
    if (credentials.accountId != null)
      'ChatGPT-Account-ID': credentials.accountId!,
    if (credentials.residency != null)
      'x-openai-internal-codex-residency': credentials.residency!,
  };

  static List<Map<String, dynamic>> _tools(List<Map<String, dynamic>> tools) =>
      [
        for (final tool in tools)
          if (tool['type'] == 'function' && tool['function'] is Map)
            {
              'type': 'function',
              'name': (tool['function'] as Map)['name'],
              'description': (tool['function'] as Map)['description'] ?? '',
              'parameters': (tool['function'] as Map)['parameters'] ?? {},
            },
      ];

  static List<Map<String, dynamic>> _input(List<ChatMessage> messages) {
    final input = <Map<String, dynamic>>[];
    for (final message in messages) {
      if (message.role == 'system' || message.role == 'developer') continue;
      if (message.role == 'tool') {
        if (message.toolCallId == null) continue;
        if (message.files.isNotEmpty || message.audioFiles.isNotEmpty) {
          throw StateError(
            'This ChatGPT model cannot accept this tool attachment.',
          );
        }
        input.add({
          'type': 'function_call_output',
          'call_id': message.toolCallId,
          'output': message.images.isEmpty
              ? message.content
              : [
                  if (message.content.isNotEmpty)
                    {'type': 'input_text', 'text': message.content},
                  for (final image in message.images)
                    {'type': 'input_image', 'image_url': image.dataUrl},
                ],
        });
        continue;
      }
      if (message.providerReplay?['reasoning_items'] case final List items) {
        for (final item in items) {
          if (item is Map &&
              item['type'] == 'reasoning' &&
              item['encrypted_content'] is String) {
            input.add(Map<String, dynamic>.from(item));
          }
        }
      }
      if (message.toolCalls != null) {
        for (final call in message.toolCalls!) {
          final function = call['function'];
          if (function is! Map) continue;
          input.add({
            'type': 'function_call',
            'call_id': call['id'],
            'name': function['name'],
            'arguments': function['arguments'],
          });
        }
      }
      if (message.content.isEmpty && message.images.isEmpty) continue;
      if (message.files.isNotEmpty || message.audioFiles.isNotEmpty) {
        throw StateError('This ChatGPT model cannot accept this attachment.');
      }
      input.add({
        'role': message.role,
        'content': [
          if (message.content.isNotEmpty)
            {
              'type': message.role == 'assistant'
                  ? 'output_text'
                  : 'input_text',
              'text': message.content,
            },
          for (final image in message.images)
            {'type': 'input_image', 'image_url': image.dataUrl},
        ],
      });
    }
    return input;
  }
}
