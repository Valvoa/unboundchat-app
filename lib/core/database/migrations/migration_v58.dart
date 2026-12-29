// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../database.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';

const _uuid = Uuid();

/// Copies legacy groups and file pointers into runtime v2 storage atomically.
///
/// The legacy tables stay intact so an older client can still read them.
Future<void> migrateToV58(Migrator migrator, AppDatabase db) async {
  if (!await db.tableExists('folders') || !await db.tableExists('projects')) {
    return;
  }
  // A v57 database upgrades through this step before v72; without the
  // mapping indexes every legacy revision lookup below scans the table.
  await db.createWorkspaceRevisionLegacyIndexes();
  await reconcileLegacyFolderProjects(db);
  await mapLegacyProjectFiles(db);
  if (await db.tableExists('agent_workspace_files')) {
    final files = await db
        .customSelect(
          'SELECT f.*,r.conversation_id,r.sync_id AS run_sync_id,r.created_at AS run_created_at '
          'FROM agent_workspace_files f JOIN agent_runs r ON r.id = f.run_id '
          'WHERE r.conversation_id IS NOT NULL ORDER BY f.id',
        )
        .get();
    for (final file in files) {
      final id = file.read<int>('id');
      if (await _mapped(db, 'legacy_agent_workspace_file_id', id)) continue;
      final path = await _uniquePath(
        db,
        'chat',
        file.read<int>('conversation_id'),
        _runPath(file),
        deleted: file.read<bool>('is_deleted'),
      );
      await db.customStatement(
        'INSERT INTO workspace_files (file_uuid,scope,conversation_id,path,name,'
        'mime_type,kind,size_bytes,storage_path,extracted_text,origin,origin_run_id,'
        'metadata,legacy_agent_workspace_file_id,created_at,updated_at,sync_id,'
        'local_revision,pending_sync,is_deleted) '
        'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
        [
          _uuid.v4(),
          'chat',
          file.read<int>('conversation_id'),
          path,
          path.split('/').last,
          file.read<String?>('mime_type'),
          file.read<String>('kind'),
          file.read<int>('file_size'),
          file.read<String>('file_path'),
          file.read<String?>('extracted_text'),
          'migration',
          file.read<int>('run_id'),
          file.read<String?>('metadata'),
          id,
          file.read<int>('created_at'),
          file.read<int>('updated_at'),
          file.read<String?>('sync_id'),
          file.read<int>('local_revision'),
          file.read<bool>('pending_sync') ? 1 : 0,
          file.read<bool>('is_deleted') ? 1 : 0,
        ],
      );
    }
    if (await db.tableExists('agent_artifact_revisions')) {
      final revisions = await db
          .customSelect('SELECT * FROM agent_artifact_revisions ORDER BY id')
          .get();
      for (final revision in revisions) {
        final id = revision.read<int>('id');
        if (await _revisionMapped(db, 'legacy_artifact_revision_id', id)) {
          continue;
        }
        await db.customStatement(
          'INSERT INTO workspace_file_revisions (file_id,revision_number,'
          'storage_path,size_bytes,content_hash,mime_type,actor,origin_run_id,'
          'metadata,legacy_artifact_revision_id,created_at) '
          'SELECT id,?,?,?,?,?,?,?,?,?,? FROM workspace_files '
          'WHERE legacy_agent_workspace_file_id = ?',
          [
            revision.read<int>('revision_number'),
            revision.read<String>('file_path'),
            revision.read<int>('file_size'),
            revision.read<String?>('content_hash'),
            revision.read<String?>('mime_type'),
            revision.read<String>('created_by'),
            revision.read<int>('run_id'),
            revision.read<String?>('metadata'),
            id,
            revision.read<int>('created_at'),
            revision.read<int>('workspace_file_id'),
          ],
        );
      }
    }
  }
  // Ordinary run files have no old revision table row. Give every copied file
  // a readable current revision, without overwriting a real old revision.
  await db.customStatement(
    'UPDATE workspace_files SET current_revision = '
    'MAX(current_revision, COALESCE((SELECT MAX(r.revision_number) '
    'FROM workspace_file_revisions r WHERE r.file_id = workspace_files.id), 1)) '
    'WHERE legacy_agent_workspace_file_id IS NOT NULL',
  );
  await db.customStatement(
    'INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,'
    'size_bytes,content_hash,mime_type,actor,origin_run_id,metadata,created_at) '
    'SELECT w.id,w.current_revision,w.storage_path,w.size_bytes,w.content_hash,'
    'w.mime_type,\'migration\',w.origin_run_id,w.metadata,w.created_at '
    'FROM workspace_files w WHERE '
    '(w.legacy_project_file_id IS NOT NULL OR '
    'w.legacy_agent_workspace_file_id IS NOT NULL) AND NOT EXISTS '
    '(SELECT 1 FROM workspace_file_revisions r WHERE r.file_id = w.id '
    'AND r.revision_number = w.current_revision)',
  );
}

/// Links every legacy folder to a project and groups its chats there.
///
/// Idempotent: a folder already linked by `legacy_folder_id` or by a shared
/// sync id is not copied again, and only chats without a project move. Shared
/// with the runtime v2 data migrator, which reruns it for folders an older
/// client creates or syncs in after v58 ran.
Future<void> reconcileLegacyFolderProjects(AppDatabase db) async {
  if (!await db.tableExists('folders') || !await db.tableExists('projects')) {
    return;
  }
  final folders = await db
      .customSelect('SELECT * FROM folders ORDER BY id')
      .get();
  for (final folder in folders) {
    final id = folder.read<int>('id');
    final existing = await db
        .customSelect(
          'SELECT id FROM projects WHERE legacy_folder_id = ? OR '
          '(sync_id IS NOT NULL AND sync_id = ?) LIMIT 1',
          variables: [Variable(id), Variable(folder.read<String?>('sync_id'))],
        )
        .getSingleOrNull();
    if (existing == null) {
      await db.customStatement(
        'INSERT INTO projects (name,icon,created_at,updated_at,'
        'legacy_folder_id,sync_id,local_revision,pending_sync,is_deleted) '
        'VALUES (?,?,?,?,?,?,?,?,?)',
        [
          folder.read<String>('name'),
          folder.read<String?>('icon'),
          folder.read<int>('created_at'),
          folder.read<int>('updated_at'),
          id,
          folder.read<String?>('sync_id'),
          folder.read<int>('local_revision'),
          folder.read<bool>('pending_sync') ? 1 : 0,
          folder.read<bool>('is_deleted') ? 1 : 0,
        ],
      );
    } else {
      await db.customStatement(
        'UPDATE projects SET legacy_folder_id = ? WHERE id = ? '
        'AND legacy_folder_id IS NULL',
        [id, existing.read<int>('id')],
      );
    }
    await db.customStatement(
      'UPDATE conversations SET project_id = '
      '(SELECT id FROM projects WHERE legacy_folder_id = ?) '
      'WHERE folder_id = ? AND project_id IS NULL',
      [id, id],
    );
  }
}

/// Maps legacy project files and revisions to `project` workspace pointers.
///
/// Idempotent: rows that already carry a legacy id mapping are skipped. Shared
/// with the runtime v2 data migrator, which reruns it for files the legacy
/// project writers added after v58 ran.
Future<void> mapLegacyProjectFiles(AppDatabase db) async {
  if (!await db.tableExists('project_files')) return;
  final files = await db
      .customSelect(
        'SELECT p.* FROM project_files p WHERE NOT EXISTS '
        '(SELECT 1 FROM workspace_files w WHERE w.legacy_project_file_id = p.id) '
        'ORDER BY p.id',
      )
      .get();
  for (final file in files) {
    final id = file.read<int>('id');
    final wantedPath = _projectPath(
      file.read<String>('file_name'),
      file.read<String?>('metadata'),
    );
    final path = await _uniquePath(
      db,
      'project',
      file.read<int>('project_id'),
      wantedPath,
      deleted: file.read<bool>('is_deleted'),
    );
    await db.customStatement(
      'INSERT INTO workspace_files (file_uuid,scope,project_id,path,name,'
      'mime_type,kind,size_bytes,content_hash,storage_path,extracted_text,'
      'current_revision,origin,metadata,legacy_project_file_id,created_at,'
      'updated_at,deleted_at,deleted_by,sync_id,local_revision,pending_sync,is_deleted) '
      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?,?)',
      [
        _uuid.v4(),
        'project',
        file.read<int>('project_id'),
        path,
        path.split('/').last,
        file.read<String?>('mime_type'),
        file.read<String>('kind'),
        file.read<int>('file_size'),
        file.read<String?>('content_hash'),
        file.read<String>('file_path'),
        file.read<String?>('extracted_text'),
        file.read<int>('current_revision'),
        'migration',
        file.read<String?>('metadata'),
        id,
        file.read<int>('created_at'),
        file.read<int>('updated_at'),
        file.read<int?>('deleted_at'),
        file.read<String?>('deleted_by'),
        file.read<String?>('sync_id'),
        file.read<int>('local_revision'),
        file.read<bool>('pending_sync') ? 1 : 0,
        file.read<bool>('is_deleted') ? 1 : 0,
      ],
    );
  }
  if (await db.tableExists('project_file_revisions')) {
    final revisions = await db
        .customSelect(
          'SELECT p.* FROM project_file_revisions p WHERE NOT EXISTS '
          '(SELECT 1 FROM workspace_file_revisions w WHERE '
          'w.legacy_project_file_revision_id = p.id) ORDER BY p.id',
        )
        .get();
    for (final revision in revisions) {
      await db.customStatement(
        'INSERT INTO workspace_file_revisions (file_id,revision_number,'
        'storage_path,size_bytes,content_hash,mime_type,actor,origin_run_id,'
        'metadata,legacy_project_file_revision_id,created_at) '
        'SELECT id,?,?,?,?,?,?,?,?,?,? FROM workspace_files '
        'WHERE legacy_project_file_id = ?',
        [
          revision.read<int>('revision_number'),
          revision.read<String>('file_path'),
          revision.read<int>('file_size'),
          revision.read<String?>('content_hash'),
          revision.read<String?>('mime_type'),
          revision.read<String>('created_by'),
          revision.read<int?>('agent_run_id'),
          revision.read<String?>('metadata'),
          revision.read<int>('id'),
          revision.read<int>('created_at'),
          revision.read<int>('project_file_id'),
        ],
      );
    }
  }
  // A copied file must always have a readable current revision; the same
  // statement in [migrateToV58] also covers run files.
  await db.customStatement(
    'INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,'
    'size_bytes,content_hash,mime_type,actor,origin_run_id,metadata,created_at) '
    'SELECT w.id,w.current_revision,w.storage_path,w.size_bytes,w.content_hash,'
    'w.mime_type,\'migration\',w.origin_run_id,w.metadata,w.created_at '
    'FROM workspace_files w WHERE w.legacy_project_file_id IS NOT NULL '
    'AND NOT EXISTS (SELECT 1 FROM workspace_file_revisions r '
    'WHERE r.file_id = w.id AND r.revision_number = w.current_revision)',
  );
}

Future<bool> _mapped(AppDatabase db, String column, int id) async =>
    await db
        .customSelect(
          'SELECT 1 FROM workspace_files WHERE $column = ? LIMIT 1',
          variables: [Variable(id)],
        )
        .getSingleOrNull() !=
    null;

Future<bool> _revisionMapped(AppDatabase db, String column, int id) async =>
    await db
        .customSelect(
          'SELECT 1 FROM workspace_file_revisions WHERE $column = ? LIMIT 1',
          variables: [Variable(id)],
        )
        .getSingleOrNull() !=
    null;

Future<String> _uniquePath(
  AppDatabase db,
  String scope,
  int ownerId,
  String wanted, {
  required bool deleted,
}) async {
  if (deleted) return wanted;
  final slash = wanted.lastIndexOf('/');
  final dot = wanted.lastIndexOf('.');
  final stem = dot > slash ? wanted.substring(0, dot) : wanted;
  final extension = dot > slash ? wanted.substring(dot) : '';
  var path = wanted;
  var suffix = 2;
  while (await db
          .customSelect(
            'SELECT 1 FROM workspace_files WHERE scope = ? AND '
            '${scope == 'project' ? 'project_id' : 'conversation_id'} = ? AND '
            'path = ? AND is_deleted = 0 LIMIT 1',
            variables: [Variable(scope), Variable(ownerId), Variable(path)],
          )
          .getSingleOrNull() !=
      null) {
    path = '$stem ($suffix)$extension';
    suffix++;
  }
  return path;
}

String _projectPath(String name, String? metadata) {
  if (metadata != null) {
    final Object? decoded;
    try {
      decoded = jsonDecode(metadata);
    } on FormatException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeStorageMetadataDegraded,
        fields: {'source': LogValue.token('project_file')},
      );
      return _safePath(name);
    }
    if (decoded is Map<String, dynamic>) {
      final candidate = decoded['relativePath'] ?? decoded['folderPath'];
      if (candidate is String && candidate.isNotEmpty) {
        return _safePath('$candidate/$name');
      }
    }
  }
  return _safePath(name);
}

String _runPath(QueryRow file) {
  final name = _safePath(file.read<String>('file_name')).split('/').last;
  final metadata = file.read<String?>('metadata');
  if (metadata != null) {
    try {
      final decoded = jsonDecode(metadata);
      if (decoded is Map && decoded['source'] == 'initial') {
        return 'attachments/$name';
      }
    } on FormatException {
      AppLogger.instance.event(
        LogEvents.agentRuntimeStorageMetadataDegraded,
        fields: {'source': LogValue.token('run_file')},
      );
      // An old free-form metadata value is kept in its row and ignored for routing.
    }
  }
  final runId = file.read<int>('run_id');
  final syncId = file.read<String?>('run_sync_id') ?? 'local-$runId';
  final date = DateTime.fromMillisecondsSinceEpoch(
    file.read<int>('run_created_at') * 1000,
    isUtc: true,
  ).toIso8601String().substring(0, 10);
  return 'runs/$date-${syncId.substring(0, syncId.length < 8 ? syncId.length : 8)}/$name';
}

String _safePath(String path) {
  final parts = path
      .replaceAll('\\', '/')
      .split('/')
      .where((part) => part.isNotEmpty && part != '.')
      .toList();
  if (parts.isEmpty || parts.contains('..')) {
    throw const FormatException('legacy_workspace_path_invalid');
  }
  return parts.join('/');
}
