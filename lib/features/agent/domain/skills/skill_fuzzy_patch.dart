// SPDX-License-Identifier: MIT
class SkillPatchResult {
  const SkillPatchResult(
    this.content,
    this.matchCount,
    this.strategy,
    this.error,
  );
  final String content;
  final int matchCount;
  final String? strategy;
  final String? error;
}

class _Span {
  const _Span(this.start, this.end);
  final int start;
  final int end;
}

SkillPatchResult fuzzySkillPatch(
  String content,
  String oldString,
  String newString, {
  bool replaceAll = false,
  int? maxContentLength,
}) {
  if (oldString.isEmpty) {
    return SkillPatchResult(
      content,
      0,
      null,
      'old_string is empty — nothing to match. Set old_string to the exact existing text the replacement should replace (read the file first if unsure). Do not re-send this call unchanged.',
    );
  }
  if (oldString.trim().isEmpty) {
    return SkillPatchResult(
      content,
      0,
      null,
      'old_string is only whitespace — provide non-blank text to match.',
    );
  }
  if (oldString == newString) {
    return SkillPatchResult(
      content,
      0,
      null,
      'No edit was applied because old_string and new_string are identical. Provide the existing text to replace in old_string and the changed replacement text in new_string.',
    );
  }
  final strategies = <(String, List<_Span> Function())>[
    ('exact', () => _exact(content, oldString)),
    ('line_trimmed', () => _lines(content, oldString, (line) => line.trim())),
    ('whitespace_normalized', () => _whitespace(content, oldString)),
    (
      'indentation_flexible',
      () => _lines(content, oldString, (line) => line.trimLeft()),
    ),
    (
      'escape_normalized',
      () => _exact(
        content,
        oldString
            .replaceAll(r'\n', '\n')
            .replaceAll(r'\t', '\t')
            .replaceAll(r'\r', '\r'),
      ),
    ),
    (
      'trimmed_boundary',
      () =>
          _lines(content, oldString, (line) => line.trim(), boundaryOnly: true),
    ),
    ('unicode_normalized', () => _unicode(content, oldString)),
  ];
  for (final (name, findMatches) in strategies) {
    final matches = findMatches();
    if (matches.isEmpty) continue;
    if (matches.length > 1 && !replaceAll) {
      final locations = matches
          .take(5)
          .map((span) {
            final line =
                '\n'.allMatches(content.substring(0, span.start)).length + 1;
            return '  L$line';
          })
          .join('\n');
      return SkillPatchResult(
        content,
        0,
        null,
        'Found ${matches.length} matches for old_string. Provide more context to make it unique, or use replace_all=True. Matches:\n$locations',
      );
    }
    var previousEnd = 0;
    var projectedLength = content.length;
    for (final match in matches) {
      if (match.start < previousEnd) {
        return SkillPatchResult(
          content,
          0,
          null,
          'Found overlapping matches for old_string. Provide more context to select disjoint replacements.',
        );
      }
      projectedLength += newString.length - (match.end - match.start);
      previousEnd = match.end;
    }
    // Refuse amplified output before allocating it; offsets refer to the
    // original string, so each unchanged range is copied only once.
    if (maxContentLength != null && projectedLength > maxContentLength) {
      return SkillPatchResult(
        content,
        0,
        null,
        'Patched content exceeds the skill file size limit.',
      );
    }
    final output = StringBuffer();
    var offset = 0;
    for (final match in matches) {
      output.write(content.substring(offset, match.start));
      output.write(newString);
      offset = match.end;
    }
    output.write(content.substring(offset));
    return SkillPatchResult(output.toString(), matches.length, name, null);
  }
  return SkillPatchResult(
    content,
    0,
    null,
    'Could not find a match for old_string in the file',
  );
}

List<_Span> _exact(String content, String pattern) {
  if (pattern.isEmpty) return [];
  final result = <_Span>[];
  var start = 0;
  while (true) {
    final at = content.indexOf(pattern, start);
    if (at < 0) break;
    result.add(_Span(at, at + pattern.length));
    start = at + pattern.length;
  }
  return result;
}

List<_Span> _lines(
  String content,
  String pattern,
  String Function(String) transform, {
  bool boundaryOnly = false,
}) {
  final lines = content.split('\n');
  final wanted = pattern.split('\n');
  final starts = <int>[];
  var offset = 0;
  for (final line in lines) {
    starts.add(offset);
    offset += line.length + 1;
  }
  final result = <_Span>[];
  for (var i = 0; i + wanted.length <= lines.length; i++) {
    var matches = true;
    for (var j = 0; j < wanted.length; j++) {
      final shouldTrim = !boundaryOnly || j == 0 || j == wanted.length - 1;
      final left = shouldTrim ? transform(lines[i + j]) : lines[i + j];
      final right = shouldTrim ? transform(wanted[j]) : wanted[j];
      if (left != right) {
        matches = false;
        break;
      }
    }
    if (matches) {
      result.add(
        _Span(
          starts[i],
          starts[i + wanted.length - 1] + lines[i + wanted.length - 1].length,
        ),
      );
    }
  }
  return result;
}

List<_Span> _whitespace(String content, String pattern) {
  final runs = RegExp(r'[ \t]+').allMatches(pattern).toList();
  final buffer = StringBuffer();
  var at = 0;
  for (final run in runs) {
    buffer.write(RegExp.escape(pattern.substring(at, run.start)));
    buffer.write(r'[ \t]+');
    at = run.end;
  }
  buffer.write(RegExp.escape(pattern.substring(at)));
  final regex = RegExp(buffer.toString());
  return regex.allMatches(content).map((m) => _Span(m.start, m.end)).toList();
}

List<_Span> _unicode(String content, String pattern) {
  const mapped = {
    '“': '"',
    '”': '"',
    '‘': "'",
    '’': "'",
    '—': '--',
    '–': '-',
    '…': '...',
    '\u00a0': ' ',
  };
  String normalize(String input) {
    var result = input;
    for (final entry in mapped.entries) {
      result = result.replaceAll(entry.key, entry.value);
    }
    return result;
  }

  final normalized = normalize(content);
  final matches = _exact(normalized, normalize(pattern));
  if (matches.isEmpty) return [];
  final mapping = <int>[];
  for (var i = 0; i < content.length; i++) {
    final length = mapped[content[i]]?.length ?? 1;
    for (var j = 0; j < length; j++) {
      mapping.add(i);
    }
  }
  mapping.add(content.length);
  return matches
      .map((span) => _Span(mapping[span.start], mapping[span.end]))
      .toList();
}
