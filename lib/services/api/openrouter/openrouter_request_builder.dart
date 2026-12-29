// SPDX-License-Identifier: MIT
import '../../../features/chat/domain/ai_safety_policy.dart';
import '../../../features/chat/domain/web_search_settings.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../../agent/runtime/contracts/prompt_types.dart';
import '../model_server_tools.dart';
import 'openrouter_client.dart' show ChatMessage;
import 'openrouter_response_decoder.dart'
    show OpenRouterReasoningDetailsAccumulator, openRouterReplayUpstreamKey;

/// Builds the JSON request body for OpenRouter's `/chat/completions`
/// streaming endpoint.
///
/// Pure function. Given the streaming parameters that callers pass to
/// `OpenRouterService.streamMessage`, returns the `Map<String, dynamic>`
/// that Dio serializes to the request body. No I/O, no side effects
/// beyond a couple of debug log lines documenting which optional plugins
/// (Zero Data Retention provider preferences, web search) were attached.
///
/// Splitting this out of `OpenRouterService._streamMessageInternal`
/// removes ~70 lines of body assembly from the stream-driving method and
/// makes the request shape unit-testable in isolation.
///
/// See `docs/tool_execution.md` for the role this request plays in the
/// agentic-tool-call loop.
const openRouterZdrProviderPreferences = <String, dynamic>{
  'zdr': true,
  'data_collection': 'deny',
};
const openRouterZdrProviderPreferencesWithRequiredParameters =
    <String, dynamic>{
      ...openRouterZdrProviderPreferences,
      'require_parameters': true,
    };

Map<String, dynamic> buildStreamRequest({
  required String modelId,
  required List<ChatMessage> messages,
  double? temperature,
  int? maxTokens,
  String? reasoningEffort,
  // Advanced sampling parameters
  double? topP,
  int? topK,
  double? minP,
  double? topA,
  // Penalty parameters
  double? frequencyPenalty,
  double? presencePenalty,
  double? repetitionPenalty,
  // Other parameters
  int? seed,
  List<String>? stopSequences,
  bool supportsImageGeneration = false,
  bool zdrEnabled = false,
  bool webSearchEnabled = false,
  WebSearchSettings webSearchSettings = const WebSearchSettings(),
  List<Map<String, dynamic>>? tools,
  List<ModelServerTool>? serverTools,
  PromptCacheDirectives? promptCache,
}) {
  final requestMessages = chatMessagesWithAiSafetyPolicy(messages);
  final requestData = <String, dynamic>{
    'model': modelId,
    'messages': promptCache == null
        ? _requestMessagesForModel(modelId, requestMessages)
        : _runtimeRequestMessages(requestMessages, promptCache),
    'stream': true,
    // Core parameters
    'temperature': ?temperature,
    'max_tokens': ?maxTokens,
    if (reasoningEffort != null) 'reasoning': {'effort': reasoningEffort},
    // Sampling parameters
    'top_p': ?topP,
    'top_k': ?topK,
    'min_p': ?minP,
    'top_a': ?topA,
    // Penalty parameters
    'frequency_penalty': ?frequencyPenalty,
    'presence_penalty': ?presencePenalty,
    'repetition_penalty': ?repetitionPenalty,
    // Other parameters
    'seed': ?seed,
    if (stopSequences != null && stopSequences.isNotEmpty)
      'stop': stopSequences,
    // Enable image generation for models that support it
    if (supportsImageGeneration) 'modalities': ['text', 'image'],
    // Add tool definitions when provided
    if ((tools?.isNotEmpty ?? false) || (serverTools?.isNotEmpty ?? false))
      'tools': [
        ...?tools,
        for (final tool in serverTools ?? const <ModelServerTool>[])
          tool.toOpenRouterJson(),
      ],
  };

  // A model-level tools flag does not guarantee every upstream endpoint
  // supports tools. Auto routing must exclude endpoints that ignore them.
  if ((tools?.isNotEmpty ?? false) || (serverTools?.isNotEmpty ?? false)) {
    requestData['provider'] = {
      if (zdrEnabled) ...openRouterZdrProviderPreferences,
      'require_parameters': true,
    };
  }

  // Add provider preferences for Zero Data Retention.
  if (zdrEnabled) {
    requestData.putIfAbsent('provider', () => openRouterZdrProviderPreferences);
    AppLogger.instance.event(
      LogEvents.apiRequestBuildTrace,
      fields: {
        'provider': LogValue.token('openrouter'),
        'phase': LogValue.token('zdr_preferences_added'),
        'zdrEnabled': LogValue.flag(true),
      },
    );
  }

  // Add web search plugin when enabled.
  //
  // Native search is used for OpenAI, Anthropic, Perplexity, and xAI
  // models; Exa is the fallback for other models when `engine` is null
  // (auto-select).
  if (webSearchEnabled) {
    final plugin = <String, dynamic>{'id': 'web'};

    // Add max_results (used by Exa, ignored by native).
    plugin['max_results'] = webSearchSettings.maxResults;

    // Add engine override if specified (null = auto-select).
    if (webSearchSettings.engineOverride != null) {
      plugin['engine'] = webSearchSettings.engineOverride;
    }

    requestData['plugins'] = [plugin];

    // Add search_context_size for native search (separate from plugins).
    // This affects cost and depth for OpenAI, Anthropic, etc.
    requestData['web_search_options'] = {
      'search_context_size': webSearchSettings.searchContextSize,
    };

    AppLogger.instance.event(
      LogEvents.apiRequestBuildTrace,
      fields: {
        'provider': LogValue.token('openrouter'),
        'phase': LogValue.token('web_search_added'),
        'searchEngine': LogValue.token(
          webSearchSettings.engineOverride ?? 'auto',
        ),
        'maxResults': LogValue.count(webSearchSettings.maxResults),
        'contextSize': LogValue.token(webSearchSettings.searchContextSize),
      },
    );
  }

  return requestData;
}

List<Map<String, dynamic>> _runtimeRequestMessages(
  List<ChatMessage> messages,
  PromptCacheDirectives cache,
) {
  final upstream = _replayUpstreamToKeep(messages);
  final result = <Map<String, dynamic>>[
    for (final message in messages)
      {
        ...message.toJson(),
        // Rows saved before fragments were merged at decode time replay the
        // same whole items; merging is idempotent for already-whole items.
        if (message.providerReplay?['reasoning_details'] case final List details
            when _replayUpstream(message) == null ||
                _replayUpstream(message) == upstream)
          'reasoning_details':
              (OpenRouterReasoningDetailsAccumulator()..addAll(details))
                  .items(),
      },
  ];
  if (!cache.explicitBreakpoints) return result;
  final marker = <String, String>{
    'type': 'ephemeral',
    if (cache.ttl == PromptCacheTtl.oneHour) 'ttl': '1h',
  };
  var used = 0;
  for (var i = 0; i < result.length; i++) {
    final message = result[i];
    if (message['role'] != 'system') continue;
    final content = message['content'];
    if (content is! String ||
        content.isEmpty ||
        containsAiSafetyPolicyPrompt(content)) {
      continue;
    }
    final split = (cache.systemStableChars ?? content.length).clamp(
      0,
      content.length,
    );
    final parts = <Map<String, dynamic>>[];
    if (split > 0) {
      parts.add({
        'type': 'text',
        'text': content.substring(0, split),
        'cache_control': marker,
      });
      used++;
    }
    if (split < content.length && used < 4) {
      parts.add({
        'type': 'text',
        'text': content.substring(split),
        'cache_control': marker,
      });
      used++;
    } else if (split < content.length) {
      parts.add({'type': 'text', 'text': content.substring(split)});
    }
    message['content'] = parts;
    break;
  }
  var trailing = cache.trailingMessageBreakpoints.clamp(0, 4 - used);
  for (var i = result.length - 1; i >= 0 && trailing > 0; i--) {
    final message = result[i];
    if (message['role'] == 'system') continue;
    final content = message['content'];
    if (content is String && content.isNotEmpty) {
      message['content'] = [
        {'type': 'text', 'text': content, 'cache_control': marker},
      ];
    } else if (content is List &&
        content.isNotEmpty &&
        content.last is Map &&
        (content.last as Map)['type'] == 'text' &&
        ((content.last as Map)['text'] as String?)?.isNotEmpty == true) {
      final last = Map<String, dynamic>.from(content.last as Map);
      last['cache_control'] = marker;
      message['content'] = [...content.sublist(0, content.length - 1), last];
    } else {
      continue;
    }
    trailing--;
  }
  return result;
}

/// The upstream provider whose reasoning a v2 request may replay.
///
/// OpenRouter routes one model to several upstreams (`openai/*` goes to
/// OpenAI or Azure), and encrypted reasoning decrypts only where it was made.
/// A history carrying reasoning from two upstreams is refused before any
/// provider sees it: HTTP 400 "Your request contains encrypted reasoning or
/// compaction content from multiple providers. No single provider can
/// decrypt the mixed history." The newest
/// tagged reasoning wins, so the next call stays where the turn now runs;
/// older reasoning from another upstream is left out. Untagged rows (saved
/// before the tag existed) are kept, and the model-call runner strips all
/// replay once if the provider still refuses it.
String? _replayUpstreamToKeep(List<ChatMessage> messages) {
  for (final message in messages.reversed) {
    if (message.providerReplay?['reasoning_details'] is! List) continue;
    final upstream = _replayUpstream(message);
    if (upstream != null) return upstream;
  }
  return null;
}

String? _replayUpstream(ChatMessage message) {
  final value = message.providerReplay?[openRouterReplayUpstreamKey];
  return value is String && value.isNotEmpty ? value : null;
}

List<Map<String, dynamic>> _requestMessagesForModel(
  String modelId,
  List<ChatMessage> messages,
) {
  final jsonMessages = messages.map((message) => message.toJson()).toList();
  if (!_isAnthropicFamilyModel(modelId)) return jsonMessages;

  // Keep the stable system prefix and one rolling conversation prefix cached.
  int? breakpointMessageIndex;
  for (var index = 0; index < jsonMessages.length; index++) {
    final message = jsonMessages[index];
    if (message['role'] != 'system') break;
    final content = message['content'];
    if (content is String && content.isNotEmpty) {
      breakpointMessageIndex = index;
    }
  }

  if (breakpointMessageIndex != null) {
    final systemMessage = jsonMessages[breakpointMessageIndex];
    final systemPrompt = systemMessage['content'] as String;
    jsonMessages[breakpointMessageIndex] = {
      ...systemMessage,
      'content': [
        {
          'type': 'text',
          'text': systemPrompt,
          'cache_control': {'type': 'ephemeral'},
        },
      ],
    };
  }
  // A trailing user message starts the next turn; a trailing tool message
  // completes the previous turn. Cache the last complete prefix in either case.
  if (jsonMessages.length > 2) {
    final index =
        jsonMessages.length - (jsonMessages.last['role'] == 'user' ? 2 : 1);
    final message = jsonMessages[index];
    if (index > (breakpointMessageIndex ?? -1) &&
        message['role'] != 'system' &&
        message['content'] is String &&
        (message['content'] as String).isNotEmpty) {
      jsonMessages[index] = {
        ...message,
        'content': [
          {
            'type': 'text',
            'text': message['content'],
            'cache_control': {'type': 'ephemeral'},
          },
        ],
      };
    }
  }
  return jsonMessages;
}

bool _isAnthropicFamilyModel(String modelId) =>
    modelId.startsWith('anthropic/');

List<ChatMessage> chatMessagesWithAiSafetyPolicy(List<ChatMessage> messages) {
  if (!includeAiSafetyPolicy) return messages;
  final alreadyInjected = messages.any(
    (message) =>
        message.role == 'system' &&
        containsAiSafetyPolicyPrompt(message.content),
  );
  if (alreadyInjected) return messages;

  return <ChatMessage>[
    const ChatMessage(role: 'system', content: aiSafetySystemPrompt),
    ...messages,
  ];
}
