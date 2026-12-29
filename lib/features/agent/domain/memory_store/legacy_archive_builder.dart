// SPDX-License-Identifier: MIT
import 'dart:convert';

enum LegacyMemoryType {
  record,
  task,
  decision,
  preference,
  profile,
  digest,
  other,
}

sealed class LegacyMemoryScope {
  const LegacyMemoryScope();
}

final class LegacyGlobalScope extends LegacyMemoryScope {
  const LegacyGlobalScope();
}

final class LegacyProjectScope extends LegacyMemoryScope {
  const LegacyProjectScope(this.id, this.name);
  final int id;
  final String name;
}

final class LegacyConversationScope extends LegacyMemoryScope {
  const LegacyConversationScope(this.id);
  final int id;
}

/// The caller maps old database rows into this DTO before archiving.
class LegacyMemoryRecord {
  const LegacyMemoryRecord({
    required this.type,
    required this.title,
    required this.summary,
    required this.details,
    required this.scope,
    required this.createdAt,
    required this.updatedAt,
    this.category,
  });

  final LegacyMemoryType type;
  final String title;
  final String summary;
  final String details;
  final LegacyMemoryScope scope;
  final DateTime createdAt;
  final DateTime updatedAt;
  final String? category;
}

class LegacyArchiveResult {
  const LegacyArchiveResult({
    required this.memoryArchiveMarkdown,
    required this.projectNotes,
    required this.trackerCsv,
    required this.tasks,
    required this.seedMemoryEntry,
  });

  final String memoryArchiveMarkdown;
  final Map<int, String> projectNotes;
  final Map<String, String> trackerCsv;
  final List<LegacyMemoryRecord> tasks;
  final String? seedMemoryEntry;
}

const _seedText =
    'Memories saved before the October 2026 upgrade are archived in /home/memory-archive.md.';

/// The first line of `/home/memory-archive.md`.
const legacyArchiveTitle = '# Memory archive';

/// The sentence under [legacyArchiveTitle].
const legacyArchiveIntro =
    'Memories saved before the October 2026 upgrade. Original text is kept here for review.';

String _date(DateTime value) => value.toUtc().toIso8601String();

String _markdownRecord(LegacyMemoryRecord record) {
  final scope = switch (record.scope) {
    LegacyGlobalScope() => 'global',
    LegacyProjectScope(:final id, :final name) => 'project $id ($name)',
    LegacyConversationScope(:final id) => 'conversation $id',
  };
  final buffer = StringBuffer()
    ..writeln('### ${record.title}')
    ..writeln('Created: ${_date(record.createdAt)}')
    ..writeln('Updated: ${_date(record.updatedAt)}')
    ..writeln('Scope: $scope')
    ..writeln()
    ..writeln('Summary:')
    ..write(record.summary)
    ..writeln()
    ..writeln()
    ..writeln('Details:')
    ..write(record.details);
  return buffer.toString();
}

String _csvCell(String value) {
  if (value.contains(RegExp('[,"\r\n]'))) {
    return '"${value.replaceAll('"', '""')}"';
  }
  return value;
}

String _csvValue(Object? value) {
  if (value == null) return '';
  if (value is String) return value;
  if (value is num || value is bool) return value.toString();
  return jsonEncode(value);
}

/// No model call, database access, or file write happens here.
LegacyArchiveResult buildLegacyArchive(List<LegacyMemoryRecord> records) {
  final indexed = records.asMap().entries.toList()
    ..sort((left, right) {
      final a = left.value;
      final b = right.value;
      final date = a.createdAt.compareTo(b.createdAt);
      if (date != 0) return date;
      final type = a.type.name.compareTo(b.type.name);
      if (type != 0) return type;
      final title = a.title.compareTo(b.title);
      if (title != 0) return title;
      final updated = a.updatedAt.compareTo(b.updatedAt);
      return updated != 0 ? updated : left.key.compareTo(right.key);
    });
  final ordered = indexed.map((entry) => entry.value);
  final archive = <LegacyMemoryRecord>[];
  final projects = <int, List<LegacyMemoryRecord>>{};
  final recordGroups =
      <String, List<(LegacyMemoryRecord, Map<String, dynamic>)>>{};
  final tasks = records
      .where((record) => record.type == LegacyMemoryType.task)
      .toList();
  for (final record in ordered) {
    if (record.type == LegacyMemoryType.task) {
      continue;
    } else if (record.type == LegacyMemoryType.record) {
      final decoded = jsonDecode(record.details);
      if (decoded is! Map<String, dynamic> || decoded['data'] is! Map) {
        throw FormatException(
          'Record details need a JSON data map: ${record.title}',
        );
      }
      final category =
          record.category ?? decoded['category'] as String? ?? record.title;
      recordGroups.putIfAbsent(category, () => []).add((
        record,
        Map<String, dynamic>.from(decoded['data'] as Map),
      ));
    } else if (record.scope case LegacyProjectScope(:final id)) {
      projects.putIfAbsent(id, () => []).add(record);
    } else {
      archive.add(record);
    }
  }

  final archiveText = StringBuffer();
  if (archive.isNotEmpty) {
    archiveText.writeln(legacyArchiveTitle);
    archiveText.writeln();
    archiveText.writeln(legacyArchiveIntro);
    for (final type in LegacyMemoryType.values) {
      final group = archive.where((record) => record.type == type);
      if (group.isEmpty) continue;
      archiveText.writeln();
      archiveText.writeln('## ${type.name}');
      for (final record in group) {
        archiveText.writeln();
        archiveText.writeln(_markdownRecord(record));
      }
    }
  }

  final projectNotes = <int, String>{};
  for (final id in projects.keys.toList()..sort()) {
    final text = StringBuffer();
    for (final record in projects[id]!) {
      if (text.isNotEmpty) text.writeln();
      text.writeln(_markdownRecord(record));
    }
    projectNotes[id] = text.toString();
  }

  final trackerCsv = <String, String>{};
  for (final category in recordGroups.keys.toList()..sort()) {
    final rows = recordGroups[category]!;
    final keys = rows.expand((row) => row.$2.keys).toSet().toList()
      ..remove('date')
      ..sort();
    final text = StringBuffer()
      ..write('${['date', ...keys].map(_csvCell).join(',')}\r\n');
    for (final (record, data) in rows) {
      text.write(
        '${[_csvValue(data['date'] ?? _date(record.createdAt)), for (final key in keys) _csvValue(data[key])].map(_csvCell).join(',')}\r\n',
      );
    }
    trackerCsv[category] = text.toString();
  }

  return LegacyArchiveResult(
    memoryArchiveMarkdown: archiveText.toString(),
    projectNotes: Map.unmodifiable(projectNotes),
    trackerCsv: Map.unmodifiable(trackerCsv),
    tasks: List.unmodifiable(tasks),
    seedMemoryEntry: archive.isEmpty ? null : _seedText,
  );
}
