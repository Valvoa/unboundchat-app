// SPDX-License-Identifier: MIT
/// Markdown complexity analyzer for selective rendering optimization.
///
/// Quickly determines if content needs full GptMarkdown parsing or can use
/// a lightweight inline-only renderer for better performance.
library;

import 'markdown_details.dart';
import 'markdown_normalizer.dart';

/// Complexity level for markdown content.
enum MarkdownComplexity {
  /// Simple content with only inline formatting (bold, italic, links, etc.)
  /// Can be rendered with lightweight TextSpan-based renderer (~2-5ms)
  simple,

  /// Complex content with block elements (code blocks, tables, lists, etc.)
  /// Requires full GptMarkdown parser (~50-75ms)
  complex,

  /// Contains disclosures requiring segmented rendering.
  segmented,
}

/// Fast scanner that determines markdown complexity without full parsing.
///
/// Uses pattern matching to detect block-level elements that require
/// full markdown parsing. If only inline elements are present, content
/// can be rendered with a faster lightweight renderer.
class MarkdownComplexityAnalyzer {
  // All state is static — this class is a namespace, not a stateful service.
  // The previous singleton accessor (`static final instance = ...`) just
  // added indirection over what was already a stateless utility.
  MarkdownComplexityAnalyzer._();

  // Pre-compiled patterns for block elements that require full parsing
  static final _codeBlockPattern = RegExp(r'```');
  static final _tablePattern = RegExp(r'\|[\s:-]+\|');
  static final _tableSeparatorPattern = RegExp(
    r'^\s*\|?\s*:?-+:?\s*\|\s*:?-+:?\s*\|?\s*$',
    multiLine: true,
  );
  static final _latexBlockPattern = RegExp(r'\$\$|\\\[|\\\(');
  static final _headingPattern = RegExp(r'^#{1,6}\s', multiLine: true);
  static final _blockquotePattern = RegExp(r'^>\s', multiLine: true);
  static final _imagePattern = RegExp(r'!\[');
  static final _horizontalRulePattern = RegExp(
    r'^(---|\*\*\*|___)\s*$',
    multiLine: true,
  );

  // List patterns - must be at line start with space after marker
  static final _unorderedListPattern = RegExp(
    r'^[\s]*[-*+]\s',
    multiLine: true,
  );
  static final _orderedListPattern = RegExp(r'^[\s]*\d+\.\s', multiLine: true);
  static final _inlineHtmlPattern = RegExp(r'<(?:u|sub|sup|mark)>');

  /// Analyze content and return its complexity level.
  ///
  /// Returns [MarkdownComplexity.simple] for content with only inline
  /// formatting (bold, italic, strikethrough, inline code, links).
  ///
  /// Returns [MarkdownComplexity.complex] for content with block elements
  /// (code blocks, tables, LaTeX, lists, headings, blockquotes, images).
  static MarkdownComplexity analyze(String content) {
    if (content.toLowerCase().contains('<details') &&
        splitMarkdownDetails(content).any((s) => s is MarkdownDetailsSegment)) {
      return MarkdownComplexity.segmented;
    }
    // Empty or very short content is always simple
    if (content.length < 3) return MarkdownComplexity.simple;

    // Check for block elements that require full parsing
    // Order by likelihood for early exit optimization

    // Code blocks are common in AI responses
    if (_codeBlockPattern.hasMatch(content) || hasMarkdownFence(content)) {
      return MarkdownComplexity.complex;
    }

    // Lists are common
    if (_unorderedListPattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }
    if (_orderedListPattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // Tables
    if (_tablePattern.hasMatch(content) ||
        _tableSeparatorPattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // LaTeX math
    if (_latexBlockPattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // Headings
    if (_headingPattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // Blockquotes
    if (_blockquotePattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // Images
    if (_imagePattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    if (_inlineHtmlPattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // Horizontal rules
    if (_horizontalRulePattern.hasMatch(content)) {
      return MarkdownComplexity.complex;
    }

    // No block elements found - can use lightweight renderer
    return MarkdownComplexity.simple;
  }
}
