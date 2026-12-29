// SPDX-License-Identifier: MIT
import '../../debug_control/session_logger.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../streaming_chunk.dart';
import '../model_server_tools.dart';
import 'model_retry_scope.dart';
import 'openrouter_errors.dart'
    show ApiErrorCode, OpenRouterException, detectErrorCode;

/// Decodes a single SSE event JSON map into a [StreamingChunk].
///
/// One instance per streaming response. The decoder is stateful because
/// tool calls arrive incrementally as
/// `delta.tool_calls[i] = {index, id?, function: {name?, arguments?}}`
/// across multiple events; the accumulator builds up each call's full
/// shape until the chunk carrying `finish_reason='tool_calls'` arrives,
/// at which point the completed list is flushed onto the emitted chunk
/// via an emit-once gate.
///
/// **Error frame handling**: when the JSON map contains an `error` key
/// the decoder throws [OpenRouterException] carrying the API's message
/// and a classified [ApiErrorCode]. The caller's outer `await for`
/// rethrows `OpenRouterException` so the listener's `onError` surfaces
/// the failure. Malformed answer/tool fields abort the accepted stream; its
/// partial output remains interrupted and is never silently spliced.
///
/// See `docs/tool_execution.md` for the agentic-tool-call loop that
/// consumes the decoded chunks.
class OpenRouterResponseDecoder {
  final _recordUsage = SessionLogger.providerUsageRecorder();

  /// Per-stream tool call accumulator. Each map index is a separate tool
  /// call being built up across multiple delta chunks.
  final Map<int, Map<String, String>> _toolCallAccumulator = {};
  final Map<String, WebSearchCitation> _serverCitations = {};
  final Set<String> _serverSearchIds = {};
  final List<String> _serverSearchQueries = [];
  final _reasoningDetails = OpenRouterReasoningDetailsAccumulator();

  /// The upstream provider OpenRouter routed this response to (for example
  /// `OpenAI` or `Azure`). Encrypted reasoning only decrypts there.
  String? _upstreamProvider;

  bool _toolCallsCompleted = false;

  /// True while an executable cohort still awaits its valid tool terminal.
  bool get hasPendingToolCalls => _toolCallAccumulator.isNotEmpty;

  /// Whether the request enabled image generation. Affects diagnostic
  /// logging and image-field extraction.
  final bool supportsImageGeneration;

  /// Whether the request enabled web search. Affects `webSearchUsed`
  /// flag computation and citation logging.
  final bool webSearchEnabled;
  final bool serverToolsEnabled;
  final bool captureProviderReplay;
  final void Function(ModelServerToolActivity)? onServerToolActivity;

  OpenRouterResponseDecoder({
    this.supportsImageGeneration = false,
    this.webSearchEnabled = false,
    this.serverToolsEnabled = false,
    this.captureProviderReplay = false,
    this.onServerToolActivity,
  });

  /// Retains independently valid billing metadata from a rejected event.
  ///
  /// This does not advance response or tool state. Invalid usage remains
  /// unknown, while a valid generation ID can still support reconciliation.
  /// The caller must also surface the original response failure.
  StreamingChunk? decodeMetadata(Map<String, dynamic> json) {
    final rawId = json['id'];
    final generationId = rawId is String && rawId.isNotEmpty ? rawId : null;
    final rawUsage = json['usage'];
    TokenUsage? usage;
    if (rawUsage is Map<String, dynamic>) {
      final details = rawUsage['prompt_tokens_details'];
      final validDetails = details == null || details is Map<String, dynamic>;
      final values = [
        rawUsage['prompt_tokens'],
        rawUsage['completion_tokens'],
        rawUsage['total_tokens'],
        rawUsage['cost'],
        if (details is Map<String, dynamic>) details['cached_tokens'],
      ];
      if (validDetails &&
          values.take(4).any((value) => value != null) &&
          values.every(
            (value) =>
                value == null || (value is num && value.isFinite && value >= 0),
          )) {
        usage = _parseUsage(rawUsage);
        _recordUsage(usage);
      }
    }
    if (generationId == null && usage == null) return null;
    return StreamingChunk(generationId: generationId, usage: usage);
  }

  /// Decode one SSE event JSON map. Returns null when the event carries
  /// no chunk-worthy data (empty delta, accumulator-only updates, etc.).
  /// Throws [OpenRouterException] when the event is an in-stream error
  /// frame.
  StreamingChunk? decode(Map<String, dynamic> json) {
    if (json.containsKey('error')) {
      final error = json['error'];
      String message = 'Unknown error';
      String? errorCode;

      if (error is Map) {
        message = error['message'] as String? ?? message;
        errorCode = error['code']?.toString();
      } else if (error is String) {
        message = error;
      }

      final status = inStreamErrorStatus(json);
      final detectedCode = detectErrorCode(message, errorCode, status);
      throw OpenRouterException(
        message,
        code: detectedCode,
        rawMessage: message,
        statusCode: status,
      );
    }

    final slug = json['provider'];
    if (_upstreamProvider == null && slug is String && slug.isNotEmpty) {
      _upstreamProvider = slug;
    }

    // Capture generation ID from response (used to fetch cost data).
    final generationId = json['id'] as String?;
    if (generationId != null) {
      AppLogger.instance.event(
        LogEvents.apiStreamDecodeTrace,
        fields: {
          'provider': LogValue.token('openrouter'),
          'phase': LogValue.token('generation_id_received'),
          'hasGenerationId': LogValue.flag(true),
        },
      );
    }

    final usage = _parseUsage(json['usage']);
    _recordUsage(usage);
    final rawChoices = json['choices'];
    if (rawChoices != null && rawChoices is! List) {
      throw const FormatException('Invalid choices field');
    }
    final choices = rawChoices as List?;
    if (choices == null || choices.isEmpty) {
      if (usage == null && generationId == null) return null;
      return StreamingChunk(usage: usage, generationId: generationId);
    }

    if (choices[0] is! Map) throw const FormatException('Invalid choice');
    final choice = choices[0] as Map;
    for (final field in ['delta', 'message']) {
      if (choice[field] != null && choice[field] is! Map<String, dynamic>) {
        throw const FormatException('Invalid response fields');
      }
    }
    final delta = choice['delta'] is Map<String, dynamic>
        ? choice['delta'] as Map<String, dynamic>
        : null;
    final message = choice['message'] is Map<String, dynamic>
        ? choice['message'] as Map<String, dynamic>
        : null;
    final responseData = delta ?? message ?? <String, dynamic>{};
    _recordServerActivity(responseData, json);

    // Track finish_reason (arrives in final chunk).
    final finishReason = choice['finish_reason'] as String?;

    // Accumulate tool calls from incremental delta chunks.
    String? toolCallStarted;
    final deltaToolCalls = responseData['tool_calls'] as List?;
    if (_toolCallsCompleted &&
        deltaToolCalls != null &&
        deltaToolCalls.isNotEmpty) {
      throw const FormatException('Function call cohort already completed');
    }
    if (deltaToolCalls != null) {
      for (final tc in deltaToolCalls) {
        if (tc is! Map) throw const FormatException('Invalid tool delta');
        final idx = tc['index'] as int? ?? 0;
        if (idx < 0 || (tc['type'] != null && tc['type'] != 'function')) {
          throw const FormatException('Invalid function call identity');
        }
        final isNew = !_toolCallAccumulator.containsKey(idx);
        _toolCallAccumulator.putIfAbsent(
          idx,
          () => {'id': '', 'name': '', 'arguments': ''},
        );
        final acc = _toolCallAccumulator[idx]!;
        if (tc['id'] != null) {
          acc['id'] = tc['id'] as String;
        }
        final fn = tc['function'] as Map<String, dynamic>?;
        if ((tc['id'] as String? ?? '').isNotEmpty ||
            (fn?['name'] as String? ?? '').isNotEmpty ||
            (fn?['arguments'] as String? ?? '').isNotEmpty) {
          ModelRetryScope.toolDelta();
        }
        if (fn != null) {
          if (fn['name'] != null) {
            final named = acc['name']!.isNotEmpty;
            acc['name'] = fn['name'] as String;
            if (!named && acc['name']!.isNotEmpty) {
              toolCallStarted = acc['name'];
            }
            if (isNew) {
              AppLogger.instance.event(
                LogEvents.apiToolCallDecodeTrace,
                fields: {
                  'provider': LogValue.token('openrouter'),
                  'phase': LogValue.token('detected'),
                  'toolIndex': LogValue.number(idx),
                  'hasCallId': LogValue.flag(tc['id'] != null),
                },
              );
            }
          }
          if (fn['arguments'] != null) {
            acc['arguments'] = acc['arguments']! + (fn['arguments'] as String);
          }
        }
      }
    }

    // Debug: Log response structure for image generation troubleshooting.
    if (supportsImageGeneration) {
      AppLogger.instance.event(
        LogEvents.apiImageResponseDecodeTrace,
        fields: {
          'provider': LogValue.token('openrouter'),
          'fieldCount': LogValue.count(responseData.length),
          'imageCount': LogValue.count(
            (responseData['images'] as List?)?.length ?? 0,
          ),
        },
      );
    }

    // Extract content and images separately.
    String? content;

    final rawContent = responseData['content'];
    if (rawContent != null && rawContent is! String && rawContent is! List) {
      throw const FormatException('Invalid content field');
    }
    if (rawContent is String) {
      content = rawContent;
    } else if (rawContent is List) {
      // Handle multimodal response (text + images).
      final textParts = <String>[];
      for (final part in rawContent) {
        if (part is Map && part['type'] == 'text') {
          textParts.add(part['text'] as String? ?? '');
        }
      }
      content = textParts.join('\n');
    }

    // Strip leaked model control tokens (e.g. Gemini's <ctrl46>).
    // These are internal tokens that sometimes leak through OpenRouter's
    // parsing and are never valid user-facing content.
    if (content != null) {
      content = content.replaceAll(RegExp(r'<ctrl\d+>'), '');
      if (content.isEmpty) content = null;
    }

    final imageUrls = openRouterImageUrls(responseData);

    // Extract reasoning from various possible formats.
    String? reasoning;

    // OpenRouter format: reasoning_details array.
    final reasoningDetails = responseData['reasoning_details'] as List?;
    if (reasoningDetails != null && reasoningDetails.isNotEmpty) {
      if (captureProviderReplay) _reasoningDetails.addAll(reasoningDetails);
      reasoning = reasoningDetails.map(openRouterReasoningDetailText).join();
    }

    if (reasoning == null || reasoning.isEmpty) {
      reasoning = responseData['reasoning'] as String?;
    }

    if (reasoning == null || reasoning.isEmpty) {
      reasoning = responseData['reasoning_content'] as String?;
    }

    // Parse web search citations from annotations.
    final citations = <WebSearchCitation>[];
    final annotations = responseData['annotations'] is List
        ? responseData['annotations'] as List
        : const [];
    if (annotations.isNotEmpty) {
      int citationIndex = 1;
      for (final annotation in annotations) {
        if (annotation is Map<String, dynamic>) {
          final type = annotation['type'] as String?;
          if (type == 'url_citation' ||
              annotation.containsKey('url') ||
              annotation.containsKey('url_citation')) {
            final parsed = ModelCitation.tryParse({
              ...annotation,
              'type': 'url_citation',
            });
            if (parsed == null) continue;
            final citation = WebSearchCitation(
              url: parsed.url,
              title: parsed.title,
              snippet:
                  annotation['text'] as String? ??
                  annotation['snippet'] as String?,
              startIndex: parsed.startIndex,
              endIndex: parsed.endIndex,
              citationIndex: citationIndex++,
            );
            citations.add(citation);
            if (serverToolsEnabled) {
              _serverCitations['${citation.url}:${citation.startIndex}:${citation.endIndex}'] =
                  citation;
            }
          }
        }
      }
      if (citations.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.apiWebSearchDecodeTrace,
          fields: {
            'provider': LogValue.token('openrouter'),
            'phase': LogValue.token('citations_parsed'),
            'citationCount': LogValue.count(citations.length),
          },
        );
      }
    }

    // Parse web search images from search results.
    final searchImages = <WebSearchImage>[];
    final searchImagesData =
        responseData['search_images'] as List? ??
        json['search_images'] as List?;
    if (searchImagesData != null && searchImagesData.isNotEmpty) {
      AppLogger.instance.event(
        LogEvents.apiWebSearchDecodeTrace,
        fields: {
          'provider': LogValue.token('openrouter'),
          'phase': LogValue.token('image_data_found'),
          'imageCount': LogValue.count(searchImagesData.length),
        },
      );
      for (final imageData in searchImagesData) {
        if (imageData is Map<String, dynamic>) {
          searchImages.add(WebSearchImage.fromJson(imageData));
        }
      }
      if (searchImages.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.apiWebSearchDecodeObserved,
          fields: {
            'provider': LogValue.token('openrouter'),
            'phase': LogValue.token('images_parsed'),
            'imageCount': LogValue.count(searchImages.length),
          },
        );
      }
    } else if (webSearchEnabled) {
      // Check other possible locations for images.
      final imagesField =
          json['images'] as List? ?? responseData['images'] as List?;
      if (imagesField != null) {
        AppLogger.instance.event(
          LogEvents.apiWebSearchDecodeTrace,
          fields: {
            'provider': LogValue.token('openrouter'),
            'phase': LogValue.token('alternate_images_found'),
            'imageCount': LogValue.count(imagesField.length),
          },
        );
      }
    }

    // Extract audio output data (for audio-output models).
    String? audioData;
    String? audioTranscript;
    final audioOutput = responseData['audio'] as Map<String, dynamic>?;
    if (audioOutput != null) {
      audioData = audioOutput['data'] as String?;
      audioTranscript = audioOutput['transcript'] as String?;
    }

    // Validate and seal the whole cohort once. A repeated terminal may carry
    // usage, but no later delta can mutate or re-emit executable calls.
    List<Map<String, dynamic>>? completedToolCalls;
    if (finishReason == 'tool_calls' && !_toolCallsCompleted) {
      completedToolCalls = requireCompletedFunctionToolCalls(
        _toolCallAccumulator.entries.map((e) {
          final acc = e.value;
          return {
            'id': acc['id'],
            'type': 'function',
            'function': {'name': acc['name'], 'arguments': acc['arguments']},
          };
        }),
      );
      _toolCallsCompleted = true;
      _toolCallAccumulator.clear();
      AppLogger.instance.event(
        LogEvents.apiToolCallDecodeOk,
        fields: {
          'provider': LogValue.token('openrouter'),
          'phase': LogValue.token('completed'),
          'toolCount': LogValue.count(completedToolCalls.length),
        },
      );
    }
    if (finishReason != null && hasPendingToolCalls) {
      throw const FormatException('Unfinished function call cohort');
    }

    // Yield chunk if we have any content, usage data, generation ID,
    // citations, or tool calls.
    if ((content != null && content.isNotEmpty) ||
        (reasoning != null && reasoning.isNotEmpty) ||
        imageUrls.isNotEmpty ||
        citations.isNotEmpty ||
        searchImages.isNotEmpty ||
        audioData != null ||
        usage != null ||
        generationId != null ||
        completedToolCalls != null ||
        toolCallStarted != null ||
        finishReason != null) {
      return StreamingChunk(
        content: content,
        reasoning: reasoning,
        imageUrls: imageUrls.isNotEmpty ? imageUrls : null,
        usage: usage,
        generationId: generationId,
        citations: finishReason != null && _serverCitations.isNotEmpty
            ? _serverCitations.values.toList()
            : citations.isNotEmpty
            ? citations
            : null,
        searchImages: searchImages.isNotEmpty ? searchImages : null,
        webSearchUsed:
            (webSearchEnabled &&
                (citations.isNotEmpty || searchImages.isNotEmpty)) ||
            (_serverCitations.isNotEmpty ||
                searchImages.isNotEmpty ||
                _serverSearchIds.isNotEmpty),
        toolCalls: completedToolCalls,
        finishReason: finishReason,
        providerReplay: finishReason != null && _reasoningDetails.isNotEmpty
            ? {
                'reasoning_details': _reasoningDetails.items(),
                openRouterReplayUpstreamKey: ?_upstreamProvider,
              }
            : null,
        audioData: audioData,
        audioTranscript: audioTranscript,
        toolCallStarted: toolCallStarted,
      );
    }
    return null;
  }

  void _recordServerActivity(
    Map<String, dynamic>? responseData,
    Map<String, dynamic> json,
  ) {
    final raw = responseData?['server_tool_calls'] ?? json['server_tool_calls'];
    if (raw is! List) return;
    for (final item in raw) {
      if (item is! Map || item['type'] != 'openrouter:web_search') continue;
      final id = item['id'];
      if (id is! String || !_serverSearchIds.add(id)) continue;
      final query = item['query'];
      if (query is String && query.isNotEmpty) {
        _serverSearchQueries.add(query);
      }
      onServerToolActivity?.call(
        ModelServerToolActivity(
          count: _serverSearchIds.length,
          queries: List.unmodifiable(_serverSearchQueries),
        ),
      );
    }
  }

  TokenUsage? _parseUsage(Object? rawUsage) {
    if (rawUsage is! Map<String, dynamic>) return null;

    final completionDetails = rawUsage['completion_tokens_details'];
    if (completionDetails is Map) {
      ModelRetryScope.captureReasoningTokens(
        completionDetails['reasoning_tokens'],
      );
    }
    final promptTokens = (rawUsage['prompt_tokens'] as num?)?.toInt() ?? 0;
    final completionTokens =
        (rawUsage['completion_tokens'] as num?)?.toInt() ?? 0;
    final totalTokens =
        (rawUsage['total_tokens'] as num?)?.toInt() ??
        (promptTokens + completionTokens);
    final promptTokenDetails =
        rawUsage['prompt_tokens_details'] as Map<String, dynamic>?;
    final cachedTokens = (promptTokenDetails?['cached_tokens'] as num?)
        ?.toInt();
    if (cachedTokens != null) {
      AppLogger.instance.event(
        LogEvents.apiUsageDecodeTrace,
        fields: {
          'provider': LogValue.token('openrouter'),
          'cachedTokens': LogValue.count(cachedTokens),
        },
      );
    }
    return TokenUsage(
      promptTokens: promptTokens,
      completionTokens: completionTokens,
      totalTokens: totalTokens,
      cachedTokens: cachedTokens,
      cost: (rawUsage['cost'] as num?)?.toDouble(),
    );
  }
}

/// Every image URL in one OpenRouter message or streamed delta.
///
/// Image-output models return their pictures in the `images` array as base64
/// data URLs, in `choices[].message` for a whole response and in
/// `choices[].delta` for a stream; some providers instead put `image_url`
/// parts in a multimodal `content` list. Both shapes are read, in order.
List<String> openRouterImageUrls(Map<String, dynamic> message) {
  final urls = <String>[];
  void add(Object? part) {
    if (part is! Map) return;
    final url = switch (part['image_url']) {
      {'url': final String url} => url,
      final String url => url,
      _ => null,
    };
    if (url != null && url.isNotEmpty) urls.add(url);
  }

  if (message['content'] case final List content) {
    for (final part in content) {
      if (part is Map && part['type'] == 'image_url') add(part);
    }
  }
  if (message['images'] case final List images) images.forEach(add);
  return urls;
}

/// The readable text of one `reasoning_details` item; empty when it has none.
///
/// `reasoning.text` items carry `text`. `reasoning.summary` items carry their
/// text in `summary`: OpenAI models routed through OpenRouter stream their
/// reasoning only as these summaries, so reading `text` alone shows nothing.
/// `reasoning.encrypted` items carry opaque `data` that is never shown.
String openRouterReasoningDetailText(Object? detail) {
  if (detail is! Map || detail['type'] == 'reasoning.encrypted') return '';
  for (final key in const ['text', 'summary', 'content']) {
    final value = detail[key];
    final text = value is List
        ? value
              .map(
                (part) => part is String
                    ? part
                    : part is Map && part['text'] is String
                    ? part['text'] as String
                    : '',
              )
              .join()
        : value is String
        ? value
        : '';
    if (text.isNotEmpty) return text;
  }
  return '';
}

/// The HTTP status an in-stream error frame reports, when it names one.
///
/// OpenRouter reports an upstream failure after the 200 response has begun
/// as `{"error": {"code": 429, "message": ...}}` inside the SSE stream.
/// Hermes (agent/chat_completion_helpers.py `_status_code_from_payload`)
/// reads the status from `status_code`, `status` or `http_status` on the
/// frame or its `error`, then `error.code`, and classifies the error by that
/// status exactly as an HTTP error (agent/error_classifier.py: 429 is a
/// retryable rate limit, 5xx a retryable server error).
int? inStreamErrorStatus(Map<String, dynamic> frame) {
  final error = frame['error'];
  final candidates = [
    frame['status_code'],
    frame['status'],
    frame['http_status'],
    if (error is Map) ...[
      error['status_code'],
      error['status'],
      error['http_status'],
      error['code'],
    ],
  ];
  for (final value in candidates) {
    final status = value is int
        ? value
        : value is String
        ? int.tryParse(
            RegExp(
                  r'(?:HTTP_STATUS/)?\b([1-5]\d\d)\b',
                  caseSensitive: false,
                ).firstMatch(value)?.group(1) ??
                '',
          )
        : null;
    if (status != null && status >= 100 && status < 600) return status;
  }
  return null;
}

/// Replay key naming the upstream provider that produced the reasoning.
const openRouterReplayUpstreamKey = 'upstreamProvider';

/// Rebuilds whole `reasoning_details` items from streamed delta fragments.
///
/// OpenRouter streams one reasoning item as many `delta.reasoning_details`
/// fragments that share an `index` and `type` (docs/llms-full.txt, "Responses
/// API Shape" → "Streaming Behavior Notes": "The complete reasoning sequence
/// is built by concatenating all chunks in order"). A replayed assistant
/// message must carry the items the model produced, unmodified and in order
/// ("Preserving Reasoning Blocks"), which is the shape a non-streaming
/// response returns: one item per index. Replaying every fragment as its own
/// item sends the provider dozens of partial summaries per tool round.
///
/// Fragments with the same `index` and `type` merge: their `text`, `summary`,
/// `data` and `signature` strings concatenate in arrival order and other
/// fields keep their first non-null value. A fragment without an integer
/// `index` is kept as its own item.
class OpenRouterReasoningDetailsAccumulator {
  final List<Map<String, Object?>> _items = [];
  final List<Object?> _opaque = [];
  final List<int> _order = [];
  final Map<String, int> _byKey = {};

  static const _concatenated = {'text', 'summary', 'data', 'signature'};

  bool get isNotEmpty => _order.isNotEmpty;

  void addAll(Iterable<Object?> details) {
    for (final detail in details) {
      if (detail is! Map) {
        _order.add(-(_opaque.length + 1));
        _opaque.add(detail);
        continue;
      }
      final fragment = detail.cast<String, Object?>();
      final index = fragment['index'];
      final key = index is int ? '$index\x00${fragment['type']}' : null;
      final existing = key == null ? null : _byKey[key];
      if (existing == null) {
        if (key != null) _byKey[key] = _items.length;
        _order.add(_items.length);
        _items.add(Map<String, Object?>.of(fragment));
        continue;
      }
      final merged = _items[existing];
      for (final entry in fragment.entries) {
        final previous = merged[entry.key];
        final value = entry.value;
        if (_concatenated.contains(entry.key) &&
            previous is String &&
            value is String) {
          merged[entry.key] = previous + value;
        } else if (previous == null && value != null) {
          merged[entry.key] = value;
        }
      }
    }
  }

  /// The merged items in first-arrival order.
  List<Object?> items() => List<Object?>.unmodifiable([
    for (final position in _order)
      position >= 0
          ? Map<String, Object?>.unmodifiable(_items[position])
          : _opaque[-position - 1],
  ]);
}
