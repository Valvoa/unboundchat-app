// SPDX-License-Identifier: MIT
/// Settings for web search functionality that persist across sessions.
/// Supports native search (OpenAI, Anthropic, Perplexity, xAI) and Exa fallback.
class WebSearchSettings {
  // Core settings
  final int maxResults; // 1-10, for Exa search (default: 5)
  final String searchContextSize; // 'low', 'medium', 'high' for native search

  // Display settings
  final bool showSearchImages; // Display images from search results
  final bool showCitations; // Show Sources section (default: false)

  // Engine preference (null = auto-select based on model)
  final String? engineOverride; // null, 'native', 'exa'

  // Search quality optimization
  final bool localizeSearchQueries; // Preprocess queries for local language

  // Default values
  static const int defaultMaxResults = 5;
  static const String defaultSearchContextSize = 'medium';
  static const bool defaultShowSearchImages = true;
  static const bool defaultShowCitations = false;
  static const String? defaultEngineOverride = null;
  static const bool defaultLocalizeSearchQueries = true;

  /// Default system prompt injected when web search is enabled.
  /// Guides the AI on image formatting, citation style, and response quality.
  static const String defaultWebSearchSystemPrompt = '''
When including images in your response:
- Use markdown image syntax: ![description](url)
- Only use image URLs that actually appear in search results - never generate or guess URLs
- Ensure image URLs are complete, starting with https://
- Supported formats: PNG, JPG, JPEG, WebP, GIF
- For base64 images: ![description](data:image/png;base64,...)
- If no suitable images are found, say so rather than providing broken links

When citing sources:
- Use markdown links: [Source Title](url)
- Include relevant source URLs inline where appropriate
- When dates matter, prefer recent information from search results

For high-quality responses:
- Synthesize information from multiple sources when available
- If sources conflict, acknowledge the disagreement
- Clearly distinguish between facts from search results and your own knowledge''';

  const WebSearchSettings({
    this.maxResults = defaultMaxResults,
    this.searchContextSize = defaultSearchContextSize,
    this.showSearchImages = defaultShowSearchImages,
    this.showCitations = defaultShowCitations,
    this.engineOverride = defaultEngineOverride,
    this.localizeSearchQueries = defaultLocalizeSearchQueries,
  });

  /// Check if any advanced settings are enabled (non-default values)
  bool get hasAdvancedSettings =>
      showCitations != defaultShowCitations ||
      engineOverride != defaultEngineOverride ||
      localizeSearchQueries != defaultLocalizeSearchQueries;

  /// Check if settings differ from defaults
  bool get isDefault =>
      maxResults == defaultMaxResults &&
      searchContextSize == defaultSearchContextSize &&
      showSearchImages == defaultShowSearchImages &&
      showCitations == defaultShowCitations &&
      engineOverride == defaultEngineOverride &&
      localizeSearchQueries == defaultLocalizeSearchQueries;

  WebSearchSettings copyWith({
    int? maxResults,
    String? searchContextSize,
    bool? showSearchImages,
    bool? showCitations,
    String? engineOverride,
    bool clearEngineOverride = false,
    bool? localizeSearchQueries,
  }) {
    return WebSearchSettings(
      maxResults: maxResults ?? this.maxResults,
      searchContextSize: searchContextSize ?? this.searchContextSize,
      showSearchImages: showSearchImages ?? this.showSearchImages,
      showCitations: showCitations ?? this.showCitations,
      engineOverride: clearEngineOverride
          ? null
          : (engineOverride ?? this.engineOverride),
      localizeSearchQueries:
          localizeSearchQueries ?? this.localizeSearchQueries,
    );
  }

  Map<String, dynamic> toJson() => {
    'maxResults': maxResults,
    'searchContextSize': searchContextSize,
    'showSearchImages': showSearchImages,
    'showCitations': showCitations,
    if (engineOverride != null) 'engineOverride': engineOverride,
    'localizeSearchQueries': localizeSearchQueries,
  };

  factory WebSearchSettings.fromJson(Map<String, dynamic> json) =>
      WebSearchSettings(
        maxResults: json['maxResults'] as int? ?? defaultMaxResults,
        searchContextSize:
            json['searchContextSize'] as String? ?? defaultSearchContextSize,
        showSearchImages:
            json['showSearchImages'] as bool? ?? defaultShowSearchImages,
        showCitations: json['showCitations'] as bool? ?? defaultShowCitations,
        engineOverride: json['engineOverride'] as String?,
        localizeSearchQueries:
            json['localizeSearchQueries'] as bool? ??
            defaultLocalizeSearchQueries,
      );

  static WebSearchSettings defaults() => const WebSearchSettings();

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is WebSearchSettings &&
          runtimeType == other.runtimeType &&
          maxResults == other.maxResults &&
          searchContextSize == other.searchContextSize &&
          showSearchImages == other.showSearchImages &&
          showCitations == other.showCitations &&
          engineOverride == other.engineOverride &&
          localizeSearchQueries == other.localizeSearchQueries;

  @override
  int get hashCode => Object.hash(
    maxResults,
    searchContextSize,
    showSearchImages,
    showCitations,
    engineOverride,
    localizeSearchQueries,
  );

  @override
  String toString() =>
      'WebSearchSettings('
      'maxResults: $maxResults, '
      'searchContextSize: $searchContextSize, '
      'showSearchImages: $showSearchImages, '
      'showCitations: $showCitations, '
      'engineOverride: $engineOverride, '
      'localizeSearchQueries: $localizeSearchQueries)';
}
