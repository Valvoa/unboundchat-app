// SPDX-License-Identifier: MIT
import 'skill_batch_planner.dart';
import 'skill_model.dart';

/// Pure result builders; the caller persists usage counts and serves these maps.
///
/// Hermes: tools/skills_tool.py `skill_view` and its repeat-view dedup. A
/// blank `file_path` means "no file" (Hermes tests `if file_path:`), so a
/// model that fills every optional argument still gets SKILL.md.
class SkillReadSession {
  SkillReadSession(this.ledger);
  final SkillReadLedger ledger;
  final Map<String, String> _seen = {};

  Map<String, Object?> view(
    SkillPackage skill, {
    String? filePath,
    bool deduplicate = true,
  }) {
    // Listed paths are stored verbatim; preserve them before accepting the
    // historical whitespace-tolerant spelling of a clean path.
    final requested = skill.files.containsKey(filePath)
        ? filePath
        : filePath?.trim();
    final linked = requested == null || requested.isEmpty ? null : requested;
    if (linked != null) {
      final error = _unsafeReadPath(linked);
      if (error != null) {
        return {
          'success': false,
          'error': error,
          'hint': 'Use a relative path within the skill directory',
        };
      }
    }
    final path = linked ?? 'SKILL.md';
    final content = path == 'SKILL.md'
        ? skill.toSkillMd()
        : skill.files[path]?.content;
    if (content == null) {
      final available = _linkedFiles(skill);
      return {
        'success': false,
        'error': "File '$path' not found in skill '${skill.name}'.",
        'available_files': available,
        // Adapted: Hermes always says "Use one of the available file paths
        // listed above", which points at nothing when the list is empty.
        'hint': available.isEmpty
            ? "Skill '${skill.name}' has no linked files; its whole procedure "
                  'is in SKILL.md. Call skill_view(name) without file_path, '
                  'or follow the SKILL.md content already loaded.'
            : 'Use one of the available file paths listed above',
      };
    }
    // A repeat stub is safe only while the same bytes are still present.
    // Hermes keys the cache by the raw file_path, so an explicit
    // file_path='SKILL.md' and a bare view are separate entries.
    final key = '${skill.name}\x00${linked ?? ''}';
    // Scripts are inputs to fresh execute_code sandboxes. A repeat stub
    // cannot supply executable bytes to a cell that has no earlier state.
    final isScript = skill.files[path]?.kind == SkillFileKind.scripts;
    if (deduplicate && !isScript && _seen[key] == content) {
      ledger.record(skill.name, path, content);
      return {
        'success': true,
        'status': 'unchanged',
        'name': skill.name,
        'file': path,
        'dedup': true,
        'content_returned': false,
        'message':
            'Skill content unchanged since it was loaded earlier in this conversation — refer to the earlier skill_view result; it is still current and complete. (Re-issued after context compression, this returns the full content again.)',
      };
    }
    _seen[key] = content;
    ledger.record(skill.name, path, content);
    if (linked != null) {
      return {
        'success': true,
        'name': skill.name,
        'file': path,
        'content': content,
      };
    }
    final linkedFiles = _linkedFiles(skill);
    return {
      'success': true,
      'name': skill.name,
      'description': skill.description,
      'tags': skill.tags,
      'content': content,
      'linked_files': linkedFiles.isEmpty ? null : linkedFiles,
      if (linkedFiles.isNotEmpty)
        'usage_hint':
            "To view linked files, call skill_view(name, file_path) where file_path is e.g. 'references/api.md' or 'assets/config.yaml'",
    };
  }

  /// Forgets what was served, so the next view returns full content again.
  ///
  /// Hermes: `reset_skill_view_dedup`, called when context compression
  /// summarizes the earlier skill_view results away.
  void resetDedup() => _seen.clear();
}

String? _unsafeReadPath(String path) {
  if (path.split(RegExp(r'[/\\]')).contains('..')) {
    return "Path traversal ('..') is not allowed.";
  }
  if (path.startsWith('/') ||
      path.startsWith('\\') ||
      RegExp(r'^[A-Za-z]:').hasMatch(path)) {
    return "Path '$path' is outside the skill directory.";
  }
  return null;
}

Map<String, List<String>> _linkedFiles(SkillPackage skill) {
  final linkedFiles = <String, List<String>>{};
  for (final kind in SkillFileKind.values) {
    final paths =
        skill.files.keys
            .where((path) => skill.files[path]!.kind == kind)
            .toList()
          ..sort();
    if (paths.isNotEmpty) linkedFiles[kind.name] = paths;
  }
  return linkedFiles;
}

List<Map<String, Object?>> buildSkillsList(
  Iterable<SkillPackage> skills, {
  String? category,
}) {
  final selected =
      skills
          .where(
            (skill) =>
                skill.state != SkillState.archived &&
                (category == null || skill.category == category),
          )
          .toList()
        ..sort((a, b) {
          final categoryOrder = (a.category ?? '').compareTo(b.category ?? '');
          return categoryOrder != 0 ? categoryOrder : a.name.compareTo(b.name);
        });
  return [
    for (final skill in selected)
      {
        'name': skill.name,
        'description': skill.description,
        if (skill.category != null) 'category': skill.category,
      },
  ];
}

Map<String, Object?> buildSkillsListResult(
  Iterable<SkillPackage> skills, {
  String? category,
}) {
  final listed = buildSkillsList(skills, category: category);
  final categories =
      listed
          .map((item) => item['category'])
          .whereType<String>()
          .toSet()
          .toList()
        ..sort();
  return {
    'success': true,
    'skills': listed,
    'categories': categories,
    'count': listed.length,
    if (listed.isEmpty) 'message': 'No skills found in skills/ directory.',
    if (listed.isNotEmpty)
      'hint':
          'Use skill_view(name) to see full content, tags, and linked files',
  };
}

class SkillIndexEntry {
  const SkillIndexEntry({
    required this.name,
    required this.category,
    required this.description57,
  });
  final String name;
  final String category;
  final String description57;
}

Map<String, List<SkillIndexEntry>> buildSkillIndex(
  Iterable<SkillPackage> skills, {
  required Set<String> availableTools,
  String? platform,
}) {
  final grouped = <String, List<SkillIndexEntry>>{};
  for (final skill in skills) {
    if (skill.state == SkillState.archived ||
        !skill.requiresTools.every(availableTools.contains) ||
        !_supportsPlatform(skill, platform)) {
      continue;
    }
    final description = skill.description;
    final short = description.length > 60
        ? '${description.substring(0, 57)}...'
        : description;
    final category = skill.category ?? 'general';
    grouped
        .putIfAbsent(category, () => [])
        .add(
          SkillIndexEntry(
            name: skill.name,
            category: category,
            description57: short,
          ),
        );
  }
  final sorted = <String, List<SkillIndexEntry>>{};
  for (final category in grouped.keys.toList()..sort()) {
    sorted[category] = grouped[category]!
      ..sort((a, b) => a.name.compareTo(b.name));
  }
  return sorted;
}

bool _supportsPlatform(SkillPackage skill, String? platform) {
  if (platform == null) return true;
  final raw = skill.frontmatter['platforms'];
  if (raw == null) return true;
  final values = raw is List
      ? raw.map((value) => value.toString())
      : [raw.toString()];
  return values.any((value) => value.toLowerCase() == platform.toLowerCase());
}
