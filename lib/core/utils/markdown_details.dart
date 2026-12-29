// SPDX-License-Identifier: MIT
import 'markdown_normalizer.dart';

/// A source-preserving piece of a Markdown message.
sealed class MarkdownSegment {
  const MarkdownSegment();
}

/// Markdown rendered with the usual inline/block routing.
class MarkdownTextSegment extends MarkdownSegment {
  const MarkdownTextSegment(this.text);
  final String text;
}

/// One disclosure. An empty summary is localized by the caller.
class MarkdownDetailsSegment extends MarkdownSegment {
  const MarkdownDetailsSegment({
    required this.summary,
    required this.body,
    required this.initiallyOpen,
    required this.isClosed,
  });
  final String summary;
  final String body;
  final bool initiallyOpen;
  final bool isClosed;
}

final _detailsTag = RegExp(
  r'<details(?=\s|>)([^>]*)>|</details\s*>',
  caseSensitive: false,
);
final _summary = RegExp(
  r'<summary\s*>(.*?)</summary\s*>',
  caseSensitive: false,
  dotAll: true,
);
final _orphan = RegExp(r'</?summary\s*>|</details\s*>', caseSensitive: false);
final _html = RegExp(r'<[^>]+>');
final _attribute = RegExp(
  r'''([^\s=]+)(?:\s*=\s*(?:"[^"]*"|'[^']*'|[^\s]+))?''',
);

/// Splits one nesting level in linear time. Call on bodies through depth three.
/// Code is masked with equal-length spaces so source offsets remain exact.
List<MarkdownSegment> splitMarkdownDetails(String source, {int depth = 0}) {
  if (depth >= 3 || !source.contains('<')) {
    return [MarkdownTextSegment(source)];
  }
  final mask = StringBuffer();
  var cursor = 0;
  for (final range in findMarkdownCodeRanges(source)) {
    mask.write(source.substring(cursor, range.start));
    mask.write(' ' * (range.end - range.start));
    cursor = range.end;
  }
  mask.write(source.substring(cursor));
  final masked = mask.toString();
  final result = <MarkdownSegment>[];
  var plainStart = 0;
  var bodyStart = 0;
  var level = 0;
  var open = false;

  void plain(int end) {
    if (end <= plainStart) return;
    final text = replaceOutsideMarkdownCode(
      source.substring(plainStart, end),
      _orphan,
      (_) => '',
    );
    if (text.isNotEmpty) result.add(MarkdownTextSegment(text));
  }

  void details(int end, bool closed) {
    final raw = source.substring(bodyStart, end);
    final visible = masked.substring(bodyStart, end);
    // Only a leading summary belongs to this block, never a child's summary.
    final match = _summary.matchAsPrefix(
      visible,
      raw.length - raw.trimLeft().length,
    );
    var summary = '';
    var body = raw;
    if (match != null) {
      summary = replaceOutsideMarkdownCode(
        raw
            .substring(match.start, match.end)
            .replaceFirst(RegExp(r'^<summary\s*>', caseSensitive: false), '')
            .replaceFirst(RegExp(r'</summary\s*>$', caseSensitive: false), ''),
        _html,
        (_) => '',
      ).trim();
      body = raw.substring(match.end);
    }
    result.add(
      MarkdownDetailsSegment(
        summary: summary,
        body: body.trim(),
        initiallyOpen: open || !closed,
        isClosed: closed,
      ),
    );
  }

  // Visit every tag in source order, including siblings and nested tags on
  // the same line. The equal-length code mask keeps these offsets trustworthy.
  for (final tag in _detailsTag.allMatches(masked)) {
    final attributes = tag.group(1);
    if (attributes != null) {
      if (level == 0) {
        plain(tag.start);
        bodyStart = tag.end;
        open = _attribute
            .allMatches(attributes)
            .any((a) => a.group(1)!.toLowerCase() == 'open');
      }
      level++;
    } else if (level > 0) {
      level--;
      if (level == 0) {
        details(tag.start, true);
        plainStart = tag.end;
      }
    }
  }
  if (level > 0) {
    details(source.length, false);
  } else {
    plain(source.length);
  }
  return result;
}

/// Removes disclosure markup for whole-message copy, preserving code samples.
String markdownDetailsCopyText(
  String source, {
  required String defaultSummary,
}) {
  String flatten(String content, int depth) {
    if (depth >= 3) {
      return replaceOutsideMarkdownCode(
        content,
        RegExp(r'</?(?:details|summary)(?=\s|>)[^>]*>', caseSensitive: false),
        (_) => '',
      );
    }
    return splitMarkdownDetails(content, depth: depth).map((segment) {
      return switch (segment) {
        MarkdownTextSegment(:final text) => text,
        MarkdownDetailsSegment(:final summary, :final body) =>
          '${summary.isEmpty ? defaultSummary : summary}\n'
              '${flatten(body, depth + 1)}',
      };
    }).join();
  }

  return flatten(source, 0);
}
