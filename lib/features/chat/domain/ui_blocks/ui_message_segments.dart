// SPDX-License-Identifier: MIT
import 'ui_block_base.dart';
import 'ui_block_parser.dart';
import 'ui_block_registry.g.dart';

/// One ordered part of an assistant message, independent of presentation.
sealed class UiMessageSegment {
  const UiMessageSegment();
}

/// Original Markdown, including its original line endings and blank lines.
final class UiMarkdownSegment extends UiMessageSegment {
  const UiMarkdownSegment(this.markdown);
  final String markdown;
}

/// A closed fence and its complete, unmodified JSON source.
final class UiBlockSegment extends UiMessageSegment {
  const UiBlockSegment(this.block, this.source, {this.fenceLanguage = 'ui'});
  final UiBlock block;
  final String source;
  final String fenceLanguage;

  /// A fence alias supplies only an absent JSON type; source stays verbatim.
  String? get impliedType =>
      fenceLanguage.toLowerCase() == 'ui' ? null : fenceLanguage.toLowerCase();
}

/// An unfinished visual fence at the streaming tail.
final class UiPendingBlockSegment extends UiMessageSegment {
  const UiPendingBlockSegment();
}

/// A terminal unfinished visual, retained verbatim for display and Copy.
final class UiIncompleteBlockSegment extends UiMessageSegment {
  const UiIncompleteBlockSegment(this.source);
  final String source;
}

final _aliases = {for (final entry in uiBlockDefinitions) entry.type};
final _candidate = RegExp(
  r'^ {0,3}(?:`{3,}|~{3,})[^\S\r\n]*(?:ui|' +
      _aliases.map(RegExp.escape).join('|') +
      r')[^\S\r\n]*\r?$',
  multiLine: true,
  caseSensitive: false,
);
final _opening = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
final _closing = RegExp(r'^ {0,3}(`{3,}|~{3,})[ \t]*$');

/// A cheap conservative check. False proves there are no visual fences;
/// true can also describe a quoted example, so parsing remains authoritative.
bool mayContainUiBlocks(String text) => _candidate.hasMatch(text);

/// Scans fences once; ordinary code fences shield any nested `ui` examples.
/// Only an active stream may hide its unfinished visual behind a placeholder.
List<UiMessageSegment> splitUiSegments(
  String text, {
  bool isStreaming = false,
}) {
  if ((!text.contains('```') && !text.contains('~~~')) ||
      !mayContainUiBlocks(text)) {
    return [UiMarkdownSegment(text)];
  }
  final result = <UiMessageSegment>[];
  String? fence;
  var fenceLength = 0;
  int? uiStart;
  String? alias;
  var fenceLanguage = 'ui';
  var sourceStart = 0;
  var markdownStart = 0;
  var offset = 0;
  while (offset < text.length) {
    final newline = text.indexOf('\n', offset);
    final end = newline < 0 ? text.length : newline;
    final lineEnd = end > offset && text[end - 1] == '\r' ? end - 1 : end;
    final line = text.substring(offset, lineEnd);
    if (fence == null) {
      final opening = _opening.firstMatch(line);
      if (opening != null) {
        fence = opening[1]![0];
        fenceLength = opening[1]!.length;
        final language = opening[2]!.trim();
        final type = language.toLowerCase();
        if (type == 'ui' || _aliases.contains(type)) {
          uiStart = offset;
          sourceStart = newline < 0 ? end : end + 1;
          alias = type == 'ui' ? null : type;
          // Preserve the old ui label, but retain an alias's original spelling.
          fenceLanguage = alias == null ? 'ui' : language;
        }
      }
    } else {
      final closing = _closing.firstMatch(line);
      if (closing != null &&
          closing[1]![0] == fence &&
          closing[1]!.length >= fenceLength) {
        if (uiStart != null) {
          final source = text.substring(sourceStart, offset);
          if (alias == null || source.trimLeft().startsWith('{')) {
            if (uiStart > markdownStart) {
              result.add(
                UiMarkdownSegment(text.substring(markdownStart, uiStart)),
              );
            }
            result.add(
              UiBlockSegment(
                parseUiBlock(source, impliedType: alias),
                source,
                fenceLanguage: fenceLanguage,
              ),
            );
            // The closing line's newline belongs to the following Markdown.
            markdownStart = lineEnd;
          }
        }
        fence = null;
        uiStart = null;
        alias = null;
      }
    }
    offset = newline < 0 ? text.length : end + 1;
  }
  final tail = uiStart != null && alias != null
      ? text.substring(sourceStart).trimLeft()
      : '';
  if (uiStart != null &&
      (alias == null || tail.isEmpty || tail.startsWith('{'))) {
    if (uiStart > markdownStart) {
      result.add(UiMarkdownSegment(text.substring(markdownStart, uiStart)));
    }
    result.add(
      isStreaming
          ? const UiPendingBlockSegment()
          : UiIncompleteBlockSegment(text.substring(uiStart)),
    );
  } else if (markdownStart < text.length || result.isEmpty) {
    result.add(UiMarkdownSegment(text.substring(markdownStart)));
  }
  return result;
}
