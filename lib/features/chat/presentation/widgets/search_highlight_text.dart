// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/utils/markdown_plain_text.dart';
import '../../domain/repositories/message_repository.dart';
import 'search_display_text.dart';

/// Only the mounted current hit owns geometry. Other rows need no text layout.
class SearchHighlightKey {
  static GlobalKey? currentKey;
  static SearchTextRange? _range;
  static int? _messageId;

  static void register(GlobalKey key, SearchTextRange? range, int? messageId) {
    currentKey = key;
    _range = range;
    _messageId = messageId;
  }

  static void clear([GlobalKey? key]) {
    if (key == null || identical(currentKey, key)) {
      currentKey = null;
      _range = null;
      _messageId = null;
    }
  }

  /// The first matched line in screen coordinates, after the lazy row mounts.
  static Rect? rectForMessage(int? messageId) {
    if (messageId == null || messageId != _messageId) return null;
    final range = _range;
    final root = currentKey?.currentContext?.findRenderObject();
    RenderParagraph? paragraph;
    void visit(RenderObject object) {
      if (object is RenderParagraph) {
        paragraph ??= object;
      } else {
        object.visitChildren(visit);
      }
    }

    if (root != null) visit(root);
    final render = paragraph;
    if (render == null || !render.hasSize || range == null) {
      return null;
    }
    final boxes = render.getBoxesForSelection(
      TextSelection(baseOffset: range.start, extentOffset: range.end),
    );
    if (boxes.isEmpty) return null;
    final box = boxes.first;
    return render.localToGlobal(Offset(box.left, box.top)) &
        Size(box.right - box.left, box.bottom - box.top);
  }
}

/// Search marks are text backgrounds, so a hit cannot add space to a word.
class SearchHighlightText extends StatefulWidget {
  const SearchHighlightText({
    super.key,
    required this.text,
    required this.query,
    required this.textColor,
    this.highlightRange,
    this.registerHighlightKey = false,
    this.messageId,
    this.textKey,
    this.display,
    this.linkColor,
  });

  final String text;
  final String query;
  final Color textColor;
  final SearchTextRange? highlightRange;
  final bool registerHighlightKey;
  final int? messageId;
  final Key? textKey;
  final SearchDisplayText? display;
  final Color? linkColor;

  @override
  State<SearchHighlightText> createState() => _SearchHighlightTextState();
}

class _SearchHighlightTextState extends State<SearchHighlightText> {
  final _paragraphKey = GlobalKey();

  @override
  void dispose() {
    SearchHighlightKey.clear(_paragraphKey);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final ranges = SearchTextRange.literalMatches(
      widget.text,
      widget.query,
    ).toList();
    final exact = widget.highlightRange?.isValidFor(widget.text) == true
        ? widget.highlightRange
        : null;
    if (exact != null && exact.isValidFor(widget.text)) {
      ranges.removeWhere(
        (hit) => hit.start < exact.end && hit.end > exact.start,
      );
      ranges.add(exact);
      ranges.sort((a, b) => a.start.compareTo(b.start));
    }
    final current = widget.registerHighlightKey && ranges.isNotEmpty
        ? exact ?? ranges.first
        : null;
    if (widget.registerHighlightKey) {
      SearchHighlightKey.register(_paragraphKey, current, widget.messageId);
    } else {
      SearchHighlightKey.clear(_paragraphKey);
    }
    final spans = <InlineSpan>[];
    var cursor = 0;
    for (final range in ranges) {
      spans.addAll(_spans(context, cursor, range.start));
      spans.addAll(
        _spans(
          context,
          range.start,
          range.end,
          current: range.start == current?.start && range.end == current?.end,
          highlighted: true,
        ),
      );
      cursor = range.end;
    }
    spans.addAll(_spans(context, cursor, widget.text.length));
    return KeyedSubtree(
      key: _paragraphKey,
      child: Text.rich(
        key: widget.textKey,
        TextSpan(
          style: TextStyle(color: widget.textColor),
          children: spans,
        ),
      ),
    );
  }

  Iterable<TextSpan> _spans(
    BuildContext context,
    int start,
    int end, {
    bool highlighted = false,
    bool current = false,
  }) sync* {
    if (start >= end) return;
    final chroma = context.chroma;
    final runs =
        widget.display?.slice(start, end) ??
        [
          MarkdownTextRun(
            widget.text.substring(start, end),
            MarkdownTextFormat.plain,
          ),
        ];
    for (final run in runs) {
      var style = searchRunStyle(
        run.format,
        linkColor: widget.linkColor ?? chroma.accentInk,
        codeTint: widget.textColor.withValues(alpha: 0.1),
        highlighted: highlighted,
      );
      if (highlighted) {
        style = (style ?? const TextStyle()).copyWith(
          color: current ? chroma.onAccent : chroma.textPrimary,
          backgroundColor: current ? chroma.accent : chroma.accentContainer,
        );
      }
      yield TextSpan(text: run.text, style: style);
    }
  }
}
