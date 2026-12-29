// SPDX-License-Identifier: MIT
part of 'legacy_guest_workspace_service.dart';

const _meaningfulUserTables = <String>{
  'folders',
  'conversations',
  'messages',
  'attachments',
  'citations',
  'search_images',
  'cost_events',
  'projects',
  'agent_runs',
  'agent_run_steps',
  'agent_workspace_files',
  'agent_artifact_revisions',
  'agent_run_sources',
  'agent_memories',
  'project_files',
  'project_file_revisions',
  'connector_accounts',
  'connector_items',
  'connector_sync_cursors',
  'tool_data',
  'tasks',
  'workspace_files',
  'workspace_file_revisions',
  'agent_schedule_jobs',
  'agent_sessions',
  'agent_session_messages',
  'agent_learning_jobs',
  'agent_schedule_occurrences',
};

Future<Set<String>> _existingTables(AppDatabase database) async {
  final rows = await database
      .customSelect("SELECT name FROM sqlite_schema WHERE type = 'table'")
      .get();
  return rows.map((row) => row.read<String>('name')).toSet();
}

/// Detection, source counts and the protected install recheck use exactly the
/// same predicates. Unknown seed evidence is retained as meaningful content.
Future<Map<String, String>> _meaningfulRowPredicates(AppDatabase db) async {
  final tables = await _existingTables(db);
  final predicates = <String, String>{
    for (final table in _meaningfulUserTables.where(tables.contains))
      table: '1',
  };
  if (tables.contains('system_prompts')) {
    final seeds = <int>[];
    for (final row in await _readRawRows(db, 'system_prompts')) {
      final seed = builtInPromptsByKey[row['built_in_key']];
      if (_sqliteBool(row['is_built_in']) &&
          !_sqliteBool(row['is_deleted']) &&
          seed != null &&
          row['name'] == seed.name &&
          row['content'] == seed.content &&
          row['icon'] == seed.icon &&
          !_sqliteBool(row['is_default']) &&
          row['default_model_key'] == null) {
        seeds.add(row['id'] as int);
      }
    }
    predicates['system_prompts'] = _excludeSeedIds('id', seeds);
  }
  // Retired recipes have no immutable package baseline. A built-in flag alone
  // cannot prove that a user has never edited their content.
  if (tables.contains('agent_skill_recipes')) {
    predicates['agent_skill_recipes'] = '1';
  }
  if (tables.contains('agent_skills')) {
    final seeds = await _untouchedRuntimeSkillIds(db, tables: tables);
    predicates['agent_skills'] = _excludeSeedIds('id', seeds);
    for (final table in ['agent_skill_files', 'agent_skill_versions']) {
      if (tables.contains(table)) {
        predicates[table] = _excludeSeedIds('skill_id', seeds);
      }
    }
  } else {
    for (final table in ['agent_skill_files', 'agent_skill_versions']) {
      if (tables.contains(table)) predicates[table] = '1';
    }
  }
  return predicates;
}

String _excludeSeedIds(String column, Iterable<int> seeds) =>
    seeds.isEmpty ? '1' : '$column NOT IN (${seeds.join(',')})';

Future<bool> _hasMeaningfulRows(AppDatabase db) async {
  for (final entry in (await _meaningfulRowPredicates(db)).entries) {
    final row = await db
        .customSelect(
          'SELECT EXISTS(SELECT 1 FROM ${entry.key} WHERE ${entry.value}) AS has_rows',
        )
        .getSingle();
    if (row.read<int>('has_rows') != 0) return true;
  }
  return false;
}

Future<int> _meaningfulRowCount(AppDatabase db) async {
  var count = 0;
  for (final entry in (await _meaningfulRowPredicates(db)).entries) {
    final row = await db
        .customSelect(
          'SELECT COUNT(*) AS row_count FROM ${entry.key} WHERE ${entry.value}',
        )
        .getSingle();
    count += row.read<int>('row_count');
  }
  return count;
}

Future<List<int>> _untouchedRuntimeSkillIds(
  AppDatabase db, {
  Set<String>? tables,
}) async {
  tables ??= await _existingTables(db);
  if (!tables.contains('agent_skills') ||
      !tables.contains('agent_skill_files') ||
      !tables.contains('agent_skill_versions')) {
    return const [];
  }
  final files = await _readRawRows(db, 'agent_skill_files');
  final versions = await _readRawRows(db, 'agent_skill_versions');
  final seeds = <int>[];
  for (final head in await _readRawRows(db, 'agent_skills')) {
    final id = head['id'] as int;
    final support = files.where((file) => file['skill_id'] == id).toList();
    final history = versions.where((version) => version['skill_id'] == id);
    if (_isUntouchedRuntimeSkill(head, support, history)) seeds.add(id);
  }
  return seeds;
}

bool _isUntouchedRuntimeSkill(
  Map<String, Object?> row,
  List<Map<String, Object?>> support,
  Iterable<Map<String, Object?>> history,
) {
  final baseline = row['bundled_content_hash'];
  if (row['provenance'] != 'bundled' ||
      row['bundled_key'] != row['name'] ||
      row['bundled_key'] == null ||
      row['state'] != 'active' ||
      baseline is! String ||
      !RegExp(r'^[a-f0-9]{64}$').hasMatch(baseline) ||
      row['content_hash'] != baseline ||
      row['bundled_version'] == null ||
      _sqliteBool(row['is_deleted']) ||
      _sqliteBool(row['pinned']) ||
      row['view_count'] != 0 ||
      row['use_count'] != 0 ||
      row['patch_count'] != 0 ||
      row['last_viewed_at'] != null ||
      row['last_used_at'] != null ||
      row['last_patched_at'] != null ||
      row['archived_at'] != null ||
      history.any(
        (version) => !{'import', 'bundled_update'}.contains(version['reason']),
      )) {
    return false;
  }
  final content = <String, String>{};
  for (final file in support) {
    final path = file['path'];
    final text = file['content'];
    if (path is! String ||
        validateSkillFilePath(path) != null ||
        text is! String ||
        content.containsKey(path) ||
        _sqliteBool(file['is_deleted']) ||
        _sqliteBool(file['is_binary']) ||
        file['size_bytes'] != utf8.encode(text).length ||
        file['content_hash'] != sha256.convert(utf8.encode(text)).toString()) {
      return false;
    }
    content[path] = text;
  }
  try {
    final encodedFrontmatter = row['frontmatter_json'];
    if (encodedFrontmatter is! String) return false;
    final frontmatter = jsonDecode(encodedFrontmatter);
    final body = row['body'];
    if (frontmatter is! Map<String, dynamic> || body is! String) return false;
    final paths = content.keys.toList()..sort();
    final hash = sha256
        .convert(
          utf8.encode(
            jsonEncode({
              'skill': const SkillMdCodec().serialize(
                SkillMdDocument(frontmatter, body),
              ),
              'files': {for (final path in paths) path: content[path]},
            }),
          ),
        )
        .toString();
    return hash == baseline;
    // log-hygiene: ignore malformed seed evidence is classified as meaningful.
  } on FormatException {
    return false;
  }
}
