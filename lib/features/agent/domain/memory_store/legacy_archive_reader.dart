// SPDX-License-Identifier: MIT
import 'legacy_archive_builder.dart';

/// One memory saved before the runtime v2 upgrade, read back from
/// `/home/memory-archive.md` (PLAN §2a).
class RuntimeArchivedFact {
  /// Creates a fact.
  const RuntimeArchivedFact({
    required this.type,
    required this.title,
    required this.summary,
    this.details = '',
    this.createdAt,
  });

  /// The old memory type (`preference`, `decision`, `profile`, ...), or empty.
  final String type;

  /// The old memory title.
  final String title;

  /// The fact itself.
  final String summary;

  /// Longer notes kept with the fact, if any.
  final String details;

  /// When the fact was first saved.
  final DateTime? createdAt;

  /// The text "Add to memory" appends: the summary, else the title.
  String get memoryText {
    final text = summary.trim();
    return text.isNotEmpty ? text : title.trim();
  }

  @override
  bool operator ==(Object other) =>
      other is RuntimeArchivedFact &&
      other.type == type &&
      other.title == title &&
      other.summary == summary &&
      other.details == details &&
      other.createdAt == createdAt;

  @override
  int get hashCode => Object.hash(type, title, summary, details, createdAt);
}

final _typeHeading = RegExp(r'^## (.+)$');
final _factHeading = RegExp(r'^### (.*)$');
final _groupBoundary = RegExp(r'^#{1,2} ');
final _metaLine = RegExp(r'^(Created|Updated|Scope):\s*(.*)$');

/// A fact and the lines `[start, end)` of the archive it was read from: its
/// `### ` heading up to the next `# `/`## `/`### ` heading or the end.
typedef _FactSpan = ({RuntimeArchivedFact fact, int start, int end});

List<String> _lines(String source) =>
    source.replaceAll('\r\n', '\n').split('\n');

/// Parses the archive the storage migration writes ([buildLegacyArchive]).
///
/// The file lives in Home and the user may edit it, so the parser is
/// tolerant: a fact is any `### ` block, `Summary:`/`Details:` markers are
/// optional, and anything it cannot read is skipped rather than fatal.
List<RuntimeArchivedFact> parseRuntimeMemoryArchive(String? source) {
  if (source == null || source.trim().isEmpty) return const [];
  return [for (final span in _read(_lines(source))) span.fact];
}

/// [source] without the facts [remove] selects, or null when nothing but the
/// title, intro and type headings [buildLegacyArchive] writes would be left.
///
/// Everything else the user wrote into the file is kept as it was, and a
/// type heading whose last fact went is removed with it. Returns [source]
/// itself when [remove] selects nothing.
String? removeRuntimeArchivedFacts(
  String source,
  bool Function(RuntimeArchivedFact fact) remove,
) {
  final lines = _lines(source);
  final dropped = [
    for (final span in _read(lines))
      if (remove(span.fact)) span,
  ];
  if (dropped.isEmpty) return source;
  final keep = List<bool>.filled(lines.length, true);
  for (final span in dropped) {
    keep.fillRange(span.start, span.end, false);
  }
  final kept = _withoutEmptyGroups([
    for (var i = 0; i < lines.length; i++)
      if (keep[i]) lines[i],
  ]);
  final scaffoldOnly = kept.every(
    (line) =>
        line.trim().isEmpty ||
        line.trim() == legacyArchiveTitle ||
        line.trim() == legacyArchiveIntro ||
        _typeHeading.hasMatch(line),
  );
  if (scaffoldOnly) return null;
  return '${kept.join('\n').trimRight()}\n';
}

/// Drops each `## ` heading with only blank lines under it.
List<String> _withoutEmptyGroups(List<String> lines) {
  final out = <String>[];
  var i = 0;
  while (i < lines.length) {
    if (_typeHeading.hasMatch(lines[i])) {
      var next = i + 1;
      while (next < lines.length && !_groupBoundary.hasMatch(lines[next])) {
        next++;
      }
      if (lines.sublist(i + 1, next).every((line) => line.trim().isEmpty)) {
        i = next;
        continue;
      }
    }
    out.add(lines[i]);
    i++;
  }
  return out;
}

List<_FactSpan> _read(List<String> lines) {
  final spans = <_FactSpan>[];
  var type = '';
  String? title;
  var start = 0;
  DateTime? created;
  final summary = <String>[];
  final details = <String>[];
  final loose = <String>[];
  var section = 0; // 0 = before markers, 1 = summary, 2 = details

  void flush(int end) {
    final heading = title;
    if (heading == null) return;
    String join(List<String> part) => part.join('\n').trim();
    final marked = join(summary);
    final summaryText = marked.isNotEmpty ? marked : join(loose);
    final fact = RuntimeArchivedFact(
      type: type,
      title: heading.trim(),
      summary: summaryText,
      details: join(details),
      createdAt: created,
    );
    if (fact.memoryText.isNotEmpty) {
      spans.add((fact: fact, start: start, end: end));
    }
    title = null;
    created = null;
    summary.clear();
    details.clear();
    loose.clear();
    section = 0;
  }

  for (var index = 0; index < lines.length; index++) {
    final line = lines[index];
    if (line.startsWith('# ')) {
      flush(index);
      type = '';
      continue;
    }
    final typeMatch = _typeHeading.firstMatch(line);
    if (typeMatch != null) {
      flush(index);
      type = typeMatch.group(1)!.trim();
      continue;
    }
    final factMatch = _factHeading.firstMatch(line);
    if (factMatch != null) {
      flush(index);
      title = factMatch.group(1)!;
      start = index;
      continue;
    }
    if (title == null) continue;
    if (section == 0) {
      final meta = _metaLine.firstMatch(line);
      if (meta != null) {
        if (meta.group(1) == 'Created') {
          created = DateTime.tryParse(meta.group(2)!.trim());
        }
        continue;
      }
    }
    if (line.trim() == 'Summary:' && section == 0) {
      section = 1;
      continue;
    }
    if (line.trim() == 'Details:' && section <= 1) {
      section = 2;
      continue;
    }
    switch (section) {
      case 0:
        loose.add(line);
      case 1:
        summary.add(line);
      default:
        details.add(line);
    }
  }
  flush(lines.length);
  return spans;
}
