// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_line_diff.dart';

void main() {
  String render(List<RuntimeDiffLine?> lines) => lines
      .map(
        (line) => line == null
            ? '…'
            : '${switch (line.op) {
                RuntimeDiffOp.same => ' ',
                RuntimeDiffOp.added => '+',
                RuntimeDiffOp.removed => '-',
              }}${line.text}',
      )
      .join('\n');

  test('diffs a one-line skill fix', () {
    final lines = runtimeLineDiff(
      '# web-research\nUse three sources.\nCite them.\n',
      '# web-research\nUse five sources.\nCite them.\n',
    );
    expect(
      render(lines),
      ' # web-research\n-Use three sources.\n+Use five sources.\n Cite them.',
    );
  });

  test('a new memory is all additions, a removal all deletions', () {
    expect(render(runtimeLineDiff(null, 'likes tea')), '+likes tea');
    expect(render(runtimeLineDiff('likes tea', null)), '-likes tea');
    expect(runtimeLineDiff(null, null), isEmpty);
  });

  test('normalizes CRLF so line endings are not a change', () {
    expect(
      runtimeLineDiff(
        'a\r\nb',
        'a\nb',
      ).every((line) => line.op == RuntimeDiffOp.same),
      isTrue,
    );
  });

  test('hunks collapse long unchanged runs', () {
    final before = [for (var i = 0; i < 20; i++) 'line $i'].join('\n');
    final after = before.replaceFirst('line 10', 'line ten');
    final hunks = runtimeDiffHunks(runtimeLineDiff(before, after));
    expect(
      render(hunks),
      '…\n line 8\n line 9\n-line 10\n+line ten\n line 11\n line 12\n…',
    );
  });

  test('oversized inputs degrade instead of stalling', () {
    final big = [for (var i = 0; i < 500; i++) 'x$i'].join('\n');
    final lines = runtimeLineDiff(big, '$big\ny');
    expect(lines.where((l) => l.op == RuntimeDiffOp.removed), hasLength(500));
    expect(lines.where((l) => l.op == RuntimeDiffOp.added), hasLength(501));
  });
}
