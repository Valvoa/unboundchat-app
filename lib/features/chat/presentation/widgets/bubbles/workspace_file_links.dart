// SPDX-License-Identifier: MIT
part of 'generated_workspace_image.dart';

final _bareWorkspaceFile = RegExp(
  r'''(?<![\w:/\\])/(?:chat|project|home)/[^\s<>()\[\]`"'*]+''',
);

String _workspaceFileLink(String label) {
  final path = WorkspacePath.tryParse(label);
  if (path == null || path.relative.isEmpty) return label;
  final destination = Uri(
    path: path.display,
  ).toString().replaceAll('(', '%28').replaceAll(')', '%29');
  final escaped = label.replaceAll('[', r'\[').replaceAll(']', r'\]');
  return '[$escaped]($destination)';
}

/// A path named on its own is a file reference. Commands and fenced examples
/// stay code, and existing links keep their original labels and destinations.
String linkWorkspaceFileReferences(String source) {
  if (!source.contains('/chat/') &&
      !source.contains('/project/') &&
      !source.contains('/home/')) {
    return source;
  }
  final code = findMarkdownCodeRanges(source);
  final parser = MarkdownInlineLinkParser(
    source,
    protectedRanges: [
      for (final range in code) (start: range.start, end: range.end),
    ],
  );
  final links = <({int start, int end})>[];
  for (var index = 0; index < source.length; index++) {
    final link = parser.parse(index);
    if (link == null) continue;
    links.add((start: index, end: link.end));
    index = link.end - 1;
  }
  final protected =
      <({int start, int end, bool code})>[
        for (final range in code)
          (start: range.start, end: range.end, code: true),
        for (final link in links)
          (start: link.start, end: link.end, code: false),
      ]..sort(
        (a, b) => a.start != b.start
            ? a.start.compareTo(b.start)
            : b.end.compareTo(a.end),
      );
  String prose(String text) => text.replaceAllMapped(_bareWorkspaceFile, (m) {
    final raw = m[0]!;
    final label = raw.replaceFirst(RegExp(r'[.,;:!?]+$'), '');
    return '${_workspaceFileLink(label)}${raw.substring(label.length)}';
  });
  final result = StringBuffer();
  var cursor = 0;
  for (final range in protected) {
    if (range.start < cursor) continue;
    result.write(prose(source.substring(cursor, range.start)));
    final original = source.substring(range.start, range.end);
    final standalone = RegExp(r'^(`+)(/[^`\n]+)\1$').firstMatch(original);
    if (range.code && standalone != null) {
      final path = standalone[2]!;
      final link = _workspaceFileLink(path);
      result.write(link == path ? original : link);
    } else {
      result.write(original);
    }
    cursor = range.end;
  }
  result.write(prose(source.substring(cursor)));
  return result.toString();
}
