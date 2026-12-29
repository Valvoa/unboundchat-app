// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../agent/trace/agent_tool_fault.dart';
import '../logging/log_events/agent_tool_argument_events.dart';

/// Normalized completion reasons supported by the chat response consumer.
/// Provider failures and unknown reasons cannot acknowledge successful EOF.
bool isSupportedChatFinishReason(String reason) =>
    const {'stop', 'length', 'content_filter', 'tool_calls'}.contains(reason);

/// A rejected function completion; no executable cohort was acknowledged.
/// Provider wrappers preserve this marker for bounded agent retry admission.
abstract interface class CompletedFunctionCallFailure implements Exception {}

/// Sanitized malformed function completion, distinct from arbitrary JSON errors.
class InvalidCompletedFunctionToolCalls extends FormatException
    implements CompletedFunctionCallFailure {
  const InvalidCompletedFunctionToolCalls(super.message);
}

/// Validates the whole executable cohort before any completed call is emitted.
/// Incomplete streamed arguments must not become a default empty invocation.
List<Map<String, dynamic>> requireCompletedFunctionToolCalls(
  Iterable<Map<String, dynamic>> calls,
) {
  final completed = calls.toList(growable: false);
  if (completed.isEmpty) {
    throw const InvalidCompletedFunctionToolCalls(
      'Missing completed function calls',
    );
  }
  final ids = <String>{};
  for (final call in completed) {
    final id = call['id'];
    final function = call['function'];
    if (id is! String ||
        id.trim().isEmpty ||
        !ids.add(id) ||
        call['type'] != 'function' ||
        function is! Map<String, dynamic> ||
        function['name'] is! String ||
        (function['name'] as String).trim().isEmpty ||
        function['arguments'] is! String) {
      if (function is Map &&
          function['name'] is String &&
          function['arguments'] is! String) {
        final name = function['name'] as String;
        ToolArgumentLogScope(
          toolName: name,
          toolLabel: AgentToolLabel.fromBuiltInName(name),
          arguments: function['arguments'],
        ).record('invalid_argument_encoding');
      }
      throw const InvalidCompletedFunctionToolCalls('Incomplete function call');
    }
    try {
      if (jsonDecode(function['arguments'] as String)
          is! Map<String, dynamic>) {
        throw const InvalidCompletedFunctionToolCalls(
          'Invalid function arguments',
        );
      }
    } on FormatException {
      logRawToolArgumentRejection(
        toolLabel: AgentToolLabel.fromBuiltInName(function['name']),
        rawArguments: function['arguments'] as String,
      );
      // The decoder's own exception can contain the provider's arguments.
      throw const InvalidCompletedFunctionToolCalls(
        'Invalid function arguments',
      );
    }
  }
  return completed;
}

/// Token usage information from the API
class TokenUsage {
  final int promptTokens;
  final int completionTokens;
  final int totalTokens;
  final int? cachedTokens;
  final double? cost;

  /// Captured at provider dispatch, so a delayed settlement cannot move a
  /// generation into a later tariff period.
  final DateTime? requestStartedAt;

  /// Google-direct modality counts. Null means unknown, not zero audio.
  final int? audioPromptTokens;
  final int? audioCachedTokens;

  /// False when reported usage/tier or additional charges cannot be priced
  /// completely by the verified direct-provider tariff.
  final bool costEstimateQualified;

  const TokenUsage({
    required this.promptTokens,
    required this.completionTokens,
    required this.totalTokens,
    this.cachedTokens,
    this.cost,
    this.requestStartedAt,
    this.audioPromptTokens,
    this.audioCachedTokens,
    this.costEstimateQualified = true,
  });

  @override
  String toString() =>
      'TokenUsage(prompt: $promptTokens, completion: $completionTokens, total: $totalTokens)';
}

/// Web search citation from OpenRouter annotations
class WebSearchCitation {
  /// The URL of the source
  final String url;

  /// The title of the source page
  final String? title;

  /// Snippet/excerpt from the source
  final String? snippet;

  /// Start index in the message content where this citation applies
  final int? startIndex;

  /// End index in the message content where this citation applies
  final int? endIndex;

  /// Citation index number (1, 2, 3...)
  final int? citationIndex;

  const WebSearchCitation({
    required this.url,
    this.title,
    this.snippet,
    this.startIndex,
    this.endIndex,
    this.citationIndex,
  });

  factory WebSearchCitation.fromJson(Map<String, dynamic> json) {
    return WebSearchCitation(
      url:
          json['url'] as String? ??
          json['url_citation']?['url'] as String? ??
          '',
      title:
          json['title'] as String? ?? json['url_citation']?['title'] as String?,
      snippet: json['snippet'] as String? ?? json['text'] as String?,
      startIndex: json['start_index'] as int?,
      endIndex: json['end_index'] as int?,
      citationIndex: json['citation_index'] as int?,
    );
  }

  @override
  String toString() =>
      'WebSearchCitation(url: $url, title: $title, range: $startIndex-$endIndex)';
}

/// Web search image returned from search results
class WebSearchImage {
  /// Full image URL
  final String url;

  /// Thumbnail URL if available
  final String? thumbnailUrl;

  /// Image title/alt text
  final String? title;

  /// Source page URL
  final String? sourceUrl;

  /// Source website name
  final String? sourceName;

  /// Image width
  final int? width;

  /// Image height
  final int? height;

  const WebSearchImage({
    required this.url,
    this.thumbnailUrl,
    this.title,
    this.sourceUrl,
    this.sourceName,
    this.width,
    this.height,
  });

  factory WebSearchImage.fromJson(Map<String, dynamic> json) {
    return WebSearchImage(
      url: json['url'] as String? ?? json['image_url'] as String? ?? '',
      thumbnailUrl:
          json['thumbnail_url'] as String? ?? json['thumbnailUrl'] as String?,
      title: json['title'] as String? ?? json['alt'] as String?,
      sourceUrl: json['source_url'] as String? ?? json['sourceUrl'] as String?,
      sourceName:
          json['source_name'] as String? ?? json['sourceName'] as String?,
      width: json['width'] as int?,
      height: json['height'] as int?,
    );
  }

  @override
  String toString() => 'WebSearchImage(url: $url, title: $title)';
}

/// Represents a chunk of streamed content that may include thinking/reasoning
class StreamingChunk {
  /// The main response content
  final String? content;

  /// The reasoning/thinking content (for models that support extended thinking)
  final String? reasoning;

  /// Image URLs from image generation models (base64 data URLs or http URLs)
  final List<String>? imageUrls;

  /// Token usage (typically only present in the final chunk)
  final TokenUsage? usage;

  /// Generation ID from OpenRouter (used to fetch cost data)
  final String? generationId;

  /// Web search citations (from OpenRouter annotations when web search is enabled)
  final List<WebSearchCitation>? citations;

  /// Web search images (from search results when web search returns images)
  final List<WebSearchImage>? searchImages;

  /// Whether web search was used for this response
  final bool webSearchUsed;

  /// Tool calls requested by the model (when finish_reason == "tool_calls")
  final List<Map<String, dynamic>>? toolCalls;

  /// Finish reason from the API ("stop", "tool_calls", etc.)
  final String? finishReason;

  /// Opaque provider reasoning data on the final model chunk.
  final Map<String, Object?>? providerReplay;

  /// Base64-encoded audio data from audio output models
  final String? audioData;

  /// Transcript of the audio output (text version of what was spoken)
  final String? audioTranscript;

  /// Name of a tool call whose arguments just started streaming.
  ///
  /// Lets a caller know a tool call was in flight if the stream then drops
  /// before [toolCalls] arrives complete.
  final String? toolCallStarted;

  const StreamingChunk({
    this.content,
    this.reasoning,
    this.imageUrls,
    this.usage,
    this.generationId,
    this.citations,
    this.searchImages,
    this.webSearchUsed = false,
    this.toolCalls,
    this.finishReason,
    this.providerReplay,
    this.audioData,
    this.audioTranscript,
    this.toolCallStarted,
  });

  /// Whether this chunk has any content
  bool get hasContent =>
      (content?.isNotEmpty ?? false) ||
      (reasoning?.isNotEmpty ?? false) ||
      (imageUrls?.isNotEmpty ?? false) ||
      (audioData?.isNotEmpty ?? false);

  /// Whether this chunk contains reasoning content
  bool get hasReasoning => reasoning?.isNotEmpty ?? false;

  /// Whether this chunk contains images
  bool get hasImages => imageUrls?.isNotEmpty ?? false;

  /// Whether this chunk contains usage data
  bool get hasUsage => usage != null;

  /// Whether this chunk contains a generation ID
  bool get hasGenerationId => generationId != null;

  /// Whether this chunk contains web search citations
  bool get hasCitations => citations?.isNotEmpty ?? false;

  /// Whether this chunk contains web search images
  bool get hasSearchImages => searchImages?.isNotEmpty ?? false;

  /// Whether this chunk contains audio data
  bool get hasAudio => audioData?.isNotEmpty ?? false;

  /// Whether this chunk contains tool calls
  bool get hasToolCalls => toolCalls?.isNotEmpty ?? false;

  /// Whether the stream finished with tool calls to execute
  bool get isToolCallFinish => finishReason == 'tool_calls';

  @override
  String toString() =>
      'StreamingChunk(content: $content, reasoning: $reasoning, images: ${imageUrls?.length ?? 0}, citations: ${citations?.length ?? 0}, searchImages: ${searchImages?.length ?? 0}, usage: $usage, generationId: $generationId, webSearchUsed: $webSearchUsed)';
}
