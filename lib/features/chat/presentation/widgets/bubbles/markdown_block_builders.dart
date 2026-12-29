// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';

/// Open Rail inline code and list markers for the full Markdown renderer.
class MarkdownBlockBuilders {
  const MarkdownBlockBuilders._();

  static Widget inlineCode(BuildContext context, String text, TextStyle style) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        border: Border.all(color: context.chroma.borderSubtle),
        borderRadius: BorderRadius.circular(AppRadius.badge),
      ),
      child: Text(
        text,
        style: AppTypography.mono.copyWith(
          fontSize: 13,
          color: context.chroma.textPrimary,
        ),
      ),
    );
  }

  static Widget unordered(BuildContext context, Widget child, Object config) =>
      _listRow(context, '▪', child);

  static Widget ordered(
    BuildContext context,
    String number,
    Widget child,
    Object config,
  ) => _listRow(context, '$number.', child);

  static Widget _listRow(BuildContext context, String marker, Widget child) {
    return Padding(
      padding: const EdgeInsetsDirectional.only(bottom: 8),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 22,
            child: Text(
              marker,
              style: AppTypography.chatBody.copyWith(
                color: context.chroma.accentInk,
              ),
            ),
          ),
          Expanded(child: child),
        ],
      ),
    );
  }
}

InlineSpan markdownLinkWithInk(InlineSpan span, Color color) {
  if (span is! TextSpan) return span;
  return TextSpan(
    text: span.text,
    children: span.children
        ?.map((child) => markdownLinkWithInk(child, color))
        .toList(growable: false),
    style: (span.style ?? const TextStyle()).copyWith(
      color: color,
      decoration: TextDecoration.underline,
      decorationColor: color,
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
