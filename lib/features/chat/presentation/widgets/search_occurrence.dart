// SPDX-License-Identifier: MIT
import '../../domain/repositories/message_repository.dart';

/// A hit in the rendered transcript, ordered by message then text offset.
class SearchOccurrence {
  const SearchOccurrence(this.messageIndex, this.range);

  final int messageIndex;
  final RenderedSearchTextRange range;
}

/// Distinguishes visible-text offsets from older raw Markdown route offsets.
class RenderedSearchTextRange extends SearchTextRange {
  const RenderedSearchTextRange({required super.start, required super.end});

  @override
  RenderedSearchTextRange shift(int delta) =>
      RenderedSearchTextRange(start: start + delta, end: end + delta);
}
