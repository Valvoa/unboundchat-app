// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/utils/app_directories.dart';
import '../../../services/sync/runtime_v2_sync_revision.dart';
import '../../workspace/data/workspace_storage_paths.dart';
import '../../workspace/domain/workspace_path.dart';

/// Ledger key whose completion switches `/project` to `WorkspaceFiles`.
const workspaceProjectFilesMigrationKey = 'workspace_project_files_v1';

/// A legacy project-file write that cannot land in the `/project` workspace.
///
/// Thrown inside the legacy write's transaction, so the legacy row rolls back
/// with it.
enum ProjectWorkspaceConflict { targetExists, invalidName }

/// See [ProjectWorkspaceConflict].
class ProjectWorkspaceConflictException implements Exception {
  const ProjectWorkspaceConflictException(this.conflict);

  final ProjectWorkspaceConflict conflict;
}

/// Bytes a legacy write copied into workspace storage ahead of its transaction.
///
/// See [ProjectWorkspaceMirror.prepare].
class PreparedProjectBlob {
  const PreparedProjectBlob._(
    this.fileUuid,
    this.blob, {
    WorkspaceStoragePaths? storage,
    this.expectedRevision,
    this.expectedStoragePath,
  }) : _storage = storage;
  final WorkspaceStoragePaths? _storage;
  final int? expectedRevision;
  final String? expectedStoragePath;

  /// The `/project` row the bytes belong to, existing or about to be created.
  final String fileUuid;

  /// The copy; null for a file too large for sync, which stays a pointer.
  final AdoptedWorkspaceBlob? blob;
}

/// Writes every legacy project-file change through to its `/project` row.
///
/// Runtime v2, the project Files tab and runtime sync read `WorkspaceFiles`
/// once `workspace_project_files_v1` completes; before that `/project` reads
/// the legacy tables. Each legacy write calls one of these methods inside its
/// own transaction, so the two stores cannot drift in either phase: the switch
/// finds every mapped row already current, and a legacy writer that is still
/// live afterwards (the Drive import) lands where the agent and the user look.
///
/// After the switch the workspace row is the source of truth: a new revision
/// continues from whichever side is ahead, and names are chosen and checked
/// against the workspace as well. A row is marked for sync only when it owns
/// its bytes in workspace storage, because sync cannot upload the old vault
/// pointers v58 created; a file too large for sync stays a local pointer.
class ProjectWorkspaceMirror {
  ProjectWorkspaceMirror(
    this._db,
    this._storage, {
    this.maxSyncBytes = defaultMaxSyncBytes,
  });

  /// The largest blob runtime sync uploads, and the store's own write limit.
  static const defaultMaxSyncBytes = 25 * 1024 * 1024;

  final AppDatabase _db;
  final Future<WorkspaceStoragePaths> Function() _storage;

  /// Files above this stay unsynced pointers into the legacy vault.
  final int maxSyncBytes;

  static const _uuid = Uuid();

  /// Whether `/project` already reads the workspace.
  Future<bool> switched() async {
    final row =
        await (_db.select(_db.appDataMigrations)..where(
              (t) => t.migrationKey.equals(workspaceProjectFilesMigrationKey),
            ))
            .getSingleOrNull();
    return row?.status == 'completed';
  }

  /// The `/project` row mapped from legacy file [legacyFileId].
  Future<WorkspaceFile?> mapped(int legacyFileId) =>
      (_db.select(_db.workspaceFiles)
            ..where((t) => t.legacyProjectFileId.equals(legacyFileId)))
          .getSingleOrNull();

  /// The revision the next legacy overwrite of [file] takes.
  Future<int> nextRevision(ProjectFile file) async {
    final row = await mapped(file.id);
    return math.max(file.currentRevision, row?.currentRevision ?? 0) + 1;
  }

  /// A name for a new legacy file in [projectId].
  ///
  /// After the switch the name must also be free in `/project`, or the new
  /// row would take a different path than the name its writer reports.
  Future<String> nameForNewFile(int projectId, String name) async {
    if (!await switched()) return name;
    final fitted = _fitName(name);
    for (var suffix = 1; ; suffix++) {
      final candidate = suffix == 1 ? fitted : _numbered(fitted, suffix);
      final legacyTaken =
          await (_db.select(_db.projectFiles)
                ..where(
                  (t) =>
                      t.projectId.equals(projectId) &
                      t.fileName.equals(candidate) &
                      t.isDeleted.equals(false),
                )
                ..limit(1))
              .getSingleOrNull();
      if (legacyTaken == null && !await _taken(projectId, candidate)) {
        return candidate;
      }
    }
  }

  /// Whether a live root `/project` file already has [name].
  Future<bool> nameTaken(int projectId, String name) =>
      _taken(projectId, _fitName(name));

  /// Copies the bytes of a legacy write at [sourcePath] into workspace
  /// storage, for legacy file [legacyFileId] or a new one when null.
  ///
  /// Runs before the write's transaction opens: a large file on slow storage
  /// must not hold every other database user while it copies. Pass the
  /// result to [created] or [contentChanged] inside the transaction, and to
  /// [discard] when the transaction fails.
  Future<PreparedProjectBlob> prepare({
    int? legacyFileId,
    required String sourcePath,
    required int sizeBytes,
  }) async {
    final row = legacyFileId == null ? null : await mapped(legacyFileId);
    final fileUuid = row?.fileUuid ?? _uuid.v4();
    if (sizeBytes > maxSyncBytes) {
      return PreparedProjectBlob._(
        fileUuid,
        null,
        expectedRevision: row?.currentRevision,
        expectedStoragePath: row?.storagePath,
      );
    }
    final storage = await _storage();
    storage.bindPublicationDatabase(_db);
    final blob = await storage.adoptLegacyBytes(
      fileUuid: fileUuid,
      source: sourcePath,
      allowedRoot: await AppDirectories.getProjectVaultsDirectory(
        identity: _db.localDataIdentity,
      ),
    );
    return PreparedProjectBlob._(
      fileUuid,
      blob,
      storage: storage,
      expectedRevision: row?.currentRevision,
      expectedStoragePath: row?.storagePath,
    );
  }

  /// Prepares a still-absolute current pointer before a rename/restore SQL CAS.
  Future<PreparedProjectBlob?> preparePointer(ProjectFile file) async {
    final row = await mapped(file.id);
    if (row == null ||
        !p.isAbsolute(row.storagePath) ||
        row.sizeBytes > maxSyncBytes) {
      return null;
    }
    return prepare(
      legacyFileId: file.id,
      sourcePath: row.storagePath,
      sizeBytes: row.sizeBytes,
    );
  }

  /// Deletes a [prepare]d copy that no row came to reference.
  Future<void> discard(
    PreparedProjectBlob prepared, {
    bool preservePrimaryFailure = false,
  }) async {
    final blob = prepared.blob;
    if (blob != null) {
      await prepared._storage!.rejectPublication(
        blob.locator,
        preservePrimaryFailure: preservePrimaryFailure,
      );
    }
  }

  /// Joins the descriptor owner after the legacy+workspace SQL commit.
  Future<void> finish(PreparedProjectBlob prepared) async {
    final blob = prepared.blob;
    if (blob == null) return;
    await prepared._storage!.finishPublication(blob.locator);
  }

  /// Maps a legacy file inserted with its first [revision], using the bytes
  /// [prepared] copied for it.
  Future<void> created(
    ProjectFile file,
    ProjectFileRevision revision,
    PreparedProjectBlob prepared,
  ) async {
    if (await mapped(file.id) != null) {
      throw StateError('Project file mapping changed.');
    }
    final path = await _uniquePath(file.projectId, _fitName(file.fileName));
    final fileUuid = prepared.fileUuid;
    final blob = prepared.blob;
    final id = await _db
        .into(_db.workspaceFiles)
        .insert(
          WorkspaceFilesCompanion.insert(
            fileUuid: fileUuid,
            scope: 'project',
            projectId: Value(file.projectId),
            path: path,
            name: path.split('/').last,
            mimeType: Value(_mime(file.mimeType)),
            kind: file.kind.name,
            sizeBytes: blob?.sizeBytes ?? file.fileSize,
            contentHash: Value(blob?.contentHash ?? file.contentHash),
            storagePath: blob?.locator ?? file.filePath,
            extractedText: Value(file.extractedText),
            currentRevision: Value(revision.revisionNumber),
            origin: _origin(revision.createdBy),
            originRunId: Value(revision.agentRunId),
            metadata: Value(file.metadata),
            legacyProjectFileId: Value(file.id),
            createdAt: Value(file.createdAt),
            updatedAt: Value(file.updatedAt),
            syncId: Value(file.syncId ?? fileUuid),
            pendingSync: Value(blob != null),
          ),
        );
    await _insertRevision(id, revision, blob);
    if (blob != null) await prepared._storage!.consumePublication(blob.locator);
  }

  /// Mirrors a new legacy [revision] of [file], and its rename when
  /// [renamed], using the bytes [prepared] copied for it.
  Future<void> contentChanged(
    ProjectFile file,
    ProjectFileRevision revision, {
    required bool renamed,
    required PreparedProjectBlob prepared,
  }) async {
    final row = await mapped(file.id);
    if (row == null) {
      await created(file, revision, prepared);
      return;
    }
    // The file was mapped after the bytes were copied for a new row.
    if (row.fileUuid != prepared.fileUuid ||
        row.currentRevision != prepared.expectedRevision ||
        row.storagePath != prepared.expectedStoragePath) {
      throw StateError('Project file revision changed.');
    }
    final path = renamed
        ? _sibling(row.path, _fitName(file.fileName))
        : row.path;
    if ((renamed || row.isDeleted) &&
        await _taken(file.projectId, path, except: row.id)) {
      throw const ProjectWorkspaceConflictException(
        ProjectWorkspaceConflict.targetExists,
      );
    }
    final blob = prepared.blob;
    await (_db.update(
      _db.workspaceFiles,
    )..where((t) => t.id.equals(row.id))).write(
      runtimeV2Edit(
        WorkspaceFilesCompanion(
          path: Value(path),
          name: Value(path.split('/').last),
          mimeType: Value(_mime(file.mimeType)),
          kind: Value(file.kind.name),
          sizeBytes: Value(blob?.sizeBytes ?? file.fileSize),
          contentHash: Value(blob?.contentHash ?? file.contentHash),
          storagePath: Value(blob?.locator ?? file.filePath),
          extractedText: Value(file.extractedText),
          currentRevision: Value(revision.revisionNumber),
          origin: Value(_origin(revision.createdBy)),
          originRunId: Value(revision.agentRunId),
          metadata: Value(file.metadata),
          updatedAt: Value(file.updatedAt),
          deletedAt: const Value(null),
          deletedBy: const Value(null),
          isDeleted: const Value(false),
          pendingSync: Value(blob != null),
        ),
      ),
    );
    await _insertRevision(row.id, revision, blob);
    if (blob != null) await prepared._storage!.consumePublication(blob.locator);
  }

  /// Mirrors a legacy rename of [file].
  Future<void> renamed(
    ProjectFile file, {
    PreparedProjectBlob? prepared,
  }) async {
    final row = await mapped(file.id);
    if (row == null) return;
    final path = _sibling(row.path, _fitName(file.fileName));
    if (!row.isDeleted && await _taken(file.projectId, path, except: row.id)) {
      throw const ProjectWorkspaceConflictException(
        ProjectWorkspaceConflict.targetExists,
      );
    }
    await _touch(
      row,
      WorkspaceFilesCompanion(
        path: Value(path),
        name: Value(path.split('/').last),
        updatedAt: Value(file.updatedAt),
      ),
      prepared: prepared,
    );
  }

  /// Mirrors a legacy tombstone of [file].
  Future<void> tombstoned(ProjectFile file) async {
    final row = await mapped(file.id);
    if (row == null || row.isDeleted) return;
    final at = file.deletedAt ?? file.updatedAt;
    await _touch(
      row,
      WorkspaceFilesCompanion(
        isDeleted: const Value(true),
        deletedAt: Value(at),
        deletedBy: Value(file.deletedBy),
        updatedAt: Value(at),
      ),
    );
  }

  /// Whether restoring [file] would put a second live file at its path.
  Future<bool> restoreConflicts(ProjectFile file) async {
    final row = await mapped(file.id);
    return row != null &&
        row.isDeleted &&
        await _taken(file.projectId, row.path, except: row.id);
  }

  /// Mirrors a legacy restore of [file].
  Future<void> restored(
    ProjectFile file, {
    PreparedProjectBlob? prepared,
  }) async {
    final row = await mapped(file.id);
    if (row == null || !row.isDeleted) return;
    if (await _taken(file.projectId, row.path, except: row.id)) {
      throw const ProjectWorkspaceConflictException(
        ProjectWorkspaceConflict.targetExists,
      );
    }
    await _touch(
      row,
      WorkspaceFilesCompanion(
        isDeleted: const Value(false),
        deletedAt: const Value(null),
        deletedBy: const Value(null),
        updatedAt: Value(file.updatedAt),
      ),
      prepared: prepared,
    );
  }

  /// Deletes every live `/project` file of a deleted project, not only the
  /// mapped ones: the project's files go with it.
  Future<void> projectDeleted(int projectId, DateTime at) async {
    await (_db.update(_db.workspaceFiles)..where(
          (t) =>
              t.scope.equals('project') &
              t.projectId.equals(projectId) &
              t.isDeleted.equals(false),
        ))
        .write(
          runtimeV2Edit(
            WorkspaceFilesCompanion(
              isDeleted: const Value(true),
              deletedAt: Value(at),
              deletedBy: const Value('user'),
              updatedAt: Value(at),
              pendingSync: const Value(true),
            ),
          ),
        );
  }

  /// Applies [change] to [row] as one more local revision, and marks it for
  /// sync once the result can be uploaded. A pointer row that stays or
  /// becomes live adopts its vault bytes first.
  Future<void> _touch(
    WorkspaceFile row,
    WorkspaceFilesCompanion change, {
    PreparedProjectBlob? prepared,
  }) async {
    var next = change;
    final deleted = change.isDeleted.present
        ? change.isDeleted.value
        : row.isDeleted;
    var syncable = deleted || !p.isAbsolute(row.storagePath);
    final blob = prepared?.blob;
    if (blob != null) {
      if (row.fileUuid != prepared!.fileUuid ||
          row.currentRevision != prepared.expectedRevision ||
          row.storagePath != prepared.expectedStoragePath) {
        throw StateError('Project file revision changed.');
      }
      next = next.copyWith(
        storagePath: Value(blob.locator),
        sizeBytes: Value(blob.sizeBytes),
        contentHash: Value(blob.contentHash),
      );
      syncable = true;
      await (_db.update(_db.workspaceFileRevisions)..where(
            (t) =>
                t.fileId.equals(row.id) &
                t.revisionNumber.equals(row.currentRevision) &
                t.storagePath.equals(row.storagePath),
          ))
          .write(
            WorkspaceFileRevisionsCompanion(
              storagePath: Value(blob.locator),
              sizeBytes: Value(blob.sizeBytes),
              contentHash: Value(blob.contentHash),
            ),
          );
    }
    await (_db.update(_db.workspaceFiles)..where((t) => t.id.equals(row.id)))
        .write(runtimeV2Edit(next.copyWith(pendingSync: Value(syncable))));
    if (blob != null) {
      await prepared!._storage!.consumePublication(blob.locator);
    }
  }

  Future<void> _insertRevision(
    int fileId,
    ProjectFileRevision revision,
    AdoptedWorkspaceBlob? blob,
  ) => _db
      .into(_db.workspaceFileRevisions)
      .insert(
        WorkspaceFileRevisionsCompanion.insert(
          fileId: fileId,
          revisionNumber: revision.revisionNumber,
          storagePath: blob?.locator ?? revision.filePath,
          sizeBytes: blob?.sizeBytes ?? revision.fileSize,
          contentHash: Value(blob?.contentHash ?? revision.contentHash),
          mimeType: Value(_mime(revision.mimeType)),
          actor: _origin(revision.createdBy),
          originRunId: Value(revision.agentRunId),
          metadata: Value(revision.metadata),
          legacyProjectFileRevisionId: Value(revision.id),
          createdAt: Value(revision.createdAt),
        ),
      );

  Future<bool> _taken(int projectId, String path, {int? except}) async {
    final rows =
        await (_db.select(_db.workspaceFiles)..where(
              (t) =>
                  t.scope.equals('project') &
                  t.projectId.equals(projectId) &
                  t.path.equals(path) &
                  t.isDeleted.equals(false),
            ))
            .get();
    return rows.any((row) => row.id != except);
  }

  // Numbers a duplicate `name (2).ext`, as the v58 mapping does.
  Future<String> _uniquePath(int projectId, String wanted) async {
    for (var suffix = 1; ; suffix++) {
      final candidate = suffix == 1 ? wanted : _numbered(wanted, suffix);
      if (!await _taken(projectId, candidate)) return candidate;
    }
  }

  static String _numbered(String path, int suffix) {
    final slash = path.lastIndexOf('/');
    final dot = path.lastIndexOf('.');
    final stem = dot > slash + 1 ? path.substring(0, dot) : path;
    final extension = dot > slash + 1 ? path.substring(dot) : '';
    return '$stem ($suffix)$extension';
  }

  static String _sibling(String path, String name) {
    final slash = path.lastIndexOf('/');
    return slash < 0 ? name : '${path.substring(0, slash + 1)}$name';
  }

  /// A legacy name as a valid single `/project` path segment.
  ///
  /// Legacy names are sanitised but can still be `.`/`..` or exceed the
  /// workspace's 255-byte segment limit.
  static String _fitName(String name) {
    var fitted = name.trim();
    if (fitted.isEmpty || fitted == '.' || fitted == '..') {
      throw const ProjectWorkspaceConflictException(
        ProjectWorkspaceConflict.invalidName,
      );
    }
    // 240 of the 255 bytes leave room for a ' (n)' suffix.
    final extension = p.extension(fitted);
    var stem = fitted.substring(0, fitted.length - extension.length);
    while (utf8.encode('$stem$extension').length > 240 && stem.isNotEmpty) {
      stem = String.fromCharCodes(stem.runes.take(stem.runes.length - 1));
    }
    fitted = '$stem$extension';
    final parsed = WorkspacePath.tryParse('/project/$fitted');
    if (parsed == null || parsed.relative != fitted) {
      throw const ProjectWorkspaceConflictException(
        ProjectWorkspaceConflict.invalidName,
      );
    }
    return fitted;
  }

  static String? _mime(String? value) =>
      value == null || value.length > 127 ? null : value;

  static String _origin(String createdBy) =>
      createdBy == 'agent' ? 'agent' : 'user';
}

/// Resolves the workspace storage the default `workspaceFileStoreProvider`
/// uses for [db], once.
Future<WorkspaceStoragePaths> Function() defaultWorkspaceStorage(
  AppDatabase db,
) {
  Future<WorkspaceStoragePaths>? resolved;
  return () =>
      resolved ??= WorkspaceStoragePaths.forIdentity(db.localDataIdentity);
}
