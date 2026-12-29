// SPDX-License-Identifier: MIT
import 'package:flutter/painting.dart';

import '../../../../core/utils/markdown_normalizer.dart';
import '../../../../core/utils/utf16_sanitizer.dart';

import 'bubbles/processed_markdown_cache.dart';
import 'bubbles/text_bubble_markdown_cleanup.dart';

/// Bounded fallback for sources with authored soft breaks. The common path
/// reuses the transcript warmer and removes only its synthetic layout breaks.
final rawAnswerMarkdownCache = ProcessedMarkdownCache(
  process: prepareRawAnswerMarkdown,
);

/// Normalize Markdown syntax before adding any layout-only break characters.
String prepareRawAnswerMarkdown(String source) {
  final normalized = normalizeMarkdownForRendering(
    Utf16Sanitizer.repair(source),
  );
  final linked = replaceOutsideMarkdownCode(
    prepareSourceMarkdown(normalized),
    RegExp(r'(?<!\]\()(https?://[^\s\[\]<>\)]+)', caseSensitive: false),
    (match) {
      final url = match[1]!.replaceAll(RegExp(r'[.,;:!?]+$'), '');
      return '[$url]($url)';
    },
  );
  return cleanBrokenMarkdownLinks(linked);
}

/// Sanitises visible text without changing the parser's data or link targets.
InlineSpan markdownSpanForLayout(InlineSpan span) {
  if (span is! TextSpan) return span;
  return TextSpan(
    text: span.text == null
        ? null
        : Utf16Sanitizer.prepareForTextLayout(span.text!),
    style: span.style,
    children: span.children?.map(markdownSpanForLayout).toList(),
    recognizer: span.recognizer,
    mouseCursor: span.mouseCursor,
    onEnter: span.onEnter,
    onExit: span.onExit,
    semanticsLabel: span.semanticsLabel,
    semanticsIdentifier: span.semanticsIdentifier,
    locale: span.locale,
    spellOut: span.spellOut,
  );
}
