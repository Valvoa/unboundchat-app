// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import '../../../../../features/workspace/domain/workspace_file_store.dart';

/// Retains decoded text and direct line starts for one turn and workspace.
/// Large revisions are served without retention rather than growing the cache.
class FileTextSliceCache implements WorkspaceTextPageCache {
  FileTextSliceCache({this.maxBytes = 16 * 1024 * 1024});

  final int maxBytes;
  static const maxEntries = 64;
  final _entries = <String, _IndexedText>{};
  int _retainedBytes = 0;
  int _generation = 0;

  /// Conservative retained size: UTF-16 text, uint32 offsets and entry metadata.
  int get retainedBytes => _retainedBytes;
  int get length => _entries.length;

  /// Every hit is admitted using fresh scoped metadata, including file lifetime.
  static bool sameRevision(WorkspaceEntry a, WorkspaceEntry b) =>
      a.fileUuid == b.fileUuid &&
      a.path == b.path &&
      a.revision == b.revision &&
      a.contentHash == b.contentHash &&
      a.sizeBytes == b.sizeBytes &&
      a.mimeType == b.mimeType &&
      a.updatedAt == b.updatedAt;

  /// Also prevents an in-flight old load from repopulating after a local write.
  void clear() {
    _entries.clear();
    _retainedBytes = 0;
    _generation++;
  }

  /// Loads once on a miss, then pages directly without walking preceding lines.
  @override
  Future<WorkspaceTextPage> read({
    required WorkspaceEntry entry,
    required int offset,
    required int limit,
    required Future<({String text, String? note})> Function() load,
    required void Function() checkCurrent,
  }) async {
    checkCurrent();
    final key = entry.path.display;
    final cached = _entries.remove(key);
    if (cached != null) {
      if (sameRevision(cached.entry, entry)) {
        _entries[key] = cached;
        return cached.page(entry, offset, limit);
      }
      _retainedBytes -= cached.bytes;
    }
    final generation = _generation;
    final source = await load();
    checkCurrent();
    var lineCount = 1;
    for (
      var position = source.text.indexOf('\n');
      position >= 0;
      position = source.text.indexOf('\n', position + 1)
    ) {
      lineCount++;
    }
    // Include bounded keys/metadata; do not retain the snapshot's second preview.
    final bytes =
        1024 +
        2 *
            (source.text.length +
                key.length +
                entry.path.relative.length +
                entry.fileUuid.length +
                (entry.contentHash?.length ?? 0) +
                (entry.mimeType?.length ?? 0) +
                (source.note?.length ?? 0)) +
        4 * lineCount;
    if (bytes > maxBytes || generation != _generation) {
      // No offset array is allocated for an uncacheable revision.
      var position = 0;
      var end = 0;
      var line = 1;
      final selected = StringBuffer();
      while (line <= lineCount && line < offset + limit) {
        final newline = source.text.indexOf('\n', position);
        if (line >= offset) {
          if (line > offset) selected.write('\n');
          selected.write(
            source.text.substring(
              position,
              newline < 0 ? source.text.length : newline,
            ),
          );
          end = line;
        }
        if (newline < 0) break;
        position = newline + 1;
        line++;
      }
      return WorkspaceTextPage(
        entry: entry,
        text: selected.toString(),
        startLine: offset,
        endLine: end == 0 ? offset - 1 : end,
        totalLines: lineCount,
        truncated: (end == 0 ? offset - 1 : end) < lineCount,
        extractionNote: source.note,
      );
    }
    while (_entries.isNotEmpty &&
        (_retainedBytes + bytes > maxBytes || length >= maxEntries)) {
      _retainedBytes -= _entries.remove(_entries.keys.first)!.bytes;
    }
    final starts = Uint32List(lineCount);
    var line = 1;
    for (
      var position = source.text.indexOf('\n');
      position >= 0;
      position = source.text.indexOf('\n', position + 1)
    ) {
      starts[line++] = position + 1;
    }
    // Another read may have finished during load; replace its accounting too.
    final prior = _entries.remove(key);
    if (prior != null) _retainedBytes -= prior.bytes;
    final indexed = _IndexedText(
      entry,
      source.text,
      source.note,
      starts,
      bytes,
    );
    _entries[key] = indexed;
    _retainedBytes += bytes;
    return indexed.page(entry, offset, limit);
  }
}

class _IndexedText {
  _IndexedText(this.entry, this.text, this.note, this.starts, this.bytes);
  final WorkspaceEntry entry;
  final String text;
  final String? note;
  final Uint32List starts;
  final int bytes;

  WorkspaceTextPage page(WorkspaceEntry current, int offset, int limit) {
    final first = offset - 1;
    final end = (first + limit).clamp(0, starts.length);
    return WorkspaceTextPage(
      entry: current,
      text: first >= starts.length
          ? ''
          : text.substring(
              starts[first],
              end == starts.length ? text.length : starts[end] - 1,
            ),
      startLine: offset,
      endLine: first >= starts.length ? offset - 1 : end,
      totalLines: starts.length,
      truncated: (first >= starts.length ? offset - 1 : end) < starts.length,
      extractionNote: note,
    );
  }
}
