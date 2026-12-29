// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../core/utils/markdown_inline_link.dart';

/// Open Rail inline code and list markers for the full Markdown renderer.
class MarkdownBlockBuilders {
  const MarkdownBlockBuilders._();

  static Widget inlineCode(BuildContext context, String text, TextStyle style) {
    return MediaQuery.withNoTextScaling(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
        decoration: BoxDecoration(
          color: context.chroma.surface,
          border: Border.all(color: context.chroma.borderSubtle),
          borderRadius: BorderRadius.circular(AppRadius.badge),
        ),
        child: Text(
          Utf16Sanitizer.prepareForTextLayout(text),
          style: AppTypography.mono.copyWith(
            fontSize: 12.5,
            height: 1.2,
            letterSpacing: 0,
            fontWeight: FontWeight.w400,
            color: context.chroma.textPrimary,
          ),
        ),
      ),
    );
  }
}

InlineSpan markdownLinkWithInk(InlineSpan span, Color color, [Color? border]) {
  if (span is! TextSpan) return span;
  return TextSpan(
    text: span.text == null
        ? null
        : Utf16Sanitizer.prepareForTextLayout(span.text!),
    children: span.children
        ?.map((child) => markdownLinkWithInk(child, color, border))
        .toList(growable: false),
    style: (span.style ?? const TextStyle()).copyWith(
      color: color,
      decoration: TextDecoration.underline,
      decorationColor: border ?? color,
      decorationThickness: 1,
    ),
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

/// Code inside a link label remains part of that native, selectable link.
/// Standalone inline code needs the full renderer's bordered chip.
bool hasAnswerInlineCode(String source) {
  final links = MarkdownInlineLinkParser(source);
  for (var i = 0; i < source.length; i++) {
    if (source[i] == '[') {
      final link = links.parse(i);
      if (link != null) {
        i = link.end - 1;
        continue;
      }
    }
    if (source[i] == '`') return true;
  }
  return false;
}
