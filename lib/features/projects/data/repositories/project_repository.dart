// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart' as crypto;
import 'package:drift/drift.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../../core/database/database.dart';
import '../../../../core/database/database_provider.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/storage/private_file_store.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/utils/app_directories.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/file/file_picker_service.dart';
import '../../../../services/file/stored_file_text_extractor.dart';
import '../../../../services/sync/runtime_v2_sync_revision.dart';
import '../../../workspace/data/workspace_storage_paths.dart';
import '../../../workspace/data/workspace_text_reader.dart';
import '../../../workspace/domain/workspace_file_store.dart';
import '../../../workspace/domain/workspace_path.dart';
import '../project_workspace_mirror.dart';

part 'project_file_publication.dart';
part 'project_file_snapshot.dart';

final projectRepositoryProvider = Provider<ProjectRepository>((ref) {
  final db = ref.watch(databaseProvider);
  final admission = ref.watch(localDataWorkAdmissionBarrierProvider);
  final generation = admission.graphGeneration;
  Future<WorkspaceStoragePaths>? storage;
  return ProjectRepository(
    db,
    workspaceStorage: () => storage ??= WorkspaceStoragePaths.forIdentity(
      db.localDataIdentity,
      admission: admission,
      admissionGeneration: generation,
    ),
  );
});

const projectFileExtractionStatusMetadataKey =
    storedFileExtractionStatusMetadataKey;

enum ProjectVaultWriteMode { create, overwrite }

enum ProjectFileExtractionStatus { extracted, empty, unsupported, failed }

enum ProjectFileOperationError {
  fileNotFound,
  invalidFileName,
  targetConflict,
  revisionConflict,
  pathIsolationFailed;

  String get storageValue {
    return switch (this) {
      ProjectFileOperationError.fileNotFound => 'file_not_found',
      ProjectFileOperationError.invalidFileName => 'invalid_file_name',
      ProjectFileOperationError.targetConflict => 'target_conflict',
      ProjectFileOperationError.revisionConflict => 'revision_conflict',
      ProjectFileOperationError.pathIsolationFailed => 'path_isolation_failed',
    };
  }
}

/// Signals a validated project file operation that could not be completed.
class ProjectFileOperationException with LoggableError implements Exception {
  const ProjectFileOperationException(this.type);

  final ProjectFileOperationError type;

  @override
  String get errorCode => switch (type) {
    ProjectFileOperationError.fileNotFound => AppErrorCode.projectFileNotFound,
    ProjectFileOperationError.invalidFileName =>
      AppErrorCode.projectFileInvalidName,
    ProjectFileOperationError.targetConflict =>
      AppErrorCode.projectFileTargetConflict,
    ProjectFileOperationError.revisionConflict =>
      AppErrorCode.projectFileRevisionConflict,
    ProjectFileOperationError.pathIsolationFailed =>
      AppErrorCode.projectFilePathIsolationFailed,
  };

  String get message {
    return switch (type) {
      ProjectFileOperationError.fileNotFound => 'Project file not found.',
      ProjectFileOperationError.invalidFileName => 'Invalid project file name.',
      ProjectFileOperationError.targetConflict =>
        'A project file with that name already exists.',
      ProjectFileOperationError.revisionConflict =>
        'Project file revision changed.',
      ProjectFileOperationError.pathIsolationFailed =>
        'Project file path is outside app-owned project storage.',
    };
  }

  @override
  String toString() => message;
}

/// Couples a project file with the revision created by an agent run.
class AgentRunProjectFileRevision {
  const AgentRunProjectFileRevision({
    required this.file,
    required this.revision,
  });

  final ProjectFile file;
  final ProjectFileRevision revision;
}

/// Persists projects and manages their versioned files in app-owned storage.
class ProjectRepository {
  /// [workspaceStorage] overrides where the `/project` write-through copies
  /// bytes; it must be the root the workspace store reads.
  ProjectRepository(
    this._db, {
    Future<WorkspaceStoragePaths> Function()? workspaceStorage,
    int maxSyncBytes = ProjectWorkspaceMirror.defaultMaxSyncBytes,
  }) : _workspaceStorageFactory =
           workspaceStorage ?? defaultWorkspaceStorage(_db) {
    _mirror = ProjectWorkspaceMirror(
      _db,
      _workspaceStorage,
      maxSyncBytes: maxSyncBytes,
    );
  }

  static const maxProjectFileSize = FilePickerService.maxProjectFileSize;

  final AppDatabase _db;
  late final ProjectWorkspaceMirror _mirror;
  final Future<WorkspaceStoragePaths> Function() _workspaceStorageFactory;
  Future<WorkspaceStoragePaths>? _resolvedWorkspaceStorage;

  // Admission, native publication, final CAS and the mirror retain one owner,
  // even when an injected resolver constructs a new instance on every call.
  Future<WorkspaceStoragePaths> _workspaceStorage() =>
      _resolvedWorkspaceStorage ??= _workspaceStorageFactory();

  Future<T> _runFileMutation<T>(Future<T> Function() action) async {
    final storage = await _workspaceStorage();
    return storage.runAdmitted(action);
  }

  /// Unknown native cleanup remains owned until this process retires.
  int get unsettledWorkspaceSnapshotCloses => _legacySnapshotCloseDebts.length;

  final List<_LegacySnapshotCloseDebt> _legacySnapshotCloseDebts = [];

  /// Captures legacy bytes under this repository's original graph authority.
  /// A mapped row additionally proves its actual project-file foreign key.
  Future<WorkspaceByteSnapshot> readWorkspaceByteSnapshot({
    required AppDatabase database,
    required int projectId,
    required WorkspacePath path,
    required int maxBytes,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    int? mappedFileId,
    void Function()? checkCurrent,
  }) => _readLegacyWorkspaceSnapshot(
    database,
    projectId,
    path,
    maxBytes,
    expectedFileUuid,
    expectedRevision,
    historicalRevision,
    mappedFileId,
    checkCurrent,
  );

  /// Reads a separate, unproved preview from the exact current legacy tuple.
  /// The selected byte observation grants no historical cache derivation.
  Future<WorkspaceStoredPreview?> readWorkspaceStoredPreview({
    required AppDatabase database,
    required int projectId,
    required WorkspaceByteSnapshot snapshot,
    int? mappedFileId,
    void Function()? checkCurrent,
  }) => _readLegacyStoredPreview(
    database,
    projectId,
    snapshot,
    mappedFileId,
    checkCurrent,
  );

  final _uuid = const Uuid();
  final _textExtractor = const StoredFileTextExtractor();

  Future<Project> createProject({
    required String name,
    String? description,
    String? icon,
  }) => _runFileMutation(() async {
    final trimmed = _safeProjectName(name);
    final now = DateTime.now();
    final id = await _db
        .into(_db.projects)
        .insert(
          ProjectsCompanion.insert(
            name: trimmed,
            description: Value(_emptyToNull(description)),
            icon: Value(_emptyToNull(icon)),
            createdAt: Value(now),
            updatedAt: Value(now),
            syncId: Value(_uuid.v4()),
            pendingSync: const Value(true),
          ),
        );
    return (await getProject(id, includeDeleted: true))!;
  });

  Future<Project?> getProject(int id, {bool includeDeleted = false}) {
    final query = _db.select(_db.projects)..where((t) => t.id.equals(id));
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query.getSingleOrNull();
  }

  Stream<Project?> watchProject(int id) {
    return (_db.select(_db.projects)
          ..where((t) => t.id.equals(id) & t.isDeleted.equals(false)))
        .watchSingleOrNull();
  }

  Future<List<Project>> getProjects() {
    return (_db.select(_db.projects)
          ..where((t) => t.isDeleted.equals(false))
          ..orderBy([
            (t) => OrderingTerm.desc(t.lastOpenedAt),
            (t) => OrderingTerm.desc(t.updatedAt),
            (t) => OrderingTerm.asc(t.name),
          ]))
        .get();
  }

  Stream<List<Project>> watchProjects() {
    return (_db.select(_db.projects)
          ..where((t) => t.isDeleted.equals(false))
          ..orderBy([
            (t) => OrderingTerm.desc(t.lastOpenedAt),
            (t) => OrderingTerm.desc(t.updatedAt),
            (t) => OrderingTerm.asc(t.name),
          ]))
        .watch();
  }

  Future<Project?> updateProject({
    required int id,
    String? name,
    String? description,
    String? icon,
  }) => _runFileMutation(() async {
    final project = await getProject(id);
    if (project == null) return null;
    await (_db.update(_db.projects)..where((t) => t.id.equals(id))).write(
      runtimeV2Edit(
        ProjectsCompanion(
          name: name == null
              ? const Value.absent()
              : Value(_safeProjectName(name)),
          description: description == null
              ? const Value.absent()
              : Value(_emptyToNull(description)),
          icon: icon == null ? const Value.absent() : Value(_emptyToNull(icon)),
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
        ),
      ),
    );
    return getProject(id);
  });

  Future<void> markOpened(int id) => _runFileMutation(() async {
    await (_db.update(_db.projects)..where((t) => t.id.equals(id))).write(
      ProjectsCompanion(lastOpenedAt: Value(DateTime.now())),
    );
  });

  /// Counts every live native or unmapped legacy file, including hidden files.
  Future<int> countFilesForDeletion(int id) =>
      _runFileMutation(() => _countFilesForDeletion(id));

  Future<int> _countFilesForDeletion(int id) async {
    final result = await _db
        .customSelect(
          '''SELECT
        (SELECT COUNT(*) FROM workspace_files
          WHERE scope = 'project' AND project_id = ? AND is_deleted = 0) +
        (SELECT COUNT(*) FROM project_files AS legacy
          WHERE legacy.project_id = ? AND legacy.is_deleted = 0
            AND NOT EXISTS (SELECT 1 FROM workspace_files AS mapped
              WHERE mapped.scope = 'project' AND mapped.project_id = ?
                AND mapped.legacy_project_file_id = legacy.id
                AND mapped.is_deleted = 0)) AS file_count''',
          variables: [Variable(id), Variable(id), Variable(id)],
        )
        .getSingle();
    return result.read<int>('file_count');
  }

  /// Deletes a project and detaches its chats in one admitted transaction.
  /// A changed confirmation count refuses before any row is modified.
  Future<bool> deleteProject(
    int id, {
    int? expectedFileCount,
  }) => _runFileMutation(() async {
    return _db.transaction(() async {
      final project = await getProject(id);
      if (project == null) return false;
      if (expectedFileCount != null &&
          await _countFilesForDeletion(id) != expectedFileCount) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      final now = DateTime.now();
      await _db.customUpdate(
        '''UPDATE conversations SET project_id = NULL, folder_id = NULL,
          updated_at = ?, pending_sync = 1, local_revision = local_revision + 1
          WHERE project_id = ?''',
        variables: [Variable(now), Variable(id)],
        updates: {_db.conversations},
        updateKind: UpdateKind.update,
      );
      await (_db.update(_db.projectFiles)
            ..where((t) => t.projectId.equals(id) & t.isDeleted.equals(false)))
          .write(
            ProjectFilesCompanion(
              isDeleted: const Value(true),
              deletedAt: Value(now),
              deletedBy: const Value('user'),
              updatedAt: Value(now),
            ),
          );
      await _mirror.projectDeleted(id, now);
      final updated =
          await (_db.update(_db.projects)..where((t) => t.id.equals(id))).write(
            runtimeV2Edit(
              ProjectsCompanion(
                isDeleted: const Value(true),
                updatedAt: Value(now),
                pendingSync: const Value(true),
              ),
            ),
          );
      return updated > 0;
    });
  });

  Future<List<ProjectFile>> getFiles(
    int projectId, {
    bool includeDeleted = false,
  }) {
    final query = _db.select(_db.projectFiles)
      ..where((t) => t.projectId.equals(projectId));
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    query.orderBy([
      (t) => OrderingTerm.asc(t.fileName),
      (t) => OrderingTerm.desc(t.updatedAt),
    ]);
    return query.get();
  }

  Stream<List<ProjectFile>> watchFiles(
    int projectId, {
    bool includeDeleted = false,
  }) {
    final query = _db.select(_db.projectFiles)
      ..where((t) => t.projectId.equals(projectId));
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    query.orderBy([
      (t) => OrderingTerm.asc(t.fileName),
      (t) => OrderingTerm.desc(t.updatedAt),
    ]);
    return query.watch();
  }

  Future<ProjectFile?> getFile({
    required int projectId,
    required int fileId,
    bool includeDeleted = false,
  }) {
    final query = _db.select(_db.projectFiles)
      ..where((t) => t.projectId.equals(projectId) & t.id.equals(fileId));
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query.getSingleOrNull();
  }

  Future<ProjectFile?> findFileByName({
    required int projectId,
    required String fileName,
    bool includeDeleted = false,
  }) {
    final safeName = _safeFileName(fileName);
    final query = _db.select(_db.projectFiles)
      ..where(
        (t) => t.projectId.equals(projectId) & t.fileName.equals(safeName),
      )
      ..limit(1);
    if (!includeDeleted) {
      query.where((t) => t.isDeleted.equals(false));
    }
    return query.getSingleOrNull();
  }

  /// Lists legacy workspace metadata without transferring extracted content.
  Future<List<ProjectFile>> getWorkspaceFiles(int projectId, {int? limit}) =>
      _workspaceFilesQuery(projectId, limit: limit).get();

  /// Watches bounded legacy metadata, optionally restricted to one flat path.
  Stream<List<ProjectFile>> watchWorkspaceFiles(
    int projectId, {
    required int limit,
    String? fileName,
  }) => _workspaceFilesQuery(
    projectId,
    fileName: fileName == null ? null : _safeFileName(fileName),
    limit: limit,
  ).watch();

  /// Resolves a native byte locator without hydrating the extraction cache.
  Future<ProjectFile?> getWorkspaceFile({
    required int projectId,
    required int fileId,
  }) => _workspaceFilesQuery(
    projectId,
    fileId: fileId,
    limit: 1,
  ).getSingleOrNull();

  /// Admits an explicit text cache in SQLite before transferring it to Dart.
  /// Metadata callers retain the default projection without cached content.
  Future<ProjectFile?> findWorkspaceFileByName({
    required int projectId,
    required String fileName,
    bool includeCachedText = false,
  }) => _workspaceFilesQuery(
    projectId,
    fileName: _safeFileName(fileName),
    includeCachedText: includeCachedText,
    limit: 1,
  ).getSingleOrNull();

  Selectable<ProjectFile> _workspaceFilesQuery(
    int projectId, {
    int? fileId,
    String? fileName,
    int? limit,
    bool includeCachedText = false,
  }) {
    final columns = _db.projectFiles.$columns
        .where(
          (column) =>
              column.name != 'extracted_text' && column.name != 'metadata',
        )
        .map((column) => column.name)
        .join(', ');
    final cache = includeCachedText
        ? 'CASE WHEN length(CAST(extracted_text AS BLOB)) <= ${WorkspaceTextReader.maxSourceBytes} THEN extracted_text ELSE NULL END'
        : 'NULL';
    final rejected = includeCachedText
        ? 'COALESCE(length(CAST(extracted_text AS BLOB)) > ${WorkspaceTextReader.maxSourceBytes}, 0)'
        : '0';
    final predicates = ['project_id = ?', 'is_deleted = 0'];
    final variables = <Variable>[Variable(projectId)];
    if (fileId != null) {
      predicates.add('id = ?');
      variables.add(Variable(fileId));
    }
    if (fileName != null) {
      predicates.add('file_name = ?');
      variables.add(Variable(fileName));
    }
    if (limit != null) variables.add(Variable(limit));
    return _db
        .customSelect(
          'SELECT $columns, NULL AS metadata, $cache AS extracted_text, $rejected AS cache_rejected '
          'FROM project_files WHERE ${predicates.join(' AND ')} '
          'ORDER BY file_name ASC, updated_at DESC${limit == null ? '' : ' LIMIT ?'}',
          variables: variables,
          readsFrom: {_db.projectFiles},
        )
        .map((row) {
          if (row.read<int>('cache_rejected') != 0) {
            throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
          }
          return _db.projectFiles.map(row.data);
        });
  }

  Future<ProjectFile> addFileFromPath({
    required Project project,
    required String sourcePath,
    required String fileName,
    String? mimeType,
    String createdBy = 'user',
    int? agentRunId,
  }) => _runFileMutation(() async {
    final source = File(sourcePath);
    if (!await source.exists()) {
      throw FileSystemException('Project source file not found', sourcePath);
    }
    final stat = await source.stat();
    if (stat.size > maxProjectFileSize) {
      throw const FileSystemException('Project file exceeds size limit');
    }

    final storage = await _workspaceStorage();
    storage.bindPublicationDatabase(_db);
    final safeName = _safeFileName(fileName);
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in source.openRead()) {
      if (bytes.length + chunk.length > maxProjectFileSize) {
        throw const FileSystemException('Project file exceeds size limit');
      }
      bytes.add(chunk);
    }
    final candidate = await storage.writeOwnedProject(
      rootId: _projectStorageId(project),
      fileUuid: _uuid.v4(),
      bytes: bytes.takeBytes(),
      extension: p.extension(safeName).replaceFirst('.', ''),
    );
    return storage.withProjectCandidate(
      candidate,
      () => _insertProjectFile(
        project: project,
        nativeStageLocator: candidate.locator,
        nativeFileUuid: candidate.fileUuid,
        filePath: candidate.file.path,
        fileName: safeName,
        mimeType: mimeType ?? lookupMimeType(safeName),
        kind: _kindForFile(safeName, mimeType ?? lookupMimeType(safeName)),
        createdBy: createdBy,
        agentRunId: agentRunId,
      ),
    );
  });

  Future<ProjectFile> writeTextFile({
    required int projectId,
    required String fileName,
    required String content,
    ProjectVaultWriteMode mode = ProjectVaultWriteMode.create,
    int? fileId,
    String? mimeType,
    int? expectedRevision,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    String createdBy = 'agent',
    int? agentRunId,
  }) => _runFileMutation(() async {
    if (content.length > 500000) {
      throw ArgumentError.value(content.length, 'content', 'Too large');
    }
    final project = await getProject(projectId);
    if (project == null) {
      throw ArgumentError.value(projectId, 'projectId', 'Project not found');
    }
    final safeName = _safeFileName(fileName);
    final resolvedMime = mimeType ?? lookupMimeType(safeName) ?? 'text/plain';

    if (mode == ProjectVaultWriteMode.overwrite) {
      final existing = fileId == null
          ? await findFileByName(projectId: projectId, fileName: safeName)
          : await getFile(projectId: projectId, fileId: fileId);
      if (existing == null) {
        throw ArgumentError.value(fileId ?? safeName, 'file', 'File not found');
      }
      if (expectedRevision != null &&
          existing.currentRevision != expectedRevision) {
        throw StateError('Project file revision changed.');
      }

      final nextRevision = await _mirror.nextRevision(existing);
      final storage = await _workspaceStorage();
      storage.bindPublicationDatabase(_db);
      final candidate = await storage.writeOwnedProject(
        rootId: _projectStorageId(project),
        fileUuid: existing.syncId ?? _uuid.v4(),
        bytes: utf8.encode(content),
        extension: p.extension(safeName).replaceFirst('.', ''),
      );
      final file = candidate.file;
      final updated = await storage.withProjectCandidate(
        candidate,
        () => _updateProjectFileWithRevision(
          file: existing,
          expectation: expectation,
          nativeStageLocator: candidate.locator,
          nativeFileUuid: candidate.fileUuid,
          newPath: file.path,
          fileName: safeName,
          mimeType: resolvedMime,
          kind: ProjectFileKind.artifact,
          revisionNumber: nextRevision,
          createdBy: createdBy,
          agentRunId: agentRunId,
        ),
      );
      await _touchProject(projectId);
      return updated;
    }

    final storage = await _workspaceStorage();
    storage.bindPublicationDatabase(_db);
    final candidate = await storage.writeOwnedProject(
      rootId: _projectStorageId(project),
      fileUuid: _uuid.v4(),
      bytes: utf8.encode(content),
      extension: p.extension(safeName).replaceFirst('.', ''),
    );
    final file = candidate.file;
    return storage.withProjectCandidate(
      candidate,
      () => _insertProjectFile(
        project: project,
        expectation: expectation,
        nativeStageLocator: candidate.locator,
        nativeFileUuid: candidate.fileUuid,
        filePath: file.path,
        fileName: safeName,
        mimeType: resolvedMime,
        kind: ProjectFileKind.artifact,
        createdBy: createdBy,
        agentRunId: agentRunId,
      ),
    );
  });

  Future<ProjectFile> writeBinaryFile({
    required int projectId,
    required String fileName,
    required List<int> bytes,
    ProjectVaultWriteMode mode = ProjectVaultWriteMode.create,
    int? fileId,
    String? mimeType,
    int? expectedRevision,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    String createdBy = 'agent',
    int? agentRunId,
    Map<String, dynamic>? metadata,
  }) => _runFileMutation(() async {
    if (bytes.length > maxProjectFileSize) {
      throw const FileSystemException('Project file exceeds size limit');
    }
    final project = await getProject(projectId);
    if (project == null) {
      throw ArgumentError.value(projectId, 'projectId', 'Project not found');
    }
    final safeName = _safeFileName(fileName);
    final resolvedMime = mimeType ?? lookupMimeType(safeName);

    if (mode == ProjectVaultWriteMode.overwrite) {
      final existing = fileId == null
          ? await findFileByName(projectId: projectId, fileName: safeName)
          : await getFile(projectId: projectId, fileId: fileId);
      if (existing == null) {
        throw ArgumentError.value(fileId ?? safeName, 'file', 'File not found');
      }
      if (expectedRevision != null &&
          existing.currentRevision != expectedRevision) {
        throw StateError('Project file revision changed.');
      }

      final nextRevision = await _mirror.nextRevision(existing);
      final storage = await _workspaceStorage();
      storage.bindPublicationDatabase(_db);
      final candidate = await storage.writeOwnedProject(
        rootId: _projectStorageId(project),
        fileUuid: existing.syncId ?? _uuid.v4(),
        bytes: bytes,
        extension: p.extension(safeName).replaceFirst('.', ''),
      );
      final file = candidate.file;
      final updated = await storage.withProjectCandidate(
        candidate,
        () => _updateProjectFileWithRevision(
          file: existing,
          expectation: expectation,
          nativeStageLocator: candidate.locator,
          nativeFileUuid: candidate.fileUuid,
          newPath: file.path,
          fileName: safeName,
          mimeType: resolvedMime,
          kind: _kindForFile(file.path, resolvedMime),
          revisionNumber: nextRevision,
          createdBy: createdBy,
          agentRunId: agentRunId,
          metadata: metadata,
        ),
      );
      await _touchProject(projectId);
      return updated;
    }

    final storage = await _workspaceStorage();
    storage.bindPublicationDatabase(_db);
    final candidate = await storage.writeOwnedProject(
      rootId: _projectStorageId(project),
      fileUuid: _uuid.v4(),
      bytes: bytes,
      extension: p.extension(safeName).replaceFirst('.', ''),
    );
    final file = candidate.file;
    return storage.withProjectCandidate(
      candidate,
      () => _insertProjectFile(
        project: project,
        expectation: expectation,
        nativeStageLocator: candidate.locator,
        nativeFileUuid: candidate.fileUuid,
        filePath: file.path,
        fileName: safeName,
        mimeType: resolvedMime,
        kind: _kindForFile(file.path, resolvedMime),
        createdBy: createdBy,
        agentRunId: agentRunId,
        metadata: metadata,
      ),
    );
  });

  Future<List<ProjectFileRevision>> getFileRevisions({
    required int projectId,
    required int fileId,
  }) async {
    final file = await getFile(projectId: projectId, fileId: fileId);
    if (file == null) return const [];
    return (_db.select(_db.projectFileRevisions)
          ..where((t) => t.projectFileId.equals(file.id))
          ..orderBy([(t) => OrderingTerm.asc(t.revisionNumber)]))
        .get();
  }

  Stream<List<AgentRunProjectFileRevision>> watchAgentRunFileRevisions(
    int runId,
  ) {
    final revisions = _db.projectFileRevisions;
    final files = _db.projectFiles;
    final query =
        _db.select(revisions).join([
            innerJoin(files, files.id.equalsExp(revisions.projectFileId)),
          ])
          ..where(revisions.agentRunId.equals(runId))
          // Only positive exact migration aliases remove a legacy duplicate.
          // Name/path resemblance never makes a revision interchangeable.
          ..where(
            const CustomExpression<bool>(
              'NOT EXISTS (SELECT 1 FROM workspace_file_revisions native '
              'JOIN workspace_files head ON head.id = native.file_id '
              'WHERE native.legacy_project_file_revision_id = project_file_revisions.id '
              'AND head.legacy_project_file_id = project_files.id '
              'AND native.origin_run_id = project_file_revisions.agent_run_id)',
            ),
          )
          ..orderBy([
            OrderingTerm.desc(revisions.createdAt),
            OrderingTerm.asc(files.fileName),
          ]);
    return query.watch().map((rows) {
      return rows
          .map(
            (row) => AgentRunProjectFileRevision(
              file: row.readTable(files),
              revision: row.readTable(revisions),
            ),
          )
          .toList(growable: false);
    });
  }

  Future<List<int>?> readProjectFileRevisionBytes({
    required int projectId,
    required int fileId,
    required int revisionNumber,
  }) => _runFileMutation(() async {
    final file = await getFile(projectId: projectId, fileId: fileId);
    if (file == null) return null;
    final revision =
        await (_db.select(_db.projectFileRevisions)..where(
              (t) =>
                  t.projectFileId.equals(file.id) &
                  t.revisionNumber.equals(revisionNumber),
            ))
            .getSingleOrNull();
    if (revision == null) return null;
    final storage = await _workspaceStorage();
    return storage.readValidatedBytes(
      await validatedProjectFilePath(revision.filePath),
      maxBytes: maxProjectFileSize,
    );
  });

  Future<ProjectFile?> renameFile({
    required int projectId,
    required int fileId,
    required String newFileName,
    int? expectedRevision,
  }) => _runFileMutation(() async {
    final file = await getFile(projectId: projectId, fileId: fileId);
    if (file == null) return null;
    if (expectedRevision != null && file.currentRevision != expectedRevision) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.revisionConflict,
      );
    }
    final safeName = _operationFileName(newFileName);
    if (safeName == null) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.invalidFileName,
      );
    }
    if (safeName == file.fileName) return file;
    final existing = await findFileByName(
      projectId: projectId,
      fileName: safeName,
    );
    if (existing != null && existing.id != fileId) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.targetConflict,
      );
    }
    final prepared = await _mirror.preparePointer(file);
    await _writeThrough(() async {
      await (_db.update(
        _db.projectFiles,
      )..where((t) => t.id.equals(fileId))).write(
        ProjectFilesCompanion(
          fileName: Value(safeName),
          updatedAt: Value(DateTime.now()),
          localRevision: Value(file.localRevision + 1),
        ),
      );
      await _mirror.renamed(
        (await getFile(projectId: projectId, fileId: fileId))!,
        prepared: prepared,
      );
    }, prepared: prepared);
    await _touchProject(projectId);
    return getFile(projectId: projectId, fileId: fileId);
  });

  Future<ProjectFile?> moveFile({
    required int projectId,
    required int fileId,
    required String newFileName,
    int? expectedRevision,
  }) {
    return renameFile(
      projectId: projectId,
      fileId: fileId,
      newFileName: newFileName,
      expectedRevision: expectedRevision,
    );
  }

  Future<ProjectFile> copyFile({
    required int projectId,
    required int sourceFileId,
    required String targetFileName,
    int? sourceExpectedRevision,
    int? overwriteTargetFileId,
    int? targetExpectedRevision,
    String createdBy = 'agent',
    int? agentRunId,
  }) => _runFileMutation(() async {
    final sourceFile = await getFile(
      projectId: projectId,
      fileId: sourceFileId,
    );
    if (sourceFile == null) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.fileNotFound,
      );
    }
    if (sourceExpectedRevision != null &&
        sourceFile.currentRevision != sourceExpectedRevision) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.revisionConflict,
      );
    }
    final safeName = _operationFileName(targetFileName);
    if (safeName == null) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.invalidFileName,
      );
    }
    final vaults = await AppDirectories.getProjectVaultsDirectory(
      identity: _db.localDataIdentity,
    );
    if (!await isPathInside(vaults, sourceFile.filePath)) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.pathIsolationFailed,
      );
    }
    final bytes = await File(sourceFile.filePath).readAsBytes();

    if (overwriteTargetFileId != null) {
      final target = await getFile(
        projectId: projectId,
        fileId: overwriteTargetFileId,
      );
      if (target == null) {
        throw const ProjectFileOperationException(
          ProjectFileOperationError.fileNotFound,
        );
      }
      if (target.id == sourceFile.id) {
        throw const ProjectFileOperationException(
          ProjectFileOperationError.targetConflict,
        );
      }
      if (targetExpectedRevision != null &&
          target.currentRevision != targetExpectedRevision) {
        throw const ProjectFileOperationException(
          ProjectFileOperationError.revisionConflict,
        );
      }
      final conflicting = await findFileByName(
        projectId: projectId,
        fileName: safeName,
      );
      if (conflicting != null && conflicting.id != target.id) {
        throw const ProjectFileOperationException(
          ProjectFileOperationError.targetConflict,
        );
      }
      try {
        return await writeBinaryFile(
          projectId: projectId,
          fileId: target.id,
          fileName: safeName,
          bytes: bytes,
          mode: ProjectVaultWriteMode.overwrite,
          mimeType: sourceFile.mimeType,
          expectedRevision: targetExpectedRevision,
          createdBy: createdBy,
          agentRunId: agentRunId,
          metadata: {
            ...decodeMetadata(sourceFile.metadata),
            'copied_from_file_id': sourceFile.syncId ?? sourceFile.id,
          },
        );
      } on StateError {
        throw const ProjectFileOperationException(
          ProjectFileOperationError.revisionConflict,
        );
      }
    }

    final existing = await findFileByName(
      projectId: projectId,
      fileName: safeName,
    );
    // After the switch a file the agent wrote exists only in `/project`.
    if (existing != null ||
        await _mirror.switched() &&
            await _translated(() => _mirror.nameTaken(projectId, safeName))) {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.targetConflict,
      );
    }
    try {
      return await writeBinaryFile(
        projectId: projectId,
        fileName: safeName,
        bytes: bytes,
        mode: ProjectVaultWriteMode.create,
        mimeType: sourceFile.mimeType,
        createdBy: createdBy,
        agentRunId: agentRunId,
        metadata: {
          ...decodeMetadata(sourceFile.metadata),
          'copied_from_file_id': sourceFile.syncId ?? sourceFile.id,
        },
      );
    } on StateError {
      throw const ProjectFileOperationException(
        ProjectFileOperationError.revisionConflict,
      );
    }
  });

  /// Conditionally removes a named file, including an expected absent no-op.
  /// The check and both stores' tombstones share the final SQL transaction.
  Future<bool> tombstoneNamedFile({
    required int projectId,
    required String fileName,
    required WorkspaceFileExpectation expectation,
    String deletedBy = 'user',
  }) => _runFileMutation(
    () => _writeThrough(() async {
      final file = await _checkWorkspaceExpectation(
        projectId,
        fileName,
        expectation,
      );
      if (file == null) return false;
      final now = DateTime.now();
      final updated =
          await (_db.update(
            _db.projectFiles,
          )..where((t) => t.id.equals(file.id))).write(
            ProjectFilesCompanion(
              isDeleted: const Value(true),
              deletedAt: Value(now),
              deletedBy: Value(_safeActor(deletedBy)),
              updatedAt: Value(now),
              localRevision: Value(file.localRevision + 1),
            ),
          );
      await _mirror.tombstoned(
        (await getFile(
          projectId: projectId,
          fileId: file.id,
          includeDeleted: true,
        ))!,
      );
      await _touchProject(projectId);
      return updated > 0;
    }),
  );

  Future<ProjectFile?> _checkWorkspaceExpectation(
    int projectId,
    String fileName,
    WorkspaceFileExpectation expectation,
  ) async {
    final current = await findFileByName(
      projectId: projectId,
      fileName: fileName,
    );
    expectation.check(
      currentUuid: current == null
          ? null
          : current.syncId ?? 'legacy-project-${current.id}',
      currentRevision: current?.currentRevision,
    );
    return current;
  }

  Future<bool> tombstoneFile({
    required int projectId,
    required int fileId,
    String deletedBy = 'user',
  }) => _runFileMutation(() async {
    final file = await getFile(projectId: projectId, fileId: fileId);
    if (file == null) return false;
    final now = DateTime.now();
    final updated = await _writeThrough(() async {
      final updated =
          await (_db.update(
            _db.projectFiles,
          )..where((t) => t.id.equals(fileId))).write(
            ProjectFilesCompanion(
              isDeleted: const Value(true),
              deletedAt: Value(now),
              deletedBy: Value(_safeActor(deletedBy)),
              updatedAt: Value(now),
              localRevision: Value(file.localRevision + 1),
            ),
          );
      await _mirror.tombstoned(
        (await getFile(
          projectId: projectId,
          fileId: fileId,
          includeDeleted: true,
        ))!,
      );
      return updated;
    });
    await _touchProject(projectId);
    return updated > 0;
  });

  Future<bool> restoreFile({required int projectId, required int fileId}) =>
      _runFileMutation(() async {
        final file = await getFile(
          projectId: projectId,
          fileId: fileId,
          includeDeleted: true,
        );
        if (file == null || !file.isDeleted) return false;
        // Another live file took this path in `/project` meanwhile.
        if (await _mirror.restoreConflicts(file)) return false;
        final prepared = await _mirror.preparePointer(file);
        final updated = await _writeThrough(() async {
          final updated =
              await (_db.update(
                _db.projectFiles,
              )..where((t) => t.id.equals(fileId))).write(
                ProjectFilesCompanion(
                  isDeleted: const Value(false),
                  deletedAt: const Value(null),
                  deletedBy: const Value(null),
                  updatedAt: Value(DateTime.now()),
                  localRevision: Value(file.localRevision + 1),
                ),
              );
          await _mirror.restored(
            (await getFile(projectId: projectId, fileId: fileId))!,
            prepared: prepared,
          );
          return updated;
        }, prepared: prepared);
        await _touchProject(projectId);
        return updated > 0;
      });

  Future<String?> readProjectFileText({
    required int projectId,
    required int fileId,
    int maxChars = 50000,
  }) => _runFileMutation(() async {
    final file = await getFile(projectId: projectId, fileId: fileId);
    if (file == null) return null;
    final physicalPath = await validatedProjectFilePath(file.filePath);
    final extracted = file.extractedText;
    if (extracted != null) {
      return extracted.length > maxChars
          ? extracted.substring(0, maxChars)
          : extracted;
    }
    if (!_isLikelyTextFile(file)) return null;
    final maxBytes = _maxReadBytes(maxChars);
    final storage = await _workspaceStorage();
    storage.checkReadCurrent();
    final chunks = File(physicalPath).openRead(0, maxBytes).map((chunk) {
      storage.checkReadCurrent();
      return chunk;
    });
    final text = await const Utf8Decoder(
      allowMalformed: true,
    ).bind(chunks).join();
    storage.checkReadCurrent();
    return text.length > maxChars ? text.substring(0, maxChars) : text;
  });

  Future<List<int>?> readProjectFileBytes({
    required int projectId,
    required int fileId,
    int maxBytes = maxProjectFileSize,
  }) => _runFileMutation(() async {
    final file = await getWorkspaceFile(projectId: projectId, fileId: fileId);
    if (file == null) return null;
    final storage = await _workspaceStorage();
    return storage.readValidatedBytes(
      await validatedProjectFilePath(file.filePath),
      maxBytes: maxBytes,
    );
  });

  /// Resolves a legacy project pointer with the captured partition authority.
  Future<String> validatedProjectFilePath(String source) async {
    final storage = await _workspaceStorage();
    storage.checkReadCurrent();
    final vaults = await AppDirectories.getProjectVaultsDirectory(
      identity: _db.localDataIdentity,
    );
    return storage.validatedLegacyPath(
      source: source,
      allowedRoot: vaults,
      identity: _db.localDataIdentity,
    );
  }

  ProjectFileExtractionStatus extractionStatusFor(ProjectFile file) {
    final metadataStatus = decodeMetadata(
      file.metadata,
    )[projectFileExtractionStatusMetadataKey]?.toString();
    for (final status in ProjectFileExtractionStatus.values) {
      if (status.name == metadataStatus) return status;
    }
    final text = file.extractedText;
    if (text != null) {
      return text.trim().isEmpty
          ? ProjectFileExtractionStatus.empty
          : ProjectFileExtractionStatus.extracted;
    }
    return ProjectFileExtractionStatus.unsupported;
  }

  Map<String, dynamic> decodeMetadata(String? metadata) {
    if (metadata == null || metadata.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(metadata);
      if (decoded is Map<String, dynamic>) {
        return Map<String, dynamic>.from(decoded);
      }
      if (decoded is Map) {
        return decoded.map((key, value) => MapEntry(key.toString(), value));
      }
    } catch (_) {
      return <String, dynamic>{};
    }
    return <String, dynamic>{};
  }

  Stream<int> watchConversationCount(int projectId) {
    return (_db.selectOnly(_db.conversations)
          ..addColumns([_db.conversations.id.count()])
          ..where(_db.conversations.projectId.equals(projectId))
          ..where(_db.conversations.isDeleted.equals(false)))
        .map((row) => row.read(_db.conversations.id.count()) ?? 0)
        .watchSingle();
  }

  Stream<int> watchFileCount(int projectId) {
    return (_db.selectOnly(_db.projectFiles)
          ..addColumns([_db.projectFiles.id.count()])
          ..where(_db.projectFiles.projectId.equals(projectId))
          ..where(_db.projectFiles.isDeleted.equals(false)))
        .map((row) => row.read(_db.projectFiles.id.count()) ?? 0)
        .watchSingle();
  }

  Future<bool> isPathInside(Directory root, String path) async {
    final rootPath = await _canonicalDirectoryPath(root);
    final filePath = await _canonicalFilePath(path);
    final normalizedRoot = _normalizeForCompare(rootPath);
    final normalizedFile = _normalizeForCompare(filePath);
    return normalizedFile == normalizedRoot ||
        normalizedFile.startsWith('$normalizedRoot${p.separator}');
  }

  Future<void> _touchProject(int projectId) {
    return (_db.update(
      _db.projects,
    )..where((t) => t.id.equals(projectId))).write(
      runtimeV2Edit(
        ProjectsCompanion(
          updatedAt: Value(DateTime.now()),
          pendingSync: const Value(true),
        ),
      ),
    );
  }

  ProjectFileKind _kindForFile(String path, String? mimeType) {
    final lowerMime = mimeType?.toLowerCase() ?? '';
    final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
    if (lowerMime.startsWith('image/')) return ProjectFileKind.image;
    if (_dataExtensions.contains(ext) ||
        lowerMime == 'application/json' ||
        lowerMime.endsWith('+json') ||
        lowerMime == 'text/csv' ||
        lowerMime == 'application/xml' ||
        lowerMime.endsWith('+xml') ||
        lowerMime == 'application/x-yaml' ||
        lowerMime == 'application/toml' ||
        lowerMime == 'application/sql') {
      return ProjectFileKind.data;
    }
    if (_documentExtensions.contains(ext) || lowerMime.startsWith('text/')) {
      return ProjectFileKind.document;
    }
    return ProjectFileKind.binary;
  }

  bool _isLikelyTextFile(ProjectFile file) {
    final mime = file.mimeType?.toLowerCase();
    if (mime != null && mime.startsWith('text/')) return true;
    final ext = p.extension(file.fileName).replaceFirst('.', '').toLowerCase();
    return _documentExtensions.contains(ext) || _dataExtensions.contains(ext);
  }

  String _projectStorageId(Project project) {
    final syncId = project.syncId;
    return syncId == null || syncId.isEmpty ? project.id.toString() : syncId;
  }

  String _safeProjectName(String name) {
    final trimmed = name.trim().replaceAll(RegExp(r'[\r\n\t]+'), ' ');
    if (trimmed.isEmpty) {
      throw ArgumentError.value(name, 'name', 'Project name is required');
    }
    return trimmed.length > 100 ? trimmed.substring(0, 100) : trimmed;
  }

  String _safeFileName(String fileName) {
    final base = p.basename(fileName).trim();
    final cleaned = base.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    final normalized = cleaned.isEmpty ? 'file' : cleaned;
    return normalized.length > 255 ? normalized.substring(0, 255) : normalized;
  }

  String? _operationFileName(String fileName) {
    final trimmed = fileName.trim();
    if (trimmed.isEmpty || trimmed.length > 255) return null;
    // Traversal is only possible via the exact '.'/'..' segments; interior
    // '..' sequences (e.g. 'report..final.csv') are legitimate once
    // separators are rejected below.
    if (trimmed == '.' || trimmed == '..') return null;
    if (trimmed.endsWith('.') || trimmed.endsWith(' ')) return null;
    if (trimmed.contains('/') || trimmed.contains(r'\')) return null;
    if (RegExp(r'[<>:"/\\|?*\x00-\x1F]').hasMatch(trimmed)) return null;
    if (p.basename(trimmed) != trimmed) return null;
    return trimmed;
  }

  String _safeActor(String value) {
    final trimmed = value.trim().toLowerCase();
    if (trimmed == 'agent' || trimmed == 'user' || trimmed == 'restore') {
      return trimmed;
    }
    return 'user';
  }

  String? _emptyToNull(String? value) {
    final trimmed = value?.trim();
    return trimmed == null || trimmed.isEmpty ? null : trimmed;
  }

  Future<String> _contentHash(File file) async {
    final digest = await crypto.sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  Future<String> _canonicalDirectoryPath(Directory directory) async {
    try {
      return await directory.resolveSymbolicLinks();
    } catch (_) {
      return p.normalize(directory.absolute.path);
    }
  }

  Future<String> _canonicalFilePath(String path) async {
    try {
      return await File(path).resolveSymbolicLinks();
    } catch (_) {
      return p.normalize(File(path).absolute.path);
    }
  }

  String _normalizeForCompare(String path) {
    final normalized = p.normalize(path);
    return Platform.isWindows ? normalized.toLowerCase() : normalized;
  }

  int _maxReadBytes(int maxChars) {
    final clampedChars = maxChars.clamp(1000, 500000);
    final maxBytes = clampedChars * 4 + 4096;
    return maxBytes > 2000000 ? 2000000 : maxBytes;
  }
}

Map<String, dynamic> _safeProjectImportMetadata(Map<String, dynamic> metadata) {
  const allowed = {
    'account_id',
    'byte_count',
    'content_kind',
    'import_kind',
    'import_source',
    'item_uuid',
    'mime_type',
    'provider',
    'run_id',
    'truncated',
  };
  final safe = <String, dynamic>{};
  for (final entry in metadata.entries) {
    if (!allowed.contains(entry.key)) continue;
    final value = entry.value;
    if (value == null || value is num || value is bool) {
      safe[entry.key] = value;
    } else if (value is String) {
      final trimmed = value.trim();
      if (trimmed.isNotEmpty) {
        safe[entry.key] = trimmed.length > 80
            ? trimmed.substring(0, 80)
            : trimmed;
      }
    }
  }
  return safe;
}

const Set<String> _documentExtensions = {
  'txt',
  'md',
  'docx',
  'pptx',
  'pdf',
  'html',
  'htm',
  'css',
  'js',
  'ts',
  'dart',
  'py',
  'log',
};

const Set<String> _dataExtensions = {
  'csv',
  'xlsx',
  'json',
  'xml',
  'yaml',
  'yml',
  'toml',
  'ini',
  'cfg',
  'conf',
  'properties',
  'env',
  'sql',
  'graphql',
  'gql',
  'proto',
  'rdf',
  'rss',
  'ics',
};
