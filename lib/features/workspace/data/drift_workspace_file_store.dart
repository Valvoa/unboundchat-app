// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:drift/drift.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import '../../../core/database/database.dart';
import '../../../core/async/bounded.dart';
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/app_directories.dart';
import '../../../core/utils/log_ref.dart';
import '../../../core/storage/private_file_store.dart';
import '../../../services/sync/runtime_v2_sync_revision.dart';
import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../../../services/agent/code/agent_code_sandbox.dart';
import '../domain/workspace_file_store.dart';
import '../domain/workspace_path.dart';
import 'legacy_project_mount_backend.dart';
import 'workspace_history.dart';
import 'workspace_storage_paths.dart';
import 'workspace_text_reader.dart';

part 'workspace_queries.dart';
part 'workspace_reads.dart';
part 'workspace_private_backend.dart';
part 'workspace_owned_publication.dart';
part 'workspace_search.dart';

/// Persists workspace revisions in Drift and opaque local blob files.
class DriftWorkspaceFileStore
    implements
        WorkspaceFileStore,
        WorkspaceFolderPaging,
        WorkspaceGuardedFileWriter,
        WorkspaceMigrationPublisher,
        WorkspaceOwnedCacheStore,
        WorkspaceRevisionHistory,
        WorkspaceFileSnapshots,
        WorkspaceTreeOperations,
        WorkspaceSearchScanner,
        WorkspaceSnapshotReader,
        WorkspaceLegacyTextSnapshots,
        WorkspaceCachedTextReader {
  DriftWorkspaceFileStore(
    this.db,
    this.storage, {
    required this.legacyProjects,
    WorkspaceTextReader reader = const WorkspaceTextReader(),
    PrivateWorkspaceSnapshotReader? privateReader,
    PrivateWorkspaceBackend? privateBackend,
  }) : _reader = reader,
       _privateReader = privateReader ?? privateBackend,
       _privateBackend = privateBackend;

  final AppDatabase db;
  final WorkspaceStoragePaths storage;
  final LegacyProjectMountBackend legacyProjects;
  final WorkspaceTextReader _reader;
  final PrivateWorkspaceSnapshotReader? _privateReader;
  final PrivateWorkspaceBackend? _privateBackend;
  static const _uuid = Uuid();
  static const maxFileBytes = 26214400;

  /// A prepared candidate must not create new inventory behind a committed
  /// chat deletion. Its publication journal owns rollback of the native bytes.
  Future<void> _requireChatPublicationOwner(
    WorkspacePath path,
    int? scopeId,
  ) async {
    if (path.mount != WorkspaceMount.chat) return;
    final owner =
        await (db.select(db.conversations)
              ..where((t) => t.id.equals(scopeId!) & t.isDeleted.equals(false)))
            .getSingleOrNull();
    if (owner != null) return;
    const error = WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    AppLogger.instance.event(
      LogEvents.agentWorkspaceFileMutationDegraded,
      fields: {
        'reason': LogValue.token('conversation_deleted'),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(error.errorCode),
      },
    );
    throw error;
  }

  Future<bool> _isLegacy(WorkspacePath path) async {
    if (path.mount != WorkspaceMount.project) return false;
    final row =
        await (db.select(db.appDataMigrations)..where(
              (t) => t.migrationKey.equals('workspace_project_files_v1'),
            ))
            .getSingleOrNull();
    return row?.status != 'completed';
  }

  int? _scopeId(WorkspaceScopeBinding scope, WorkspacePath path) {
    switch (path.mount) {
      case WorkspaceMount.chat:
        if (scope.conversationId == null) {
          throw const WorkspaceException(
            AppErrorCode.workspaceMountUnavailable,
          );
        }
        return scope.conversationId;
      case WorkspaceMount.project:
        if (scope.projectId == null) {
          throw const WorkspaceException(
            AppErrorCode.workspaceMountUnavailable,
          );
        }
        return scope.projectId;
      case WorkspaceMount.home:
        return null;
    }
  }

  void _filePath(WorkspacePath path) {
    if (path.relative.isEmpty) {
      throw const WorkspaceException(AppErrorCode.workspaceIsDirectory);
    }
    // Re-parse at the I/O boundary, even if a caller used the public root constructor.
    if (WorkspacePath.tryParse(path.display) != path) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
  }

  Future<String> _physicalPath(
    String locator, {
    required bool oldProject,
    required bool oldRun,
  }) async {
    // Every reserved tag is parsed before native fallback. This path adapter
    // cannot turn a private reference into an escaped plaintext path.
    if (PrivateFileLocator.parseIfPrivate(locator) != null) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    if (!p.isAbsolute(locator)) {
      return storage.validatedLegacyPath(
        source: storage.absolute(locator),
        allowedRoot: storage.root,
        identity: db.localDataIdentity,
      );
    }
    // v58 retains the old bytes in their original app-owned vault. Only rows
    // carrying a legacy id may resolve an absolute pointer, and only beneath
    // the matching local-data partition's old storage root.
    if (!oldProject && !oldRun) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    final root = oldProject
        ? await AppDirectories.getProjectVaultsDirectory(
            identity: db.localDataIdentity,
          )
        : await AppDirectories.getAgentWorkspacesDirectory(
            identity: db.localDataIdentity,
          );
    return storage.validatedLegacyPath(
      source: locator,
      allowedRoot: root,
      identity: db.localDataIdentity,
    );
  }

  WorkspaceEntry _entry(WorkspaceFile file) => WorkspaceEntry(
    fileUuid: file.fileUuid,
    path: WorkspacePath.parse('/${file.scope}/${file.path}'),
    kind: WorkspaceEntryKind.file,
    mimeType: file.mimeType,
    sizeBytes: file.sizeBytes,
    revision: file.currentRevision,
    contentHash: file.contentHash,
    updatedAt: file.updatedAt,
    lastWriter: WorkspaceActor.values
        .where((actor) => actor.name == file.origin)
        .firstOrNull,
  );

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) => _stat(scope, path);

  @override
  Future<List<WorkspaceEntry>> list(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    bool recursive = false,
    int limit = 500,
  }) => _list(scope, dir, recursive: recursive, limit: limit);

  @override
  Future<WorkspaceFolderPage> listFolderPage(
    WorkspaceScopeBinding scope,
    WorkspacePath dir, {
    WorkspaceFolderCursor? after,
    int limit = 500,
  }) => _folderPage(scope, dir, after: after, limit: limit);

  @override
  Stream<void> watchFolderChanges(
    WorkspaceScopeBinding scope,
    WorkspacePath dir,
  ) => _folderChanges(scope, dir);

  @override
  Stream<List<WorkspaceEntry>> watchFiles(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    int limit = 5001,
  }) => _watchFiles(scope, root, limit: limit);

  @override
  Future<int> countDescendants(
    WorkspaceScopeBinding scope,
    WorkspacePath root,
  ) => _countDescendants(scope, root);

  @override
  Future<int> deleteDescendants(
    WorkspaceScopeBinding scope,
    WorkspacePath root, {
    required WorkspaceActor actor,
    int? expectedCount,
  }) => _deleteDescendants(
    scope,
    root,
    actor: actor,
    expectedCount: expectedCount,
  );

  @override
  Future<WorkspaceTextPage> readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
    WorkspaceTextPageCache? cache,
  }) => _readText(
    scope,
    path,
    offset: offset,
    limit: limit,
    cancellationSignal: cancellationSignal,
    checkCurrent: checkCurrent,
    cache: cache,
  );

  @override
  Future<Uint8List> readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = maxFileBytes,
  }) => _readBytes(scope, path, maxBytes: maxBytes);

  @override
  Future<WorkspaceByteSnapshot> readByteSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = maxFileBytes,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) => _readByteSnapshot(
    scope,
    path,
    maxBytes: maxBytes,
    expectedFileUuid: expectedFileUuid,
    expectedRevision: expectedRevision,
    historicalRevision: historicalRevision,
    checkCurrent: checkCurrent,
  );

  @override
  Future<WorkspaceTextRevision> readTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) => _readSelectedTextSnapshot(
    scope,
    path,
    legacyCompatible: false,
    expectedFileUuid: expectedFileUuid,
    expectedRevision: expectedRevision,
    historicalRevision: historicalRevision,
    checkCurrent: checkCurrent,
  );

  @override
  Future<WorkspaceTextRevision> readLegacyCompatibleTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) => _readSelectedTextSnapshot(
    scope,
    path,
    legacyCompatible: true,
    expectedFileUuid: expectedFileUuid,
    expectedRevision: expectedRevision,
    historicalRevision: historicalRevision,
    checkCurrent: checkCurrent,
  );

  @override
  Future<WorkspaceEntry> writeText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    String? mimeType,
  }) => _write(
    scope,
    path,
    Uint8List.fromList(utf8.encode(content)),
    mimeType: mimeType ?? lookupMimeType(path.name) ?? 'text/plain',
    actor: actor,
    expectedRevision: expectedRevision,
    expectation: expectation,
    originRunId: originRunId,
    text: content,
  );

  @override
  Future<WorkspaceEntry> writeMigrationText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required Object database,
    required Future<void> Function() acknowledge,
    required WorkspaceFileExpectation expectation,
    String? mimeType,
  }) => _writeMigrationText(
    scope,
    path,
    content,
    database: database,
    acknowledge: acknowledge,
    expectation: expectation,
    mimeType: mimeType,
  );

  @override
  Future<WorkspaceEntry> writeTextGuarded(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    required void Function() checkCurrent,
    int? originRunId,
    String? mimeType,
  }) => _writeTextGuarded(
    scope,
    path,
    content,
    actor: actor,
    checkCurrent: checkCurrent,
    originRunId: originRunId,
    mimeType: mimeType,
  );

  @override
  Future<WorkspaceEntry> writeBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    void Function()? beforePublication,
  }) => _write(
    scope,
    path,
    bytes,
    mimeType: mimeType,
    actor: actor,
    expectedRevision: expectedRevision,
    expectation: expectation,
    originRunId: originRunId,
    publicationCheck: beforePublication,
  );

  @override
  Future<WorkspaceEntry> publishOwnedText(
    WorkspaceScopeBinding scope,
    String content, {
    required void Function() checkCurrent,
    required int originRunId,
  }) {
    checkCurrent();
    return _write(
      scope,
      WorkspacePath.parse('/chat/.tool_results/page-${_uuid.v4()}.md'),
      Uint8List.fromList(utf8.encode(content)),
      mimeType: 'text/markdown',
      actor: WorkspaceActor.agent,
      expectation: const WorkspaceFileExpectation.absent(),
      originRunId: originRunId,
      text: content,
      publicationCheck: checkCurrent,
    );
  }

  @override
  Future<WorkspaceEntry> publishOwnedPdf(
    WorkspaceScopeBinding scope,
    Uint8List bytes, {
    required void Function() checkCurrent,
    required int originRunId,
  }) {
    checkCurrent();
    if (bytes.length > 8 * 1024 * 1024) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    return _write(
      scope,
      WorkspacePath.parse('/chat/.tool_results/pdf-${_uuid.v4()}.pdf'),
      bytes,
      mimeType: 'application/pdf',
      actor: WorkspaceActor.agent,
      expectation: const WorkspaceFileExpectation.absent(),
      originRunId: originRunId,
      publicationCheck: checkCurrent,
    );
  }

  String _origin(WorkspaceActor actor) => switch (actor) {
    WorkspaceActor.backgroundReview => 'review',
    WorkspaceActor.user => 'user',
    WorkspaceActor.agent => 'agent',
    WorkspaceActor.curator => 'curator',
    WorkspaceActor.migration => 'migration',
    WorkspaceActor.sync => 'sync',
  };

  String _kind(String mime) {
    if (mime.startsWith('image/')) return 'image';
    if (mime.startsWith('text/') || mime.contains('document')) {
      return 'document';
    }
    if (mime.contains('json') ||
        mime.contains('spreadsheet') ||
        mime.contains('csv')) {
      return 'data';
    }
    return 'binary';
  }

  @override
  Future<WorkspaceEntry> importFile(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String sourceAbsolutePath, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceImportMode mode = WorkspaceImportMode.copy,
    int? originRunId,
    bool uniquify = true,
  }) => storage.runAdmitted(() async {
    _filePath(path);
    var target = path;
    var index = 1;
    Future<void> allocate() async {
      if (!uniquify) return;
      while (await stat(scope, target) != null) {
        final dot = path.name.lastIndexOf('.');
        final base = dot > 0 ? path.name.substring(0, dot) : path.name;
        final suffix = dot > 0 ? path.name.substring(dot) : '';
        target = path.parent!.child('$base ($index)$suffix');
        index++;
      }
    }

    await allocate();
    final source = File(sourceAbsolutePath);
    final size = await source.length();
    if (size > maxFileBytes) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    // Adopt-in-place still copies: this store only accepts its own immutable
    // revision locators. The source stays untouched for the caller to retire.
    final bytes = await source.readAsBytes();
    while (true) {
      try {
        return await writeBytes(
          scope,
          target,
          bytes,
          mimeType: mimeType,
          actor: actor,
          originRunId: originRunId,
          expectation: uniquify
              ? const WorkspaceFileExpectation.absent()
              : const WorkspaceFileExpectation.any(),
        );
      } on WorkspaceException catch (error) {
        if (!uniquify ||
            error.errorCode != AppErrorCode.workspaceRevisionConflict ||
            await stat(scope, target) == null) {
          rethrow;
        }
        AppLogger.instance.event(
          LogEvents.agentWorkspaceFileMutationDegraded,
          fields: {
            'reason': LogValue.token('import_name_retry'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(error.errorCode),
          },
        );
        await allocate();
      }
    }
  });

  @override
  Future<WorkspaceEntry> move(
    WorkspaceScopeBinding scope,
    WorkspacePath from,
    WorkspacePath to, {
    required WorkspaceActor actor,
  }) => storage.runAdmitted(() async {
    _filePath(from);
    _filePath(to);
    if (from.mount != to.mount) {
      final selected = await readByteSnapshot(scope, from);
      final result = await writeBytes(
        scope,
        to,
        selected.bytes,
        mimeType: selected.entry.mimeType ?? 'application/octet-stream',
        actor: actor,
        expectation: const WorkspaceFileExpectation.absent(),
      );
      try {
        await delete(
          scope,
          from,
          actor: actor,
          expectation: WorkspaceFileExpectation.revision(
            selected.entry.revision,
            fileUuid: selected.entry.fileUuid,
          ),
        );
      } catch (error, stack) {
        AppLogger.instance.event(
          LogEvents.agentWorkspaceFileMutationDegraded,
          fields: {
            'reason': LogValue.token(
              error is WorkspaceException &&
                      error.errorCode == AppErrorCode.workspaceRevisionConflict
                  ? 'move_copy_only'
                  : 'move_source_unsettled',
            ),
            'origin': LogValue.ref(LogRef.uuid(selected.entry.fileUuid)),
            'operationId': LogValue.ref(LogRef.uuid(result.fileUuid)),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(
              error is LoggableError
                  ? error.errorCode
                  : error is TimeoutException
                  ? AppErrorCode.operationTimedOut
                  : AppErrorCode.boundedOperationFailed,
            ),
            'phase': LogValue.token('destination_committed'),
          },
        );
        Error.throwWithStackTrace(
          error is WorkspaceException &&
                  error.errorCode == AppErrorCode.workspaceRevisionConflict
              ? WorkspaceMoveIncomplete(destination: result, cause: error)
              : error,
          stack,
        );
      }
      return result;
    }
    if (await _isLegacy(from)) {
      return legacyProjects.move(scope.projectId!, from, to);
    }
    storage.bindPublicationDatabase(db);
    final file = await _find(scope, from);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    // Native adoption must settle outside SQL ownership. Its exact candidate
    // stays journal-owned until the metadata transaction consumes it.
    final blob = await _adoptPointer(file);
    late final WorkspaceEntry result;
    try {
      result = await db.transaction(() async {
        final current = await _find(scope, from);
        if (current == null ||
            current.fileUuid != file.fileUuid ||
            current.currentRevision != file.currentRevision ||
            current.storagePath != file.storagePath ||
            current.localRevision != file.localRevision) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
        if (await _find(scope, to) != null) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
        await _requireFilePathAvailable(scope, to, excludingId: file.id);
        await (db.update(
          db.workspaceFiles,
        )..where((t) => t.id.equals(file.id))).write(
          runtimeV2Edit(
            WorkspaceFilesCompanion(
              path: Value(to.relative),
              name: Value(to.name),
              storagePath: blob == null
                  ? const Value.absent()
                  : Value(blob.locator),
              sizeBytes: blob == null
                  ? const Value.absent()
                  : Value(blob.sizeBytes),
              contentHash: blob == null
                  ? const Value.absent()
                  : Value(blob.contentHash),
              updatedAt: Value(DateTime.now()),
              // Sync uploads only store-owned bytes; a pointer too large to
              // adopt stays local rather than blocking the upload queue.
              pendingSync: Value(
                blob != null || !p.isAbsolute(file.storagePath),
              ),
              syncDisposition: Value(
                file.syncDisposition == 'repairRequired' && blob == null
                    ? 'repairRequired'
                    : blob != null || !p.isAbsolute(file.storagePath)
                    ? 'eligible'
                    : 'localOnly',
              ),
            ),
          ),
        );
        if (blob != null) await storage.consumePublication(blob.locator);
        return _entry((await _find(scope, to))!);
      });
    } catch (error, stack) {
      if (blob != null) {
        await storage.rejectPublication(
          blob.locator,
          preservePrimaryFailure: true,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
    if (blob != null) {
      try {
        await storage.finishPublication(blob.locator);
      } catch (error, stack) {
        // The committed rename remains visible; the native cleanup owner must
        // settle before anyone can claim success or rollback.
        Error.throwWithStackTrace(
          const WorkspaceGuardedPublicationUncertain(),
          stack,
        );
      }
    }
    return result;
  });

  /// Gives a v58 pointer row its own copy of its current bytes, so the row
  /// can be marked for sync. Null for store-owned rows and for pointers above
  /// the sync limit.
  Future<AdoptedWorkspaceBlob?> _adoptPointer(WorkspaceFile file) async {
    if (!p.isAbsolute(file.storagePath) || file.sizeBytes > maxFileBytes) {
      return null;
    }
    return storage.adoptPointer(file, identity: db.localDataIdentity);
  }

  @override
  Future<WorkspaceEntry> copy(
    WorkspaceScopeBinding scope,
    WorkspacePath from,
    WorkspacePath to, {
    required WorkspaceActor actor,
  }) => storage.runAdmitted(() async {
    _filePath(from);
    _filePath(to);
    if (from.mount == WorkspaceMount.project &&
        to.mount == WorkspaceMount.project &&
        await _isLegacy(from)) {
      return legacyProjects.copy(scope.projectId!, from, to, actor);
    }
    if (await stat(scope, to) != null) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    final source = await readByteSnapshot(scope, from);
    return writeBytes(
      scope,
      to,
      source.bytes,
      mimeType: source.entry.mimeType ?? 'application/octet-stream',
      actor: actor,
      expectation: const WorkspaceFileExpectation.absent(),
    );
  });

  @override
  Future<bool> delete(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
  }) => storage.runAdmitted(() async {
    _filePath(path);
    if (await _isLegacy(path)) {
      return legacyProjects.delete(
        scope.projectId!,
        path,
        actor,
        expectation: expectation,
      );
    }
    if (_privateBackend != null) {
      final file = await _find(scope, path);
      storage.checkReadCurrent();
      expectation.check(
        currentUuid: file?.fileUuid,
        currentRevision: file?.currentRevision,
      );
      return file == null ? false : _deletePrivate(scope, path, file, actor);
    }
    return db.transaction(() async {
      final file = await _find(scope, path);
      expectation.check(
        currentUuid: file?.fileUuid,
        currentRevision: file?.currentRevision,
      );
      if (file == null) return false;
      _refusePrivatePhysical(file.storagePath);
      final now = DateTime.now();
      return (db.update(db.workspaceFiles)..where((t) => t.id.equals(file.id)))
          .write(
            runtimeV2Edit(
              WorkspaceFilesCompanion(
                isDeleted: const Value(true),
                deletedAt: Value(now),
                deletedBy: Value(actor.name),
                // Sync settles two devices' edits by this time; a deletion is
                // an edit too.
                updatedAt: Value(now),
                pendingSync: const Value(true),
                syncDisposition: const Value('eligible'),
              ),
            ),
          )
          .then((n) => n > 0);
    });
  });

  /// Also forgets every revision of files once deleted at [path]: they are
  /// older versions of it too, and a deleted file's text is blanked.
  @override
  Future<int> forgetOlderRevisions(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) => storage.runAdmitted(() async {
    _filePath(path);
    // Pre-switch project files live in the legacy store, which keeps its
    // own history; nothing here asks it to forget.
    if (await _isLegacy(path)) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    if (_privateBackend != null) {
      return _forgetPrivateAtPath(scope, path);
    }
    final id = _scopeId(scope, path);
    final query = db.select(db.workspaceFiles)
      ..where(
        (t) => t.scope.equals(path.mount.name) & t.path.equals(path.relative),
      );
    if (path.mount == WorkspaceMount.chat) {
      query.where((t) => t.conversationId.equals(id!));
    } else if (path.mount == WorkspaceMount.project) {
      query.where((t) => t.projectId.equals(id!));
    }
    var forgotten = 0;
    for (final file in await query.get()) {
      _refusePrivatePhysical(file.storagePath);
      forgotten += await forgetWorkspaceRevisions(
        db,
        storage,
        file.id,
        keepRevision: file.isDeleted ? null : file.currentRevision,
      );
    }
    return forgotten;
  });

  @override
  Future<List<WorkspaceRevision>> revisions(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    _filePath(path);
    if (await _isLegacy(path)) {
      return legacyProjects.revisions(scope.projectId!, path);
    }
    final file = await _find(scope, path);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final rows = await db
        .customSelect(
          'SELECT revision_number, size_bytes, content_hash, created_at, actor, origin_run_id '
          'FROM workspace_file_revisions WHERE file_id = ? ORDER BY revision_number',
          variables: [Variable(file.id)],
          readsFrom: {db.workspaceFileRevisions},
        )
        .get();
    return [
      for (final row in rows)
        WorkspaceRevision(
          revision: row.read<int>('revision_number'),
          sizeBytes: row.read<int>('size_bytes'),
          contentHash: row.readNullable<String>('content_hash'),
          createdAt: row.read<DateTime>('created_at'),
          actor:
              WorkspaceActor.values
                  .where((actor) => actor.name == row.read<String>('actor'))
                  .firstOrNull ??
              WorkspaceActor.user,
          originRunId: row.readNullable<int>('origin_run_id'),
        ),
    ];
  }

  @override
  Future<Uint8List> readRevision(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    int revision,
  ) => storage.runAdmitted(() async {
    _filePath(path);
    _scopeId(scope, path);
    storage.checkReadCurrent();
    if (await _isLegacy(path)) {
      return legacyProjects.readRevision(scope.projectId!, path, revision);
    }
    final file = await _find(scope, path);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final row =
        await (db.select(db.workspaceFileRevisions)..where(
              (t) =>
                  t.fileId.equals(file.id) & t.revisionNumber.equals(revision),
            ))
            .getSingleOrNull();
    if (row == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    if (PrivateFileLocator.parseIfPrivate(row.storagePath) != null) {
      return (await readByteSnapshot(
        scope,
        path,
        historicalRevision: revision,
      )).bytes;
    }
    return storage.readValidatedBytes(
      await _physicalPath(
        row.storagePath,
        oldProject: row.legacyProjectFileRevisionId != null,
        oldRun: row.legacyArtifactRevisionId != null,
      ),
      maxBytes: maxFileBytes,
    );
  });

  @override
  Future<List<WorkspaceSearchHit>> search(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query,
  ) => _search(scope, query);

  @override
  Future<WorkspaceSearchScan> scan(
    WorkspaceScopeBinding scope,
    WorkspaceSearchQuery query, {
    int maxHits = 5001,
    void Function()? checkCurrent,
  }) => _scan(scope, query, maxHits: maxHits, checkCurrent: checkCurrent);

  @override
  Stream<List<WorkspaceEntry>> watch(
    WorkspaceScopeBinding scope,
    WorkspacePath dir,
  ) => _watch(scope, dir);

  @override
  Future<String?> localPathFor(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    _filePath(path);
    if (await _isLegacy(path)) {
      final file = await legacyProjects.find(scope.projectId!, path);
      return file == null
          ? null
          : legacyProjects.repository.validatedProjectFilePath(file.filePath);
    }
    final file = await _find(scope, path);
    return file == null
        ? null
        : await _physicalPath(
            file.storagePath,
            oldProject: file.legacyProjectFileId != null,
            oldRun: file.legacyAgentWorkspaceFileId != null,
          );
  }
}
