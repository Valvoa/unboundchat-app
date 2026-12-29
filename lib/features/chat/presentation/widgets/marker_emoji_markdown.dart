// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:gpt_markdown/custom_widgets/markdown_config.dart';
import 'package:gpt_markdown/gpt_markdown.dart';

import 'marker_emoji.dart';

/// Parses the whole prose fragment first, so formatting cannot create a false
/// start-of-line inside a sentence. Code widgets remain opaque to this pass.
class MarkerEmojiMd extends InlineMd {
  @override
  RegExp get exp => RegExp(r'[\s\S]+');

  @override
  InlineSpan span(BuildContext context, String text, GptMarkdownConfig config) {
    final nested = config.copyWith(
      inlineComponents: [
        for (final component
            in config.inlineComponents ?? MarkdownComponent.inlineComponents)
          if (component is! MarkerEmojiMd)
            component is HighlightedText ? _MarkerInlineCodeMd() : component,
      ],
    );
    final parsed = TextSpan(
      children: MarkdownComponent.generate(context, text, nested, false),
    );
    return renderMarkerEmoji(
      context,
      parsed,
      config.style ?? DefaultTextStyle.of(context).style,
    );
  }
}

/// Retains all native spans and link recognizers; only chips are placeholders.
TextSpan renderMarkerEmoji(
  BuildContext context,
  TextSpan root,
  TextStyle style,
) {
  if (!MarkerEmojiScope.allows(context)) return root;
  final plain = root.toPlainText(includeSemanticsLabels: false);
  final matches = markerEmojiMatches(plain);
  if (matches.isEmpty) return root;
  var offset = 0;
  InlineSpan visit(InlineSpan span, TextStyle inherited) {
    if (span is _MarkerCodeSpan) {
      offset += span.toPlainText(includeSemanticsLabels: false).length;
      return span;
    }
    if (span is! TextSpan) {
      offset++;
      return span;
    }
    final effective = inherited.merge(span.style);
    final text = span.text ?? '';
    final start = offset;
    offset += text.length;
    final parts = <InlineSpan>[];
    var consumed = 0;
    for (final match in matches) {
      if (match.start < start ||
          match.end > offset ||
          (span.style?.fontFamily == 'JetBrainsMono' &&
              span.style?.backgroundColor != null)) {
        continue;
      }
      final local = match.start - start;
      if (local > consumed) {
        parts.add(
          TextSpan(
            text: text.substring(consumed, local),
            recognizer: span.recognizer,
          ),
        );
      }
      parts.add(markerEmojiSpan(context, match.emoji, effective));
      consumed = match.end - start;
    }
    final replaced = parts.isNotEmpty;
    if (replaced && consumed < text.length) {
      parts.add(
        TextSpan(text: text.substring(consumed), recognizer: span.recognizer),
      );
    }
    return TextSpan(
      text: replaced ? null : span.text,
      children: [
        ...parts,
        for (final child in span.children ?? const <InlineSpan>[])
          visit(child, effective),
      ],
      style: span.style,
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

  return visit(root, style) as TextSpan;
}

// A parsed code span must remain opaque even when the host renderer draws it
// as text rather than a widget. Its visible text no longer has backticks.
class _MarkerInlineCodeMd extends HighlightedText {
  @override
  InlineSpan span(
    BuildContext context,
    String text,
    GptMarkdownConfig config,
  ) => _MarkerCodeSpan(children: [super.span(context, text, config)]);
}

class _MarkerCodeSpan extends TextSpan {
  const _MarkerCodeSpan({required super.children});
}
