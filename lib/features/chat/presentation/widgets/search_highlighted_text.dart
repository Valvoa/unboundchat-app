// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../domain/repositories/message_repository.dart';

/// Renders text with precomputed search match ranges.
class SearchHighlightedText extends StatelessWidget {
  final String text;
  final List<SearchTextRange> ranges;
  final TextStyle baseStyle;
  final int maxLines;

  const SearchHighlightedText({
    super.key,
    required this.text,
    required this.ranges,
    required this.baseStyle,
    required this.maxLines,
  });

  @override
  Widget build(BuildContext context) {
    final cleanRanges = SearchTextRange.sanitizeForText(text, ranges);
    if (cleanRanges.isEmpty) {
      return Text(
        text,
        maxLines: maxLines,
        overflow: TextOverflow.ellipsis,
        style: baseStyle,
      );
    }

    final spans = <TextSpan>[];
    var cursor = 0;
    for (final range in cleanRanges) {
      if (range.start > cursor) {
        spans.add(TextSpan(text: text.substring(cursor, range.start)));
      }
      spans.add(
        TextSpan(
          text: text.substring(range.start, range.end),
          style: baseStyle.copyWith(
            color: context.chroma.accentInk,
            backgroundColor: context.chroma.accentContainerStrong,
            fontWeight: FontWeight.w600,
            decoration: TextDecoration.underline,
            decorationColor: context.chroma.accent,
            decorationThickness: 1,
          ),
        ),
      );
      cursor = range.end;
    }

    if (cursor < text.length) {
      spans.add(TextSpan(text: text.substring(cursor)));
    }

    return RichText(
      maxLines: maxLines,
      overflow: TextOverflow.ellipsis,
      text: TextSpan(style: baseStyle, children: spans),
    );
  }
}
