// SPDX-License-Identifier: MIT
import 'marker_emoji_markdown.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import '../../../../core/utils/markdown_inline_link.dart';
import '../../../../core/utils/markdown_normalizer.dart';
import '../../../../core/utils/markdown_plain_text.dart';
import '../../../../core/config/app_chroma.dart';

import '../../../../core/config/typography.dart';

/// Callback for link taps.
typedef LinkTapCallback = void Function(String url, String? title);

/// Semantic link ink for the surface that owns this Markdown.
enum MarkdownLinkInk { accent, onPrimaryContainer, inheritedForeground }

/// Fast inline-only markdown renderer using SelectableText.rich + TextSpan.
///
/// Handles only inline formatting for ~10x faster rendering than full markdown:
/// - **bold** and __bold__
/// - *italic* and _italic_
/// - ~~strikethrough~~
/// - `inline code`
/// - [links](url)
///
/// For messages with block elements (code blocks, tables, lists, etc.),
/// use GptMarkdown instead. See [MarkdownComplexityAnalyzer] for routing.
class LightweightMarkdown extends StatelessWidget {
  /// The markdown content to render.
  final String content;

  /// Base text style for the content.
  final TextStyle? style;

  /// Alignment inside the message's own text direction.
  final TextAlign textAlign;

  /// Callback when a link is tapped.
  final LinkTapCallback? onLinkTap;

  /// Optional context menu builder for desktop right-click menus.
  final EditableTextContextMenuBuilder? contextMenuBuilder;

  /// Lets a surrounding transcript own one continuous selection region.
  final bool selectionOwnedByAncestor;

  /// Keeps links readable on the semantic surface behind this text.
  final MarkdownLinkInk linkInk;

  /// Only assistant-owned prose opts into marker chips.
  final bool markerEmoji;

  const LightweightMarkdown({
    super.key,
    required this.content,
    this.style,
    this.textAlign = TextAlign.start,
    this.onLinkTap,
    this.contextMenuBuilder,
    this.selectionOwnedByAncestor = false,
    this.linkInk = MarkdownLinkInk.accent,
    this.markerEmoji = false,
  });

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme.copyWith(
      primary: context.chroma.accentInk,
      outlineVariant: context.chroma.accentBorder,
    );
    final baseStyle =
        style ?? TextStyle(color: context.chroma.textPrimary, fontSize: 14);

    final spans = _parse(content, baseStyle, colorScheme);

    final parsed = TextSpan(children: spans, style: baseStyle);
    final textSpan = markerEmoji
        ? renderMarkerEmoji(context, parsed, baseStyle)
        : parsed;
    if (markerEmoji && textSpan != parsed) {
      final text = Text.rich(textSpan, textAlign: textAlign);
      return selectionOwnedByAncestor ? text : SelectionArea(child: text);
    }
    if (selectionOwnedByAncestor) {
      return Text.rich(textSpan, textAlign: textAlign);
    }

    return SelectableText.rich(
      textSpan,
      textAlign: textAlign,
      // Passing null explicitly disables SelectableText's default toolbar.
      // Always supply the adaptive builder when callers do not customize it.
      contextMenuBuilder: contextMenuBuilder ?? _adaptiveContextMenuBuilder,
    );
  }

  static Widget _adaptiveContextMenuBuilder(
    BuildContext context,
    EditableTextState editableTextState,
  ) {
    return AdaptiveTextSelectionToolbar.editableText(
      editableTextState: editableTextState,
    );
  }

  /// Parse markdown content into TextSpans.
  List<InlineSpan> _parse(
    String text,
    TextStyle baseStyle,
    ColorScheme colorScheme,
  ) {
    final spans = <InlineSpan>[];
    final buffer = StringBuffer();
    final links = MarkdownInlineLinkParser(
      text,
      protectedRanges: [
        for (final range in findMarkdownCodeRanges(text))
          (start: range.start, end: range.end),
      ],
    );

    var i = 0;
    while (i < text.length) {
      // Check for escape sequences
      if (text[i] == '\\' && i + 1 < text.length) {
        final nextChar = text[i + 1];
        if ('*_~`[]()\\'.contains(nextChar)) {
          buffer.write(nextChar);
          i += 2;
          continue;
        }
      }

      // Check for link [text](url)
      if (text[i] == '[') {
        final linkResult = _parseLink(links, i, baseStyle, colorScheme);
        if (linkResult != null) {
          // Flush buffer
          if (buffer.isNotEmpty) {
            spans.add(TextSpan(text: buffer.toString()));
            buffer.clear();
          }
          spans.add(linkResult.span);
          i = linkResult.endIndex;
          continue;
        }
      }

      // Check for inline code `code`
      if (text[i] == '`' && !_isCodeBlock(text, i)) {
        final codeResult = _parseInlineCode(text, i, baseStyle, colorScheme);
        if (codeResult != null) {
          // Flush buffer
          if (buffer.isNotEmpty) {
            spans.add(TextSpan(text: buffer.toString()));
            buffer.clear();
          }
          spans.add(codeResult.span);
          i = codeResult.endIndex;
          continue;
        }
      }

      // Check for bold **text** or __text__
      if ((text[i] == '*' || text[i] == '_') &&
          i + 1 < text.length &&
          text[i + 1] == text[i]) {
        final boldResult = _parseBold(text, i, text[i], baseStyle, colorScheme);
        if (boldResult != null) {
          // Flush buffer
          if (buffer.isNotEmpty) {
            spans.add(TextSpan(text: buffer.toString()));
            buffer.clear();
          }
          spans.add(boldResult.span);
          i = boldResult.endIndex;
          continue;
        }
      }

      // Check for strikethrough ~~text~~
      if (text[i] == '~' && i + 1 < text.length && text[i + 1] == '~') {
        final strikeResult = _parseStrikethrough(text, i, baseStyle);
        if (strikeResult != null) {
          // Flush buffer
          if (buffer.isNotEmpty) {
            spans.add(TextSpan(text: buffer.toString()));
            buffer.clear();
          }
          spans.add(strikeResult.span);
          i = strikeResult.endIndex;
          continue;
        }
      }

      // Check for italic *text* or _text_
      if (text[i] == '*' || text[i] == '_') {
        // Skip underscore in middle of words (snake_case)
        if (text[i] == '_' && _isInWord(text, i)) {
          buffer.write(text[i]);
          i++;
          continue;
        }
        final italicResult = _parseItalic(
          text,
          i,
          text[i],
          baseStyle,
          colorScheme,
        );
        if (italicResult != null) {
          // Flush buffer
          if (buffer.isNotEmpty) {
            spans.add(TextSpan(text: buffer.toString()));
            buffer.clear();
          }
          spans.add(italicResult.span);
          i = italicResult.endIndex;
          continue;
        }
      }

      // Regular character
      buffer.write(text[i]);
      i++;
    }

    // Flush remaining buffer
    if (buffer.isNotEmpty) {
      spans.add(TextSpan(text: buffer.toString()));
    }

    return spans;
  }

  /// Check if we're at a code block (```) rather than inline code
  bool _isCodeBlock(String text, int index) {
    return index + 2 < text.length &&
        text[index + 1] == '`' &&
        text[index + 2] == '`';
  }

  /// Check if underscore is in the middle of a word (for snake_case).
  bool _isInWord(String text, int index) {
    if (index <= 0 || index >= text.length - 1) return false;
    final before = text[index - 1];
    final after = text[index + 1];
    return _isWordChar(before) && _isWordChar(after);
  }

  bool _isWordChar(String char) {
    return RegExp(r'[a-zA-Z0-9]').hasMatch(char);
  }

  /// Parse inline code `code`
  _ParseResult? _parseInlineCode(
    String text,
    int start,
    TextStyle baseStyle,
    ColorScheme colorScheme,
  ) {
    // Find closing backtick
    final closeIndex = text.indexOf('`', start + 1);
    if (closeIndex == -1) return null;

    final code = text.substring(start + 1, closeIndex);
    if (code.isEmpty) return null;

    // Keep code in the paragraph so speech and selection see real text. A
    // tint of the paragraph's own text colour marks the span on any bubble
    // (light, dark or accent) without a widget placeholder.
    final span = TextSpan(
      text: code,
      style: AppTypography.mono.copyWith(
        fontSize: AppTypography.controlValue.fontSize,
        color: baseStyle.color,
        backgroundColor: (baseStyle.color ?? colorScheme.onSurface).withValues(
          alpha: 0.1,
        ),
        letterSpacing: 0,
      ),
    );

    return _ParseResult(span, closeIndex + 1);
  }

  /// Parse bold **text** or __text__
  _ParseResult? _parseBold(
    String text,
    int start,
    String delimiter,
    TextStyle baseStyle,
    ColorScheme colorScheme,
  ) {
    final pattern = '$delimiter$delimiter';
    final closeIndex = text.indexOf(pattern, start + 2);
    if (closeIndex == -1) return null;

    final content = text.substring(start + 2, closeIndex);
    if (content.isEmpty) return null;

    // Recursively parse inner content
    final innerSpans = _parse(content, baseStyle, colorScheme);

    final span = TextSpan(
      children: innerSpans,
      style: const TextStyle(fontWeight: FontWeight.bold),
    );

    return _ParseResult(span, closeIndex + 2);
  }

  /// Parse italic *text* or _text_
  _ParseResult? _parseItalic(
    String text,
    int start,
    String delimiter,
    TextStyle baseStyle,
    ColorScheme colorScheme,
  ) {
    // Find closing delimiter (but not double delimiter for bold)
    var closeIndex = start + 1;
    while (closeIndex < text.length) {
      if (text[closeIndex] == delimiter) {
        // Make sure it's not a bold marker
        if (closeIndex + 1 < text.length && text[closeIndex + 1] == delimiter) {
          closeIndex += 2;
          continue;
        }
        // Check for underscore in middle of word
        if (delimiter == '_' && _isInWord(text, closeIndex)) {
          closeIndex++;
          continue;
        }
        break;
      }
      closeIndex++;
    }

    if (closeIndex >= text.length) return null;

    final content = text.substring(start + 1, closeIndex);
    if (content.isEmpty) return null;

    // Recursively parse inner content
    final innerSpans = _parse(content, baseStyle, colorScheme);

    final span = TextSpan(
      children: innerSpans,
      style: const TextStyle(fontStyle: FontStyle.italic),
    );

    return _ParseResult(span, closeIndex + 1);
  }

  /// Parse strikethrough ~~text~~
  _ParseResult? _parseStrikethrough(
    String text,
    int start,
    TextStyle baseStyle,
  ) {
    final closeIndex = text.indexOf('~~', start + 2);
    if (closeIndex == -1) return null;

    final content = text.substring(start + 2, closeIndex);
    if (content.isEmpty) return null;

    final span = TextSpan(
      text: content,
      style: const TextStyle(decoration: TextDecoration.lineThrough),
    );

    return _ParseResult(span, closeIndex + 2);
  }

  /// Parse link [text](url)
  _ParseResult? _parseLink(
    MarkdownInlineLinkParser links,
    int start,
    TextStyle baseStyle,
    ColorScheme colorScheme,
  ) {
    final link = links.parse(start);
    if (link == null) return null;

    final linkColor = switch (linkInk) {
      MarkdownLinkInk.accent => colorScheme.primary,
      MarkdownLinkInk.onPrimaryContainer => colorScheme.onPrimaryContainer,
      MarkdownLinkInk.inheritedForeground =>
        baseStyle.color ?? colorScheme.onSurface,
    };

    // Read from the source label: the parser's own label is HTML output, so
    // "Tide & Harbour" came back as "Tide &amp; Harbour" (N21b).
    final span = TextSpan(
      text: markdownInlineText(link.rawLabel),
      style: baseStyle.copyWith(
        color: linkColor,
        decoration: TextDecoration.underline,
        decorationColor: linkInk == MarkdownLinkInk.accent
            ? colorScheme.outlineVariant
            : linkColor,
        decorationThickness: 1,
      ),
      recognizer: TapGestureRecognizer()
        ..onTap = () => onLinkTap?.call(link.url, link.title),
    );

    return _ParseResult(span, link.end);
  }
}

/// Result of parsing a markdown element.
class _ParseResult {
  final InlineSpan span;
  final int endIndex;

  _ParseResult(this.span, this.endIndex);
}
