// SPDX-License-Identifier: MIT
import 'ui_blocks/ui_message_segments.dart';

/// Removes image payloads while preserving prose and citation destinations.
String getCleanTextContent(String content) {
  return content
      .replaceAll(RegExp(r'!\[.*?\]\([^\)]+\)'), '')
      .replaceAll(RegExp(r'data:image/[a-zA-Z]+;base64,[A-Za-z0-9+/=]+'), '')
      .trim();
}

/// Extracts the image URL from a generated image response.
String? extractImageUrl(String content) {
  // Visual payload strings are plain text, including apparent image URLs.
  // Mixed answers let TextBubble render images only in Markdown segments.
  if (splitUiSegments(content).any((part) => part is! UiMarkdownSegment)) {
    return null;
  }
  // Check for markdown image syntax with base64 data URL: ![alt](data:image/...)
  final base64MarkdownRegex = RegExp(r'!\[.*?\]\((data:image/[^\s\)]+)\)');
  final base64MarkdownMatch = base64MarkdownRegex.firstMatch(content);
  if (base64MarkdownMatch != null) {
    return base64MarkdownMatch.group(1);
  }

  // Check for markdown image syntax: ![alt](url)
  final markdownRegex = RegExp(r'!\[.*?\]\((https?://[^\s\)]+)\)');
  final markdownMatch = markdownRegex.firstMatch(content);
  if (markdownMatch != null) {
    return markdownMatch.group(1);
  }

  // Check for base64 data URL directly in content
  final base64Regex = RegExp(r'(data:image/[a-zA-Z]+;base64,[A-Za-z0-9+/=]+)');
  final base64Match = base64Regex.firstMatch(content);
  if (base64Match != null) {
    return base64Match.group(1);
  }

  // Check for plain URL to an image with extension
  final urlWithExtRegex = RegExp(
    r'(https?://[^\s\]\)]+\.(png|jpg|jpeg|webp|gif))',
    caseSensitive: false,
  );
  final urlWithExtMatch = urlWithExtRegex.firstMatch(content);
  if (urlWithExtMatch != null) {
    return urlWithExtMatch.group(1);
  }

  // Check for image hosting/CDN URLs (common patterns for generated images)
  final cdnPatterns = [
    r'(https?://[^\s\]\)]*(?:replicate\.delivery|oaidalleapiprodscus|cdn\.openai\.com|images\.openai\.com)[^\s\]\)]*)',
    r'(https?://[^\s\]\)]*(?:flux|stable-diffusion|diffusion|generated)[^\s\]\)]*)',
    r'(https?://[^\s\]\)]*(?:/images?/|/img/|/generation/)[^\s\]\)]*)',
  ];

  for (final pattern in cdnPatterns) {
    final cdnRegex = RegExp(pattern, caseSensitive: false);
    final cdnMatch = cdnRegex.firstMatch(content);
    if (cdnMatch != null) {
      return cdnMatch.group(1);
    }
  }

  // Last resort: check if content is mostly just a URL (for models that return only the URL)
  final trimmed = content.trim();
  if (trimmed.startsWith('http') &&
      !trimmed.contains(' ') &&
      trimmed.length < 500) {
    return trimmed;
  }

  return null;
}
