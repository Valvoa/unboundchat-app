// SPDX-License-Identifier: MIT
/// Provider tools executed inside the model generation, rather than by the
/// device's function-tool loop.
sealed class ModelServerTool {
  const ModelServerTool();

  const factory ModelServerTool.webSearch({
    String engine,
    int? maxResults,
    int? maxTotalResults,
    String? searchContextSize,
    List<String>? allowedDomains,
    List<String>? excludedDomains,
  }) = ModelWebSearch;

  const factory ModelServerTool.webFetch({
    String engine,
    int? maxContentTokens,
  }) = ModelWebFetch;

  Map<String, dynamic> toOpenRouterJson();
}

/// Provider-side web search (`openrouter:web_search`, or the Responses
/// built-in `web_search` for ChatGPT sign-in).
final class ModelWebSearch extends ModelServerTool {
  const ModelWebSearch({
    this.engine = 'auto',
    this.maxResults,
    this.maxTotalResults,
    this.searchContextSize,
    this.allowedDomains,
    this.excludedDomains,
  });

  final String engine;
  final int? maxResults;
  final int? maxTotalResults;
  final String? searchContextSize;
  final List<String>? allowedDomains;
  final List<String>? excludedDomains;

  @override
  Map<String, dynamic> toOpenRouterJson() => {
    'type': 'openrouter:web_search',
    'parameters': {
      'engine': engine,
      if (maxResults != null) 'max_results': maxResults,
      if (maxTotalResults != null) 'max_total_results': maxTotalResults,
      if (searchContextSize != null) 'search_context_size': searchContextSize,
      if (allowedDomains != null) 'allowed_domains': allowedDomains,
      if (excludedDomains != null) 'excluded_domains': excludedDomains,
    },
  };

  /// The Codex Responses endpoint exposes the native search tool only.
  Map<String, dynamic> toResponsesJson() => {
    'type': 'web_search',
    if (searchContextSize != null) 'search_context_size': searchContextSize,
    if (allowedDomains != null) 'filters': {'allowed_domains': allowedDomains},
  };
}

/// Provider-side page fetch (`openrouter:web_fetch`); not offered by the
/// ChatGPT Responses endpoint.
final class ModelWebFetch extends ModelServerTool {
  const ModelWebFetch({this.engine = 'auto', this.maxContentTokens});

  final String engine;
  final int? maxContentTokens;

  @override
  Map<String, dynamic> toOpenRouterJson() => {
    'type': 'openrouter:web_fetch',
    'parameters': {
      'engine': engine,
      if (maxContentTokens != null) 'max_content_tokens': maxContentTokens,
    },
  };
}

/// A source span in the model's answer. Invalid or unknown shapes are ignored.
class ModelCitation {
  const ModelCitation({
    required this.url,
    this.title,
    this.startIndex,
    this.endIndex,
  });

  final String url;
  final String? title;
  final int? startIndex;
  final int? endIndex;

  static ModelCitation? tryParse(Object? raw) {
    if (raw is! Map || raw['type'] != 'url_citation') return null;
    final nested = raw['url_citation'];
    final data = nested is Map ? nested : raw;
    final url = data['url'];
    if (url is! String || url.isEmpty) return null;
    return ModelCitation(
      url: url,
      title: data['title'] is String ? data['title'] as String : null,
      startIndex: data['start_index'] is int
          ? data['start_index'] as int
          : null,
      endIndex: data['end_index'] is int ? data['end_index'] as int : null,
    );
  }
}

/// Search state for a caller that wants to show provider search progress.
class ModelServerToolActivity {
  const ModelServerToolActivity({required this.count, required this.queries});

  final int count;
  final List<String> queries;
}
