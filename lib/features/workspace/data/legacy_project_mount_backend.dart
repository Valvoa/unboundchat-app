// SPDX-License-Identifier: MIT
import 'dart:typed_data';

import 'package:drift/drift.dart' show Variable, QueryRow;

import '../../../core/database/database.dart';
import '../../../core/errors/exceptions.dart';
import '../../projects/data/repositories/project_repository.dart';
import '../domain/workspace_file_store.dart';
import '../domain/workspace_path.dart';
import 'workspace_text_reader.dart';

/// Adapter used until the project-file migration has completed.
/// Exposes existing project files through the project workspace mount.
class LegacyProjectMountBackend {
  LegacyProjectMountBackend(this.repository);
  final ProjectRepository repository;
  static const _reader = WorkspaceTextReader();

  void _check(WorkspacePath path) {
    if (path.mount != WorkspaceMount.project || path.relative.contains('/')) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
  }

  WorkspaceEntry entry(ProjectFile file) => WorkspaceEntry(
    fileUuid: file.syncId ?? 'legacy-project-${file.id}',
    path: WorkspacePath.parse('/project/${file.fileName}'),
    kind: WorkspaceEntryKind.file,
    mimeType: file.mimeType,
    sizeBytes: file.fileSize,
    revision: file.currentRevision,
    contentHash: file.contentHash,
    updatedAt: file.updatedAt,
  );

  Future<ProjectFile?> find(
    int projectId,
    WorkspacePath path, {
    bool includeCachedText = false,
  }) async {
    _check(path);
    if (path.relative.isEmpty) return null;
    return repository.findWorkspaceFileByName(
      projectId: projectId,
      fileName: path.name,
      includeCachedText: includeCachedText,
    );
  }

  Future<List<WorkspaceEntry>> list(
    int projectId,
    WorkspacePath dir, {
    int? limit,
  }) async {
    if (dir.relative.isNotEmpty) return const [];
    return (await repository.getWorkspaceFiles(
      projectId,
      limit: limit,
    )).map(entry).toList();
  }

  /// Flat legacy mounts use the same bounded cursor order as native folders.
  Future<WorkspaceFolderPage> folderPage(
    AppDatabase db,
    int projectId,
    WorkspacePath dir, {
    WorkspaceFolderCursor? after,
    required int limit,
  }) async {
    _check(dir);
    if (limit < 1 || limit > 500) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (dir.relative.isNotEmpty) return const WorkspaceFolderPage(entries: []);
    final unicode = await db
        .customSelect(
          "SELECT 1 FROM project_files WHERE project_id = ? AND is_deleted = 0 AND file_name GLOB '*[^ -~]*' LIMIT 1",
          variables: [Variable(projectId)],
          readsFrom: {db.projectFiles},
        )
        .getSingleOrNull();
    if (unicode != null) {
      return selectUnicodeWorkspaceFolderPage(
        after: after,
        limit: limit,
        readChunk: (cursor) async => [
          for (final row
              in await db
                  .customSelect(
                    'SELECT id, sync_id, file_name, mime_type, file_size, current_revision, '
                    'content_hash, updated_at FROM project_files WHERE project_id = ? AND is_deleted = 0 '
                    '${cursor == null ? '' : 'AND file_name > ? COLLATE BINARY '}'
                    'ORDER BY file_name COLLATE BINARY LIMIT 500',
                    variables: [
                      Variable(projectId),
                      if (cursor != null) Variable(cursor),
                    ],
                    readsFrom: {db.projectFiles},
                  )
                  .get())
            _folderEntry(row),
        ],
      );
    }
    final rows = await db
        .customSelect(
          'SELECT id, sync_id, file_name, mime_type, file_size, current_revision, '
          'content_hash, updated_at FROM project_files WHERE project_id = ? AND is_deleted = 0 '
          '${after == null ? '' : 'AND (file_name COLLATE NOCASE, file_name COLLATE BINARY) > (?, ?) '}'
          'ORDER BY file_name COLLATE NOCASE, file_name COLLATE BINARY LIMIT ?',
          variables: [
            Variable(projectId),
            if (after != null) ...[Variable(after.name), Variable(after.path)],
            Variable(limit + 1),
          ],
          readsFrom: {db.projectFiles},
        )
        .get();
    final entries = [for (final row in rows.take(limit)) _folderEntry(row)];
    final last = entries.lastOrNull;
    return WorkspaceFolderPage(
      entries: entries,
      next: rows.length > limit && last != null
          ? WorkspaceFolderCursor(
              directory: false,
              name: last.path.name,
              path: last.path.relative,
            )
          : null,
    );
  }

  WorkspaceEntry _folderEntry(QueryRow row) => WorkspaceEntry(
    fileUuid:
        row.readNullable<String>('sync_id') ??
        'legacy-project-${row.read<int>('id')}',
    path: WorkspacePath.parse('/project/${row.read<String>('file_name')}'),
    kind: WorkspaceEntryKind.file,
    mimeType: row.readNullable<String>('mime_type'),
    sizeBytes: row.read<int>('file_size'),
    revision: row.read<int>('current_revision'),
    contentHash: row.readNullable<String>('content_hash'),
    updatedAt: row.read<DateTime>('updated_at'),
  );

  Future<WorkspaceTextPage> readText(
    int projectId,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    void Function()? checkCurrent,
    Future<void>? cancellationSignal,
  }) async {
    final file = await find(projectId, path, includeCachedText: true);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return _reader.read(
      entry(file),
      await repository.validatedProjectFilePath(file.filePath),
      offset: offset,
      limit: limit,
      cachedText: file.extractedText,
      checkCurrent: checkCurrent,
      cancellationSignal: cancellationSignal,
    );
  }

  Future<Uint8List> readBytes(
    int projectId,
    WorkspacePath path, {
    int maxBytes = WorkspaceTextReader.maxSourceBytes,
  }) async {
    final file = await find(projectId, path);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final bytes = await repository.readProjectFileBytes(
      projectId: projectId,
      fileId: file.id,
      maxBytes: maxBytes,
    );
    if (bytes == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return Uint8List.fromList(bytes);
  }

  /// Delegates snapshot authority to the repository's exact original database.
  Future<WorkspaceByteSnapshot> readByteSnapshot(
    AppDatabase database,
    int projectId,
    WorkspacePath path, {
    required int maxBytes,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    int? mappedFileId,
    void Function()? checkCurrent,
  }) {
    _check(path);
    return repository.readWorkspaceByteSnapshot(
      database: database,
      projectId: projectId,
      path: path,
      maxBytes: maxBytes,
      expectedFileUuid: expectedFileUuid,
      expectedRevision: expectedRevision,
      historicalRevision: historicalRevision,
      mappedFileId: mappedFileId,
      checkCurrent: checkCurrent,
    );
  }

  /// Keeps authored current preview data separate from selected source bytes.
  Future<WorkspaceStoredPreview?> readStoredPreview(
    AppDatabase database,
    int projectId,
    WorkspaceByteSnapshot snapshot, {
    int? mappedFileId,
    void Function()? checkCurrent,
  }) {
    _check(snapshot.entry.path);
    return repository.readWorkspaceStoredPreview(
      database: database,
      projectId: projectId,
      snapshot: snapshot,
      mappedFileId: mappedFileId,
      checkCurrent: checkCurrent,
    );
  }

  Future<WorkspaceEntry> write(
    int projectId,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    int? expectedRevision,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? originRunId,
    String? text,
  }) async {
    _check(path);
    final existing = await find(projectId, path);
    if (expectedRevision != null &&
        existing?.currentRevision != expectedRevision) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: existing?.currentRevision,
      );
    }
    expectation.check(
      currentUuid: existing == null ? null : entry(existing).fileUuid,
      currentRevision: existing?.currentRevision,
    );
    final mode = existing == null
        ? ProjectVaultWriteMode.create
        : ProjectVaultWriteMode.overwrite;
    final file = text == null
        ? await repository.writeBinaryFile(
            projectId: projectId,
            fileName: path.name,
            bytes: bytes,
            mode: mode,
            fileId: existing?.id,
            mimeType: mimeType,
            expectedRevision: expectedRevision,
            expectation: expectation,
            createdBy: actor.name,
            agentRunId: originRunId,
          )
        : await repository.writeTextFile(
            projectId: projectId,
            fileName: path.name,
            content: text,
            mode: mode,
            fileId: existing?.id,
            mimeType: mimeType,
            expectedRevision: expectedRevision,
            expectation: expectation,
            createdBy: actor.name,
            agentRunId: originRunId,
          );
    return entry(file);
  }

  Future<WorkspaceEntry> move(
    int projectId,
    WorkspacePath from,
    WorkspacePath to,
  ) async {
    final file = await find(projectId, from);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    _check(to);
    final moved = await repository.moveFile(
      projectId: projectId,
      fileId: file.id,
      newFileName: to.name,
      expectedRevision: file.currentRevision,
    );
    if (moved == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return entry(moved);
  }

  Future<WorkspaceEntry> copy(
    int projectId,
    WorkspacePath from,
    WorkspacePath to,
    WorkspaceActor actor,
  ) async {
    final file = await find(projectId, from);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    _check(to);
    return entry(
      await repository.copyFile(
        projectId: projectId,
        sourceFileId: file.id,
        targetFileName: to.name,
        sourceExpectedRevision: file.currentRevision,
        createdBy: actor.name,
      ),
    );
  }

  Future<bool> delete(
    int projectId,
    WorkspacePath path,
    WorkspaceActor actor, {
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
  }) async {
    _check(path);
    return repository.tombstoneNamedFile(
      projectId: projectId,
      fileName: path.name,
      expectation: expectation,
      deletedBy: actor.name,
    );
  }

  Future<List<WorkspaceRevision>> revisions(
    int projectId,
    WorkspacePath path,
  ) async {
    final file = await find(projectId, path);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final rows = await repository.getFileRevisions(
      projectId: projectId,
      fileId: file.id,
    );
    return rows
        .map(
          (row) => WorkspaceRevision(
            revision: row.revisionNumber,
            sizeBytes: row.fileSize,
            contentHash: row.contentHash,
            createdAt: row.createdAt,
            actor: WorkspaceActor.values.firstWhere(
              (actor) => actor.name == row.createdBy,
              orElse: () => WorkspaceActor.user,
            ),
            originRunId: row.agentRunId,
          ),
        )
        .toList();
  }

  Future<Uint8List> readRevision(
    int projectId,
    WorkspacePath path,
    int revision,
  ) async {
    final file = await find(projectId, path);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final bytes = await repository.readProjectFileRevisionBytes(
      projectId: projectId,
      fileId: file.id,
      revisionNumber: revision,
    );
    if (bytes == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    return Uint8List.fromList(bytes);
  }
}
