// SPDX-License-Identifier: MIT
/// Kind of one line in a [runtimeLineDiff] result.
enum RuntimeDiffOp {
  /// Present in both versions.
  same,

  /// Only in the new version.
  added,

  /// Only in the old version.
  removed,
}

/// One line of a line diff.
class RuntimeDiffLine {
  /// Creates a diff line.
  const RuntimeDiffLine(this.op, this.text);

  /// Whether the line was kept, added or removed.
  final RuntimeDiffOp op;

  /// The line text without its newline.
  final String text;
}

/// Largest LCS table (old lines × new lines) computed exactly. Skill files are
/// small; anything bigger degrades to "all removed, all added" rather than
/// stalling the UI thread.
const _maxDiffCells = 400 * 400;

/// A line diff of [before] → [after] (longest common subsequence).
///
/// Either side may be null for a created or deleted file.
List<RuntimeDiffLine> runtimeLineDiff(String? before, String? after) {
  final a = _lines(before);
  final b = _lines(after);
  if (a.length * b.length > _maxDiffCells) {
    return [
      for (final line in a) RuntimeDiffLine(RuntimeDiffOp.removed, line),
      for (final line in b) RuntimeDiffLine(RuntimeDiffOp.added, line),
    ];
  }
  // lengths[i][j] = LCS of a[i..] and b[j..].
  final lengths = List.generate(
    a.length + 1,
    (_) => List<int>.filled(b.length + 1, 0),
  );
  for (var i = a.length - 1; i >= 0; i--) {
    for (var j = b.length - 1; j >= 0; j--) {
      lengths[i][j] = a[i] == b[j]
          ? lengths[i + 1][j + 1] + 1
          : (lengths[i + 1][j] >= lengths[i][j + 1]
                ? lengths[i + 1][j]
                : lengths[i][j + 1]);
    }
  }
  final result = <RuntimeDiffLine>[];
  var i = 0;
  var j = 0;
  while (i < a.length && j < b.length) {
    if (a[i] == b[j]) {
      result.add(RuntimeDiffLine(RuntimeDiffOp.same, a[i]));
      i++;
      j++;
    } else if (lengths[i + 1][j] >= lengths[i][j + 1]) {
      result.add(RuntimeDiffLine(RuntimeDiffOp.removed, a[i++]));
    } else {
      result.add(RuntimeDiffLine(RuntimeDiffOp.added, b[j++]));
    }
  }
  while (i < a.length) {
    result.add(RuntimeDiffLine(RuntimeDiffOp.removed, a[i++]));
  }
  while (j < b.length) {
    result.add(RuntimeDiffLine(RuntimeDiffOp.added, b[j++]));
  }
  return result;
}

/// Keeps changed lines plus [context] unchanged lines around each change, so
/// a one-line fix in a long skill does not scroll through the whole file.
/// Collapsed runs become a single `null` entry.
List<RuntimeDiffLine?> runtimeDiffHunks(
  List<RuntimeDiffLine> lines, {
  int context = 2,
}) {
  final keep = List<bool>.filled(lines.length, false);
  for (var index = 0; index < lines.length; index++) {
    if (lines[index].op == RuntimeDiffOp.same) continue;
    final start = index - context < 0 ? 0 : index - context;
    final end = index + context >= lines.length
        ? lines.length - 1
        : index + context;
    for (var k = start; k <= end; k++) {
      keep[k] = true;
    }
  }
  final result = <RuntimeDiffLine?>[];
  var skipping = false;
  for (var index = 0; index < lines.length; index++) {
    if (keep[index]) {
      result.add(lines[index]);
      skipping = false;
    } else if (!skipping) {
      result.add(null);
      skipping = true;
    }
  }
  return result;
}

List<String> _lines(String? value) {
  if (value == null || value.isEmpty) return const [];
  final normalized = value.replaceAll('\r\n', '\n');
  final lines = normalized.split('\n');
  if (lines.isNotEmpty && lines.last.isEmpty) lines.removeLast();
  return lines;
}
