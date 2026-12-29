// SPDX-License-Identifier: MIT
import '../../../document/agent_document_service.dart';
import 'workspace_capability.dart';

Map<String, dynamic> documentSummary(String text, int maxExcerptChars) {
  final lines = text.split(RegExp(r'\r?\n'));
  final nonEmptyLines = lines.where((line) => line.trim().isNotEmpty).toList();
  final paragraphs = _paragraphs(text);
  final headings = _headings(nonEmptyLines);
  final excerpt = clipString(text.trim(), maxExcerptChars);
  return {
    'char_count': text.length,
    'word_count': _wordCount(text),
    'line_count': lines.length,
    'paragraph_count': paragraphs.length,
    'headings': headings,
    'excerpts': [
      if (excerpt.value.isNotEmpty)
        {
          'label': 'start',
          'content': excerpt.value,
          'truncated': excerpt.truncated,
        },
    ],
  };
}

List<String> _paragraphs(String text) {
  final paragraphs = <String>[];
  final current = StringBuffer();
  for (final line in text.split(RegExp(r'\r?\n'))) {
    if (line.trim().isEmpty) {
      if (current.isNotEmpty) {
        paragraphs.add(current.toString().trim());
        current.clear();
      }
    } else {
      if (current.isNotEmpty) current.write(' ');
      current.write(line.trim());
    }
  }
  if (current.isNotEmpty) paragraphs.add(current.toString().trim());
  return paragraphs;
}

List<String> _headings(List<String> lines) {
  final headings = <String>[];
  for (final line in lines) {
    if (headings.length >= 20) break;
    final trimmed = line.trim();
    if (trimmed.startsWith('#')) {
      final heading = trimmed.replaceFirst(RegExp(r'^#+\s*'), '').trim();
      if (heading.isNotEmpty) headings.add(clipString(heading, 160).value);
    } else if (trimmed.length <= 120 &&
        trimmed.length > 3 &&
        trimmed.toUpperCase() == trimmed &&
        RegExp(r'[A-Z]').hasMatch(trimmed)) {
      headings.add(trimmed);
    }
  }
  return headings;
}

int _wordCount(String text) {
  var count = 0;
  var inWord = false;
  for (var i = 0; i < text.length; i++) {
    final code = text.codeUnitAt(i);
    final isWord =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A) ||
        code > 0x7F;
    if (isWord) {
      if (!inWord) count += 1;
      inWord = true;
    } else {
      inWord = false;
    }
  }
  return count;
}

String? safeLegacyArtifactMime(Object? raw) {
  final mime = raw?.toString().trim().toLowerCase();
  return switch (mime) {
    'application/json' => 'application/json',
    'text/csv' => 'text/csv',
    'text/markdown' => 'text/markdown',
    'text/plain' => 'text/plain',
    _ => 'text/plain',
  };
}

String? typedArtifactFileName(String rawName, String expectedExtension) {
  final trimmed = rawName.trim();
  if (!isSafeFileNameArgument(trimmed)) return null;
  if (trimmed.endsWith('.')) return null;
  final lower = trimmed.toLowerCase();
  if (lower.endsWith(expectedExtension)) return trimmed;
  if (RegExp(r'\.[A-Za-z0-9]{1,8}$').hasMatch(trimmed)) return null;
  return '$trimmed$expectedExtension';
}

List<List<String>> rowsFromArgument(Object? raw, {String? fallbackText}) {
  if (raw is List) {
    final rows = <List<String>>[];
    for (final item in raw) {
      if (rows.length >= 5000) break;
      if (item is List) {
        rows.add(
          item
              .take(80)
              .map((cell) => _safeGeneratedCell(cell?.toString() ?? ''))
              .toList(growable: false),
        );
      } else {
        rows.add([_safeGeneratedCell(item?.toString() ?? '')]);
      }
    }
    return rows.where((row) => row.any((cell) => cell.isNotEmpty)).toList();
  }
  final text = fallbackText?.trim();
  if (text == null || text.isEmpty) return const [];
  return text
      .replaceAll('\r\n', '\n')
      .replaceAll('\r', '\n')
      .split('\n')
      .where((line) => line.trim().isNotEmpty)
      .take(5000)
      .map((line) {
        final delimiter = line.contains('\t') ? '\t' : ',';
        return line
            .split(delimiter)
            .take(80)
            .map((cell) => _safeGeneratedCell(cell))
            .toList(growable: false);
      })
      .toList(growable: false);
}

List<AgentXlsxSheetSpec>? xlsxSheetsFromArgument(Object? raw) {
  if (raw is! List) return null;
  final sheets = <AgentXlsxSheetSpec>[];
  for (final item in raw) {
    if (sheets.length >= maxDocumentSheets) break;
    if (item is! Map) continue;
    final rows = rowsFromArgument(
      item['rows'],
      fallbackText: item['content']?.toString(),
    );
    if (rows.isEmpty) continue;
    final sheetName = item['sheet_name']?.toString().trim();
    sheets.add(
      AgentXlsxSheetSpec(
        sheetName: sheetName == null || sheetName.isEmpty
            ? 'Sheet${sheets.length + 1}'
            : sheetName,
        rows: rows,
      ),
    );
  }
  return sheets;
}

List<AgentDocumentSlideSpec> slidesFromArgument(Object? raw) {
  if (raw is! List) return const [];
  final slides = <AgentDocumentSlideSpec>[];
  for (final item in raw) {
    if (slides.length >= 80) break;
    if (item is Map) {
      final title = _safeGeneratedCell(item['title']?.toString() ?? 'Untitled');
      final body = _safeGeneratedText(item['body']?.toString() ?? '');
      slides.add(
        AgentDocumentSlideSpec(
          title: title.isEmpty ? 'Untitled' : title,
          body: body,
        ),
      );
    } else {
      final body = _safeGeneratedText(item?.toString() ?? '');
      if (body.isNotEmpty) {
        slides.add(AgentDocumentSlideSpec(title: 'Slide', body: body));
      }
    }
  }
  return slides;
}

String _safeGeneratedCell(String value) {
  final cleaned = value
      .replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '')
      .trim();
  return cleaned.length > 2000 ? cleaned.substring(0, 2000) : cleaned;
}

String _safeGeneratedText(String value) {
  final cleaned = value.replaceAll(RegExp(r'[\x00-\x08\x0B\x0C\x0E-\x1F]'), '');
  return cleaned.length > maxArtifactContentChars
      ? cleaned.substring(0, maxArtifactContentChars)
      : cleaned;
}

List<String> safeTags(Object? raw) {
  if (raw is! List) return const [];
  final tags = <String>[];
  for (final item in raw) {
    if (tags.length >= 10) break;
    final tag = item?.toString().trim();
    if (tag == null || tag.isEmpty || tag.length > 40) continue;
    if (_isSafeTag(tag)) tags.add(tag);
  }
  return tags;
}

bool _isSafeTag(String tag) {
  for (var i = 0; i < tag.length; i++) {
    final code = tag.codeUnitAt(i);
    final ok =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A) ||
        code == 0x2D ||
        code == 0x5F ||
        code == 0x20;
    if (!ok) return false;
  }
  return true;
}

String fileStemFromTitle(String title) {
  final buffer = StringBuffer();
  for (var i = 0; i < title.length && buffer.length < 60; i++) {
    final code = title.codeUnitAt(i);
    final isAlphaNum =
        (code >= 0x30 && code <= 0x39) ||
        (code >= 0x41 && code <= 0x5A) ||
        (code >= 0x61 && code <= 0x7A);
    if (isAlphaNum) {
      buffer.writeCharCode(code);
    } else if (buffer.isNotEmpty && !buffer.toString().endsWith('_')) {
      buffer.write('_');
    }
  }
  final stem = buffer.toString().replaceAll(RegExp(r'_+$'), '');
  return stem.isEmpty ? 'note' : stem;
}

String noteMarkdown({
  required String title,
  required String body,
  required List<String> tags,
}) {
  final buffer = StringBuffer()
    ..writeln('# $title')
    ..writeln();
  if (tags.isNotEmpty) {
    buffer
      ..writeln('Tags: ${tags.join(', ')}')
      ..writeln();
  }
  buffer.write(body.trim());
  if (!body.endsWith('\n')) buffer.writeln();
  return buffer.toString();
}

Map<String, dynamic> jsonSummary(dynamic value) {
  if (value is Map<String, dynamic>) {
    return {
      'type': 'object',
      'keys': value.keys.take(50).toList(),
      'key_count': value.length,
    };
  }
  if (value is List) {
    return {
      'type': 'array',
      'length': value.length,
      if (value.isNotEmpty) 'first_item': jsonSummary(value.first),
    };
  }
  return {'type': value.runtimeType.toString(), 'preview': value?.toString()};
}
