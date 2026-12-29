// SPDX-License-Identifier: MIT
import '../../../../core/database/local_file_cleanup.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../workspace/data/workspace_storage_paths.dart';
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
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/agent/agent_run_lifecycle.dart';
import '../../../../core/utils/app_directories.dart';
import '../../../../services/file/stored_file_text_extractor.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';

final agentWorkspaceRepositoryProvider = Provider<AgentWorkspaceRepository>((
  ref,
) {
  final db = ref.watch(databaseProvider);
  // A repository belongs to one partition session, even when A is reopened.
  var closed = false;
  ref.listen(localDataPartitionAccessProvider, (_, next) {
    if (next != LocalDataPartitionAccess.ready) closed = true;
  });
  ref.listen(localDataIdentityProvider, (previous, next) {
    if (previous != next) closed = true;
  });
  ref.onDispose(() => closed = true);
  return AgentWorkspaceRepository(
    db,
    admission: ref.watch(localDataWorkAdmissionBarrierProvider),
    canWrite: () =>
        !closed &&
        ref.mounted &&
        ref.read(localDataPartitionAccessProvider) ==
            LocalDataPartitionAccess.ready &&
        ref.read(localDataIdentityProvider) == db.localDataIdentity,
  );
});

const agentWorkspaceExtractionStatusMetadataKey =
    storedFileExtractionStatusMetadataKey;

enum AgentWorkspaceExtractionStatus { extracted, empty, unsupported, failed }

enum AgentWorkspaceFileOperationError {
  fileNotFound,
  invalidFileName,
  targetConflict,
  pathIsolationFailed;

  String get storageValue {
    return switch (this) {
      AgentWorkspaceFileOperationError.fileNotFound => 'file_not_found',
      AgentWorkspaceFileOperationError.invalidFileName => 'invalid_file_name',
      AgentWorkspaceFileOperationError.targetConflict => 'target_conflict',
      AgentWorkspaceFileOperationError.pathIsolationFailed =>
        'path_isolation_failed',
    };
  }
}

/// Signals a validated workspace file operation that could not be completed.
class AgentWorkspaceFileOperationException
    with LoggableError
    implements Exception {
  const AgentWorkspaceFileOperationException(this.type);

  final AgentWorkspaceFileOperationError type;

  @override
  String get errorCode => switch (type) {
    AgentWorkspaceFileOperationError.fileNotFound =>
      AppErrorCode.agentWorkspaceFileNotFound,
    AgentWorkspaceFileOperationError.invalidFileName =>
      AppErrorCode.agentWorkspaceInvalidFileName,
    AgentWorkspaceFileOperationError.targetConflict =>
      AppErrorCode.agentWorkspaceTargetConflict,
    AgentWorkspaceFileOperationError.pathIsolationFailed =>
      AppErrorCode.agentWorkspacePathIsolationFailed,
  };

  String get message {
    return switch (type) {
      AgentWorkspaceFileOperationError.fileNotFound =>
        'Workspace file not found.',
      AgentWorkspaceFileOperationError.invalidFileName =>
        'Invalid workspace file name.',
      AgentWorkspaceFileOperationError.targetConflict =>
        'A workspace file with that name already exists.',
      AgentWorkspaceFileOperationError.pathIsolationFailed =>
        'Workspace file path is outside app-owned workspace storage.',
    };
  }

  @override
  String toString() => message;
}

/// Manages run-scoped workspace files within app-owned storage and the database.
class AgentWorkspaceRepository {
  AgentWorkspaceRepository(
    this._db, {
    bool Function()? canWrite,
    LocalDataWorkAdmissionBarrier? admission,
  }) : _canWrite = canWrite,
       _admission = admission,
       _generation = admission?.graphGeneration;

  final bool Function()? _canWrite;
  final LocalDataWorkAdmissionBarrier? _admission;
  final int? _generation;

  Future<T> _publish<T>({
    required AgentRun run,
    required FutureOr<List<int>> Function() prepareBytes,
    required String fileName,
    required Future<T> Function(File) commit,
    AgentWorkspaceFile? replacing,
  }) async {
    _requireWrite();
    if (_db.isInsideTransaction) throw const LocalDataWorkAdmissionException();
    final app = await AppDirectories.getAppDataDirectory();
    final storage = WorkspaceStoragePaths(
      await AppDirectories.getAgentWorkspacesDirectory(
        identity: _db.localDataIdentity,
      ),
      identity: _db.localDataIdentity,
      admission: _admission,
      admissionGeneration: _generation,
      isolatedRoot: false,
      trustedAppDataRoot: app,
    )..bindPublicationDatabase(_db);
    return storage.runAdmitted(() async {
      final result = await storage.publishAgent<T>(
        runIdentity: run.syncId!,
        fileName: fileName,
        runId: run.id,
        bytes: await prepareBytes(),
        sourceLocator: replacing?.filePath,
        workspaceFileId: replacing?.id,
        expectedRevision: replacing?.localRevision,
        commit: commit,
      );
      await reclaimLocalFileCleanupIntents(_db, requireCurrent: _requireWrite);
      return result;
    });
  }

  void _requireWrite() {
    if (_canWrite?.call() == false) {
      throw const AgentRunCancelledException();
    }
  }

  final AppDatabase _db;
  final _uuid = const Uuid();
  final _textExtractor = const StoredFileTextExtractor();
  final _artifactRollupLocks = <int, Completer<void>>{};

  Future<Directory> workspaceDirectory(String runSyncId) {
    _requireWrite();
    return AppDirectories.getAgentWorkspaceDirectory(
      runSyncId,
      identity: _db.localDataIdentity,
    );
  }

  Future<AgentWorkspaceFile> addFileFromPath({
    required AgentRun run,
    required String sourcePath,
    required String fileName,
    required AgentWorkspaceFileKind kind,
    String? mimeType,
    bool extractText = true,
  }) async {
    final runSyncId = run.syncId;
    if (runSyncId == null || runSyncId.isEmpty) {
      throw ArgumentError('Agent run must have a syncId before adding files.');
    }

    final source = File(sourcePath);
    if (!await source.exists()) {
      throw FileSystemException('Workspace source file not found', sourcePath);
    }

    final safeName = _safeFileName(fileName);
    _requireWrite();
    return _publish(
      run: run,
      prepareBytes: () => source.readAsBytes(),
      fileName: safeName,
      commit: (copied) async {
        final targetPath = copied.path;
        final stat = await copied.stat();
        final resolvedMime = mimeType ?? lookupMimeType(safeName);
        final extraction = extractText
            ? await _textExtractor.extractText(
                targetPath,
                resolvedMime: resolvedMime,
              )
            : const StoredFileExtractionResult(
                text: null,
                status: StoredFileExtractionStatus.unsupported,
              );
        final now = DateTime.now();

        _requireWrite();
        final id = await _db
            .into(_db.agentWorkspaceFiles)
            .insert(
              AgentWorkspaceFilesCompanion.insert(
                runId: run.id,
                filePath: targetPath,
                fileName: await _availableName(run.id, safeName),
                kind: kind,
                fileSize: stat.size,
                mimeType: Value(resolvedMime),
                extractedText: Value(extraction.text),
                metadata: Value(
                  jsonEncode({
                    agentWorkspaceExtractionStatusMetadataKey: _agentStatusFor(
                      extraction.status,
                    ).name,
                  }),
                ),
                createdAt: Value(now),
                updatedAt: Value(now),
                syncId: Value(_uuid.v4()),
              ),
            );

        final storedFile = await (_db.select(
          _db.agentWorkspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        if (storedFile.kind == AgentWorkspaceFileKind.artifact) {
          await _insertArtifactRevision(
            file: storedFile,
            revisionNumber: 1,
            storedFile: copied,
            mimeType: resolvedMime,
            metadata: storedFile.metadata,
            createdAt: now,
          );
        }
        return storedFile;
      },
    );
  }

  Future<AgentWorkspaceFile> addFileFromBytes({
    required AgentRun run,
    required String fileName,
    required List<int> bytes,
    String? mimeType,
    Map<String, dynamic>? metadata,
    bool extractText = true,
  }) async {
    final runSyncId = run.syncId;
    if (runSyncId == null || runSyncId.isEmpty) {
      throw ArgumentError('Agent run must have a syncId before adding files.');
    }

    final safeName = _safeFileName(fileName);
    _requireWrite();
    return _publish(
      run: run,
      prepareBytes: () => bytes,
      fileName: safeName,
      commit: (file) async {
        final targetPath = file.path;
        final stat = await file.stat();
        final resolvedMime = mimeType ?? lookupMimeType(safeName);
        final extraction = extractText
            ? await _textExtractor.extractText(
                targetPath,
                resolvedMime: resolvedMime,
              )
            : const StoredFileExtractionResult(
                text: null,
                status: StoredFileExtractionStatus.unsupported,
              );
        final now = DateTime.now();

        _requireWrite();
        final id = await _db
            .into(_db.agentWorkspaceFiles)
            .insert(
              AgentWorkspaceFilesCompanion.insert(
                runId: run.id,
                filePath: targetPath,
                fileName: await _availableName(run.id, safeName),
                kind: _kindForFile(safeName, resolvedMime),
                fileSize: stat.size,
                mimeType: Value(resolvedMime),
                extractedText: Value(extraction.text),
                metadata: Value(
                  jsonEncode({
                    if (metadata != null)
                      ..._safeWorkspaceImportMetadata(metadata),
                    agentWorkspaceExtractionStatusMetadataKey: _agentStatusFor(
                      extraction.status,
                    ).name,
                  }),
                ),
                createdAt: Value(now),
                updatedAt: Value(now),
                syncId: Value(_uuid.v4()),
              ),
            );

        final storedFile = await (_db.select(
          _db.agentWorkspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        if (storedFile.kind == AgentWorkspaceFileKind.artifact) {
          await _insertArtifactRevision(
            file: storedFile,
            revisionNumber: 1,
            storedFile: file,
            mimeType: resolvedMime,
            metadata: storedFile.metadata,
            createdAt: now,
          );
        }
        return storedFile;
      },
    );
  }

  Future<AgentWorkspaceFile> createArtifact({
    required AgentRun run,
    required String fileName,
    required String content,
    String? mimeType,
    Map<String, dynamic>? metadata,
  }) async {
    final runSyncId = run.syncId;
    if (runSyncId == null || runSyncId.isEmpty) {
      throw ArgumentError('Agent run must have a syncId before adding files.');
    }

    var safeName = _safeFileName(fileName);
    if (p.extension(safeName).isEmpty) {
      safeName = '$safeName${_artifactExtensionForMime(mimeType)}';
    }
    _requireWrite();
    return _publish(
      run: run,
      prepareBytes: () => utf8.encode(content),
      fileName: safeName,
      commit: (file) async {
        final targetPath = file.path;
        final stat = await file.stat();
        final now = DateTime.now();
        final extractionStatus = content.trim().isEmpty
            ? AgentWorkspaceExtractionStatus.empty
            : AgentWorkspaceExtractionStatus.extracted;

        final metadataJson = jsonEncode({
          'generated': true,
          if (metadata != null) ..._safeArtifactMetadata(metadata),
          agentWorkspaceExtractionStatusMetadataKey: extractionStatus.name,
        });
        final resolvedMime = mimeType ?? lookupMimeType(safeName);
        _requireWrite();
        final id = await _db
            .into(_db.agentWorkspaceFiles)
            .insert(
              AgentWorkspaceFilesCompanion.insert(
                runId: run.id,
                filePath: targetPath,
                fileName: await _availableName(run.id, safeName),
                kind: AgentWorkspaceFileKind.artifact,
                fileSize: stat.size,
                mimeType: Value(resolvedMime),
                extractedText: Value(content),
                metadata: Value(metadataJson),
                createdAt: Value(now),
                updatedAt: Value(now),
                syncId: Value(_uuid.v4()),
              ),
            );

        final storedFile = await (_db.select(
          _db.agentWorkspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        await _insertArtifactRevision(
          file: storedFile,
          revisionNumber: 1,
          storedFile: file,
          mimeType: resolvedMime,
          metadata: metadataJson,
          createdAt: now,
        );
        return storedFile;
      },
    );
  }

  Future<AgentWorkspaceFile> createBinaryArtifact({
    required AgentRun run,
    required String fileName,
    required List<int> bytes,
    String? mimeType,
    String? extractedText,
    Map<String, dynamic>? metadata,
  }) async {
    final runSyncId = run.syncId;
    if (runSyncId == null || runSyncId.isEmpty) {
      throw ArgumentError('Agent run must have a syncId before adding files.');
    }

    var safeName = _safeFileName(fileName);
    if (p.extension(safeName).isEmpty) {
      safeName = '$safeName${_artifactExtensionForMime(mimeType)}';
    }
    _requireWrite();
    return _publish(
      run: run,
      prepareBytes: () => bytes,
      fileName: safeName,
      commit: (file) async {
        final targetPath = file.path;
        final stat = await file.stat();
        final now = DateTime.now();
        final extractionStatus = extractedText == null
            ? AgentWorkspaceExtractionStatus.unsupported
            : extractedText.trim().isEmpty
            ? AgentWorkspaceExtractionStatus.empty
            : AgentWorkspaceExtractionStatus.extracted;

        final metadataJson = jsonEncode({
          'generated': true,
          if (metadata != null) ..._safeArtifactMetadata(metadata),
          agentWorkspaceExtractionStatusMetadataKey: extractionStatus.name,
        });
        final resolvedMime = mimeType ?? lookupMimeType(safeName);
        _requireWrite();
        final id = await _db
            .into(_db.agentWorkspaceFiles)
            .insert(
              AgentWorkspaceFilesCompanion.insert(
                runId: run.id,
                filePath: targetPath,
                fileName: await _availableName(run.id, safeName),
                kind: AgentWorkspaceFileKind.artifact,
                fileSize: stat.size,
                mimeType: Value(resolvedMime),
                extractedText: Value(extractedText),
                metadata: Value(metadataJson),
                createdAt: Value(now),
                updatedAt: Value(now),
                syncId: Value(_uuid.v4()),
              ),
            );

        final storedFile = await (_db.select(
          _db.agentWorkspaceFiles,
        )..where((t) => t.id.equals(id))).getSingle();
        await _insertArtifactRevision(
          file: storedFile,
          revisionNumber: 1,
          storedFile: file,
          mimeType: resolvedMime,
          metadata: metadataJson,
          createdAt: now,
        );
        return storedFile;
      },
    );
  }

  Future<AgentWorkspaceFile?> updateArtifactContent({
    required int runId,
    required int fileId,
    required String content,
    int? expectedRevision,
    String? mimeType,
    Map<String, dynamic>? metadata,
  }) async {
    final file = await getFile(runId: runId, fileId: fileId);
    if (file == null ||
        file.kind != AgentWorkspaceFileKind.artifact ||
        (expectedRevision != null && file.localRevision != expectedRevision)) {
      return null;
    }
    final workspaces = await AppDirectories.getAgentWorkspacesDirectory(
      identity: _db.localDataIdentity,
    );
    if (!await isPathInsideWorkspace(workspaces, file.filePath)) {
      throw FileSystemException(
        'Path is outside the agent workspaces directory',
        file.filePath,
      );
    }

    final run = await (_db.select(
      _db.agentRuns,
    )..where((r) => r.id.equals(runId))).getSingle();
    try {
      return await _publish<AgentWorkspaceFile>(
        run: run,
        prepareBytes: () => utf8.encode(content),
        fileName: file.fileName,
        replacing: file,
        commit: (stored) async {
          // Publication owns the transaction; reject before changing history.
          final current = await getFile(runId: runId, fileId: fileId);
          if (current == null ||
              current.localRevision != file.localRevision ||
              current.filePath != file.filePath) {
            throw const _ArtifactRevisionConflict();
          }
          final existingRevisions = await getArtifactRevisions(
            runId: runId,
            fileId: fileId,
          );
          if (existingRevisions.isEmpty) {
            await _insertArtifactRevision(
              file: file,
              revisionNumber: 1,
              storedFile: File(file.filePath),
              mimeType: file.mimeType,
              metadata: file.metadata,
              createdAt: file.createdAt,
            );
          }
          final lastRevision = existingRevisions.isEmpty
              ? 1
              : existingRevisions.last.revisionNumber;
          final nextRevision = lastRevision + 1;
          final stat = await stored.stat();
          final now = DateTime.now();
          final extractionStatus = content.trim().isEmpty
              ? AgentWorkspaceExtractionStatus.empty
              : AgentWorkspaceExtractionStatus.extracted;
          final existingMetadata = _safeArtifactMetadata(
            decodeMetadata(file.metadata),
          );
          final nextMetadata = {
            'generated': true,
            ...existingMetadata,
            if (metadata != null) ..._safeArtifactMetadata(metadata),
            agentWorkspaceExtractionStatusMetadataKey: extractionStatus.name,
          };
          final metadataJson = jsonEncode(nextMetadata);
          final resolvedMime = mimeType ?? file.mimeType;

          _requireWrite();
          final updated =
              await (_db.update(_db.agentWorkspaceFiles)..where(
                    (t) =>
                        t.id.equals(fileId) &
                        t.runId.equals(runId) &
                        t.localRevision.equals(file.localRevision) &
                        t.filePath.equals(file.filePath) &
                        t.kind.equals(AgentWorkspaceFileKind.artifact.name) &
                        t.isDeleted.equals(false),
                  ))
                  .write(
                    AgentWorkspaceFilesCompanion(
                      filePath: Value(stored.path),
                      fileSize: Value(stat.size),
                      mimeType: Value(resolvedMime),
                      extractedText: Value(content),
                      metadata: Value(metadataJson),
                      updatedAt: Value(now),
                      localRevision: Value(file.localRevision + 1),
                      pendingSync: const Value(true),
                    ),
                  );
          if (updated == 0) throw const _ArtifactRevisionConflict();
          final updatedFile = await getFile(runId: runId, fileId: fileId);
          if (updatedFile == null) throw const _ArtifactRevisionConflict();
          await _insertArtifactRevision(
            file: updatedFile,
            revisionNumber: nextRevision,
            storedFile: stored,
            mimeType: resolvedMime,
            metadata: metadataJson,
            createdAt: now,
          );
          return updatedFile;
        },
      );
      // log-hygiene: ignore publishAgent logs rollback; kernel.execute logs the revision-conflict tool refusal
    } on _ArtifactRevisionConflict {
      return null;
    }
  }

  Future<AgentWorkspaceFile> renameFile({
    required AgentRun run,
    required int fileId,
    required String newFileName,
  }) async {
    final file = await getFile(runId: run.id, fileId: fileId);
    if (file == null) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.fileNotFound,
      );
    }
    final safeName = _operationFileName(newFileName);
    if (safeName == null) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.invalidFileName,
      );
    }
    if (safeName == file.fileName) return file;

    final existing = await _findFileByName(runId: run.id, fileName: safeName);
    if (existing != null && existing.id != file.id) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.targetConflict,
      );
    }

    final workspace = await _workspaceForOperation(run);
    if (!await isPathInsideWorkspace(workspace, file.filePath)) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.pathIsolationFailed,
      );
    }
    final targetPath = p.join(workspace.path, safeName);
    if (await File(targetPath).exists()) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.targetConflict,
      );
    }
    _requireWrite();
    return _publish(
      run: run,
      prepareBytes: () => File(file.filePath).readAsBytes(),
      fileName: safeName,
      replacing: file,
      commit: (renamed) async {
        final stat = await renamed.stat();
        _requireWrite();
        final updated =
            await (_db.update(_db.agentWorkspaceFiles)..where(
                  (t) =>
                      t.id.equals(file.id) &
                      t.runId.equals(run.id) &
                      t.localRevision.equals(file.localRevision) &
                      t.filePath.equals(file.filePath) &
                      t.isDeleted.equals(false),
                ))
                .write(
                  AgentWorkspaceFilesCompanion(
                    filePath: Value(renamed.path),
                    fileName: Value(safeName),
                    fileSize: Value(stat.size),
                    updatedAt: Value(DateTime.now()),
                    localRevision: Value(file.localRevision + 1),
                    pendingSync: const Value(true),
                  ),
                );
        if (updated == 0) {
          throw const AgentWorkspaceFileOperationException(
            AgentWorkspaceFileOperationError.fileNotFound,
          );
        }
        if (file.kind == AgentWorkspaceFileKind.artifact) {
          final latestRevision = await _latestArtifactRevision(
            runId: run.id,
            fileId: file.id,
          );
          if (latestRevision != null &&
              _normalizeForCompare(latestRevision.filePath) ==
                  _normalizeForCompare(file.filePath)) {
            _requireWrite();
            await (_db.update(_db.agentArtifactRevisions)..where(
                  (t) =>
                      t.workspaceFileId.equals(file.id) &
                      t.runId.equals(run.id) &
                      t.revisionNumber.equals(latestRevision.revisionNumber),
                ))
                .write(
                  AgentArtifactRevisionsCompanion(
                    filePath: Value(renamed.path),
                    fileSize: Value(stat.size),
                  ),
                );
          }
        }
        return (await getFile(runId: run.id, fileId: file.id))!;
      },
    );
  }

  Future<AgentWorkspaceFile> moveFile({
    required AgentRun run,
    required int fileId,
    required String newFileName,
  }) {
    return renameFile(run: run, fileId: fileId, newFileName: newFileName);
  }

  Future<AgentWorkspaceFile> copyFile({
    required AgentRun run,
    required int sourceFileId,
    required String targetFileName,
  }) async {
    final sourceFile = await getFile(runId: run.id, fileId: sourceFileId);
    if (sourceFile == null) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.fileNotFound,
      );
    }
    final safeName = _operationFileName(targetFileName);
    if (safeName == null) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.invalidFileName,
      );
    }
    final existing = await _findFileByName(runId: run.id, fileName: safeName);
    if (existing != null) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.targetConflict,
      );
    }

    final workspace = await _workspaceForOperation(run);
    if (!await isPathInsideWorkspace(workspace, sourceFile.filePath)) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.pathIsolationFailed,
      );
    }
    final targetPath = p.join(workspace.path, safeName);
    if (await File(targetPath).exists()) {
      throw const AgentWorkspaceFileOperationException(
        AgentWorkspaceFileOperationError.targetConflict,
      );
    }

    _requireWrite();
    return _publish(
      run: run,
      prepareBytes: () => File(sourceFile.filePath).readAsBytes(),
      fileName: safeName,
      commit: (copied) async {
        final stat = await copied.stat();
        final now = DateTime.now();
        final metadata =
            _safeCopiedWorkspaceMetadata(decodeMetadata(sourceFile.metadata))
              ..addAll({
                'copiedFromFileSyncId':
                    sourceFile.syncId ?? sourceFile.id.toString(),
              });
        _requireWrite();
        final id = await _db
            .into(_db.agentWorkspaceFiles)
            .insert(
              AgentWorkspaceFilesCompanion.insert(
                runId: run.id,
                filePath: copied.path,
                fileName: safeName,
                kind: sourceFile.kind,
                fileSize: stat.size,
                mimeType: Value(sourceFile.mimeType),
                extractedText: Value(sourceFile.extractedText),
                metadata: Value(jsonEncode(metadata)),
                createdAt: Value(now),
                updatedAt: Value(now),
                syncId: Value(_uuid.v4()),
              ),
            );
        final copiedFile = (await getFile(runId: run.id, fileId: id))!;
        if (copiedFile.kind == AgentWorkspaceFileKind.artifact) {
          await _insertArtifactRevision(
            file: copiedFile,
            revisionNumber: 1,
            storedFile: copied,
            mimeType: copiedFile.mimeType,
            metadata: copiedFile.metadata,
            createdAt: now,
          );
        }
        return copiedFile;
      },
    );
  }

  Future<List<AgentWorkspaceFile>> getFiles(int runId) {
    return (_db.select(_db.agentWorkspaceFiles)
          ..where((t) => t.runId.equals(runId) & t.isDeleted.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .get();
  }

  Future<List<AgentArtifactRevision>> getArtifactRevisions({
    required int runId,
    required int fileId,
  }) async {
    final file = await getFile(runId: runId, fileId: fileId);
    if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
      return const [];
    }
    return (_db.select(_db.agentArtifactRevisions)
          ..where(
            (t) => t.workspaceFileId.equals(file.id) & t.runId.equals(runId),
          )
          ..orderBy([(t) => OrderingTerm.asc(t.revisionNumber)]))
        .get();
  }

  Future<AgentArtifactRevision?> _latestArtifactRevision({
    required int runId,
    required int fileId,
  }) {
    return (_db.select(_db.agentArtifactRevisions)
          ..where(
            (t) => t.workspaceFileId.equals(fileId) & t.runId.equals(runId),
          )
          ..orderBy([(t) => OrderingTerm.desc(t.revisionNumber)])
          ..limit(1))
        .getSingleOrNull();
  }

  Future<AgentWorkspaceFile?> getFile({
    required int runId,
    required int fileId,
  }) {
    return (_db.select(_db.agentWorkspaceFiles)..where(
          (t) =>
              t.id.equals(fileId) &
              t.runId.equals(runId) &
              t.isDeleted.equals(false),
        ))
        .getSingleOrNull();
  }

  Future<List<int>?> readStoredFileBytes({
    required int runId,
    required int fileId,
  }) async {
    final file = await getFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final workspaces = await AppDirectories.getAgentWorkspacesDirectory(
      identity: _db.localDataIdentity,
    );
    if (!await isPathInsideWorkspace(workspaces, file.filePath)) {
      throw FileSystemException(
        'Path is outside the agent workspaces directory',
        file.filePath,
      );
    }
    return File(file.filePath).readAsBytes();
  }

  Future<({List<int> bytes, bool tooLarge})?> readStoredFileBytesBounded({
    required int runId,
    required int fileId,
    required int maxBytes,
  }) async {
    final file = await getFile(runId: runId, fileId: fileId);
    if (file == null) return null;
    final workspaces = await AppDirectories.getAgentWorkspacesDirectory(
      identity: _db.localDataIdentity,
    );
    if (!await isPathInsideWorkspace(workspaces, file.filePath)) {
      throw FileSystemException(
        'Path is outside the agent workspaces directory',
        file.filePath,
      );
    }
    if (maxBytes < 0) throw ArgumentError.value(maxBytes, 'maxBytes');
    // Read at most one sentinel byte past the limit, including stale size rows.
    final builder = BytesBuilder(copy: false);
    await for (final chunk in File(file.filePath).openRead(0, maxBytes + 1)) {
      builder.add(chunk);
    }
    if (builder.length > maxBytes) {
      return (bytes: const <int>[], tooLarge: true);
    }
    return (bytes: builder.takeBytes(), tooLarge: false);
  }

  Future<List<int>?> readArtifactRevisionBytes({
    required int runId,
    required int fileId,
    required int revisionNumber,
  }) async {
    final file = await getFile(runId: runId, fileId: fileId);
    if (file == null || file.kind != AgentWorkspaceFileKind.artifact) {
      return null;
    }
    final revision =
        await (_db.select(_db.agentArtifactRevisions)..where(
              (t) =>
                  t.workspaceFileId.equals(file.id) &
                  t.runId.equals(runId) &
                  t.revisionNumber.equals(revisionNumber),
            ))
            .getSingleOrNull();
    if (revision == null) return null;
    final workspaces = await AppDirectories.getAgentWorkspacesDirectory(
      identity: _db.localDataIdentity,
    );
    if (!await isPathInsideWorkspace(workspaces, revision.filePath)) {
      throw FileSystemException(
        'Path is outside the agent workspaces directory',
        revision.filePath,
      );
    }
    return File(revision.filePath).readAsBytes();
  }

  Future<bool> softDeleteFile({required int runId, required int fileId}) {
    return _db.transaction(() async {
      final file = await getFile(runId: runId, fileId: fileId);
      if (file == null) return false;
      _requireWrite();
      final updated =
          await (_db.update(_db.agentWorkspaceFiles)..where(
                (t) =>
                    t.id.equals(fileId) &
                    t.runId.equals(runId) &
                    t.isDeleted.equals(false),
              ))
              .write(
                AgentWorkspaceFilesCompanion(
                  isDeleted: const Value(true),
                  updatedAt: Value(DateTime.now()),
                  localRevision: Value(file.localRevision + 1),
                  pendingSync: const Value(true),
                ),
              );
      return updated > 0;
    });
  }

  Future<int> copyFilesToRun({
    required AgentRun sourceRun,
    required AgentRun targetRun,
  }) async {
    final targetRunSyncId = targetRun.syncId;
    if (targetRunSyncId == null || targetRunSyncId.isEmpty) {
      throw ArgumentError('Target agent run must have a syncId.');
    }

    final files = await getFiles(sourceRun.id);
    if (files.isEmpty) return 0;

    final workspaces = await AppDirectories.getAgentWorkspacesDirectory(
      identity: _db.localDataIdentity,
    );
    var copied = 0;
    for (final sourceFile in files) {
      final source = File(sourceFile.filePath);
      if (!await source.exists()) continue;
      if (!await isPathInsideWorkspace(workspaces, sourceFile.filePath)) {
        continue;
      }

      await _publish(
        run: targetRun,
        prepareBytes: () => source.readAsBytes(),
        fileName: sourceFile.fileName,
        commit: (copiedFile) async {
          final targetPath = copiedFile.path;
          final stat = await copiedFile.stat();
          final now = DateTime.now();
          final metadata =
              _safeCopiedWorkspaceMetadata(decodeMetadata(sourceFile.metadata))
                ..addAll({
                  'copiedFromRunSyncId':
                      sourceRun.syncId ?? sourceRun.id.toString(),
                  'copiedFromFileSyncId':
                      sourceFile.syncId ?? sourceFile.id.toString(),
                });
          _requireWrite();
          final copiedRow = await _db
              .into(_db.agentWorkspaceFiles)
              .insertReturning(
                AgentWorkspaceFilesCompanion.insert(
                  runId: targetRun.id,
                  filePath: targetPath,
                  fileName: await _availableName(
                    targetRun.id,
                    sourceFile.fileName,
                  ),
                  kind: sourceFile.kind,
                  fileSize: stat.size,
                  mimeType: Value(sourceFile.mimeType),
                  extractedText: Value(sourceFile.extractedText),
                  metadata: Value(jsonEncode(metadata)),
                  createdAt: Value(now),
                  updatedAt: Value(now),
                  syncId: Value(_uuid.v4()),
                ),
              );
          if (copiedRow.kind == AgentWorkspaceFileKind.artifact) {
            await _insertArtifactRevision(
              file: copiedRow,
              revisionNumber: 1,
              storedFile: copiedFile,
              mimeType: copiedRow.mimeType,
              metadata: copiedRow.metadata,
              createdAt: now,
            );
          }
          return copiedRow;
        },
      );
      copied += 1;
    }
    return copied;
  }

  /// Gives the parent its own artifact rows and files. Serialize siblings so
  /// two children with the same bytes cannot both pass the hash check.
  Future<List<AgentWorkspaceFile>> rollUpChildArtifacts({
    required AgentRun childRun,
    required AgentRun parentRun,
  }) async {
    final previous = _artifactRollupLocks[parentRun.id];
    final gate = Completer<void>();
    _artifactRollupLocks[parentRun.id] = gate;
    if (previous != null) await previous.future;
    try {
      _requireWrite();
      final byHash = <String, AgentWorkspaceFile>{};
      for (final file in await getFiles(parentRun.id)) {
        if (file.kind != AgentWorkspaceFileKind.artifact) continue;
        final bytes = await readStoredFileBytes(
          runId: parentRun.id,
          fileId: file.id,
        );
        if (bytes != null) {
          byHash[crypto.sha256.convert(bytes).toString()] = file;
        }
      }

      final rolledUp = <AgentWorkspaceFile>[];
      final returnedIds = <int>{};
      for (final childFile in await getFiles(childRun.id)) {
        if (childFile.kind != AgentWorkspaceFileKind.artifact) continue;
        final bytes = await readStoredFileBytes(
          runId: childRun.id,
          fileId: childFile.id,
        );
        if (bytes == null) continue;
        final hash = crypto.sha256.convert(bytes).toString();
        var parentFile = byHash[hash];
        if (parentFile == null) {
          parentFile = await createBinaryArtifact(
            run: parentRun,
            fileName: childFile.fileName,
            bytes: bytes,
            mimeType: childFile.mimeType,
            extractedText: childFile.extractedText,
            metadata: {
              ..._safeCopiedWorkspaceMetadata(
                decodeMetadata(childFile.metadata),
              ),
              'fromChildRunId': childRun.id,
              'contentHash': hash,
            },
          );
          byHash[hash] = parentFile;
        }
        if (returnedIds.add(parentFile.id)) rolledUp.add(parentFile);
      }
      return rolledUp;
    } finally {
      if (identical(_artifactRollupLocks[parentRun.id], gate)) {
        _artifactRollupLocks.remove(parentRun.id);
      }
      gate.complete();
    }
  }

  Stream<List<AgentWorkspaceFile>> watchFiles(int runId) {
    return (_db.select(_db.agentWorkspaceFiles)
          ..where((t) => t.runId.equals(runId) & t.isDeleted.equals(false))
          ..orderBy([(t) => OrderingTerm.asc(t.createdAt)]))
        .watch();
  }

  AgentWorkspaceExtractionStatus extractionStatusFor(AgentWorkspaceFile file) {
    final metadataStatus = decodeMetadata(
      file.metadata,
    )[agentWorkspaceExtractionStatusMetadataKey]?.toString();
    for (final status in AgentWorkspaceExtractionStatus.values) {
      if (status.name == metadataStatus) return status;
    }
    final text = file.extractedText;
    if (text != null) {
      return text.trim().isEmpty
          ? AgentWorkspaceExtractionStatus.empty
          : AgentWorkspaceExtractionStatus.extracted;
    }
    return AgentWorkspaceExtractionStatus.unsupported;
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
      throw const FormatException('Expected workspace metadata object');
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentWorkspaceMetadataDecodeDegraded,
        error: error,
        stackTrace: stackTrace,
      );
      return <String, dynamic>{};
    }
  }

  Future<String> readWorkspaceFile({
    required AgentRun run,
    required String path,
    int maxChars = 50000,
  }) async {
    final workspace = await workspaceDirectory(run.syncId!);
    if (!await isPathInsideWorkspace(workspace, path)) {
      throw FileSystemException('Path is outside the agent workspace', path);
    }
    final maxBytes = _maxReadBytes(maxChars);
    final chunks = File(path).openRead(0, maxBytes);
    final text = await const Utf8Decoder(
      allowMalformed: true,
    ).bind(chunks).join();
    return text.length > maxChars ? text.substring(0, maxChars) : text;
  }

  /// Scans UTF-8 in bounded chunks, retaining only the requested character page.
  Future<({String content, int totalChars, int totalLines})>
  readWorkspaceTextPage({
    required AgentRun run,
    required String path,
    required int offset,
    required int maxChars,
  }) async {
    if (offset < 0 || maxChars < 1) throw ArgumentError('Invalid text range');
    final workspace = await workspaceDirectory(run.syncId!);
    if (!await isPathInsideWorkspace(workspace, path)) {
      throw FileSystemException('Path is outside the agent workspace', path);
    }
    var total = 0;
    var newlines = 0;
    final page = StringBuffer();
    await for (final chunk in const Utf8Decoder(
      allowMalformed: true,
    ).bind(File(path).openRead())) {
      newlines += '\n'.allMatches(chunk).length;
      final start = (offset - total).clamp(0, chunk.length);
      final end = (offset + maxChars - total).clamp(start, chunk.length);
      if (end > start) page.write(chunk.substring(start, end));
      total += chunk.length;
    }
    return (
      content: page.toString(),
      totalChars: total,
      totalLines: total == 0 ? 0 : newlines + 1,
    );
  }

  Future<bool> isPathInsideWorkspace(Directory workspace, String path) async {
    final workspacePath = await _canonicalDirectoryPath(workspace);
    final filePath = await _canonicalFilePath(path);
    final normalizedWorkspace = _normalizeForCompare(workspacePath);
    final normalizedFile = _normalizeForCompare(filePath);
    return normalizedFile == normalizedWorkspace ||
        normalizedFile.startsWith('$normalizedWorkspace${p.separator}');
  }

  String _safeFileName(String fileName) {
    final base = p.basename(fileName).trim();
    final cleaned = base.replaceAll(RegExp(r'[<>:"/\\|?*\x00-\x1F]'), '_');
    return cleaned.isEmpty ? 'file' : cleaned;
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

  Future<Directory> _workspaceForOperation(AgentRun run) async {
    final runSyncId = run.syncId;
    if (runSyncId == null || runSyncId.isEmpty) {
      throw ArgumentError('Agent run must have a syncId.');
    }
    return workspaceDirectory(runSyncId);
  }

  Future<String> _availableName(int runId, String name) async {
    var candidate = name;
    var index = 0;
    while (await _findFileByName(runId: runId, fileName: candidate) != null) {
      index++;
      candidate =
          '${p.basenameWithoutExtension(name)}_$index${p.extension(name)}';
    }
    return candidate;
  }

  Future<AgentWorkspaceFile?> _findFileByName({
    required int runId,
    required String fileName,
  }) {
    return (_db.select(_db.agentWorkspaceFiles)
          ..where(
            (t) =>
                t.runId.equals(runId) &
                t.fileName.equals(fileName) &
                t.isDeleted.equals(false),
          )
          ..limit(1))
        .getSingleOrNull();
  }

  String _artifactExtensionForMime(String? mimeType) {
    return switch (mimeType) {
      'application/json' => '.json',
      'text/csv' => '.csv',
      'text/markdown' => '.md',
      'text/html' => '.html',
      'application/pdf' => '.pdf',
      'application/vnd.openxmlformats-officedocument.wordprocessingml.document' =>
        '.docx',
      'application/vnd.openxmlformats-officedocument.spreadsheetml.sheet' =>
        '.xlsx',
      'application/vnd.openxmlformats-officedocument.presentationml.presentation' =>
        '.pptx',
      _ => '.txt',
    };
  }

  AgentWorkspaceFileKind _kindForFile(String path, String? mimeType) {
    final lowerMime = mimeType?.toLowerCase() ?? '';
    final ext = p.extension(path).replaceFirst('.', '').toLowerCase();
    if (lowerMime.startsWith('image/')) return AgentWorkspaceFileKind.image;
    if (_dataExtensions.contains(ext) ||
        lowerMime == 'application/json' ||
        lowerMime.endsWith('+json') ||
        lowerMime == 'text/csv' ||
        lowerMime == 'application/xml' ||
        lowerMime.endsWith('+xml') ||
        lowerMime == 'application/x-yaml' ||
        lowerMime == 'application/toml' ||
        lowerMime == 'application/sql') {
      return AgentWorkspaceFileKind.data;
    }
    return AgentWorkspaceFileKind.document;
  }

  Future<void> _insertArtifactRevision({
    required AgentWorkspaceFile file,
    required int revisionNumber,
    required File storedFile,
    required String? mimeType,
    required String? metadata,
    required DateTime createdAt,
  }) async {
    final stat = await storedFile.stat();
    final hash = await _contentHash(storedFile);
    _requireWrite();
    await _db
        .into(_db.agentArtifactRevisions)
        .insert(
          AgentArtifactRevisionsCompanion.insert(
            workspaceFileId: file.id,
            runId: file.runId,
            revisionNumber: revisionNumber,
            filePath: storedFile.path,
            fileSize: stat.size,
            contentHash: Value(hash),
            mimeType: Value(mimeType),
            metadata: Value(metadata),
            createdAt: Value(createdAt),
            createdBy: const Value('agent'),
          ),
        );
  }

  Future<String> _contentHash(File file) async {
    final digest = await crypto.sha256.bind(file.openRead()).first;
    return digest.toString();
  }

  Future<String> _canonicalDirectoryPath(Directory directory) async {
    return directory.resolveSymbolicLinks();
  }

  Future<String> _canonicalFilePath(String path) async {
    return File(path).resolveSymbolicLinks();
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

AgentWorkspaceExtractionStatus _agentStatusFor(
  StoredFileExtractionStatus status,
) {
  return switch (status) {
    StoredFileExtractionStatus.extracted =>
      AgentWorkspaceExtractionStatus.extracted,
    StoredFileExtractionStatus.empty => AgentWorkspaceExtractionStatus.empty,
    StoredFileExtractionStatus.unsupported =>
      AgentWorkspaceExtractionStatus.unsupported,
    StoredFileExtractionStatus.failed => AgentWorkspaceExtractionStatus.failed,
  };
}

Map<String, dynamic> _safeArtifactMetadata(Map<String, dynamic> metadata) {
  const allowed = {
    'artifactType',
    'attendeeCount',
    'byteCount',
    'columnCount',
    'contentCharCount',
    'attachmentCount',
    'draftStatus',
    'durationMinutes',
    'format',
    'generatedBy',
    'hasCalendarTarget',
    'hasSourceContext',
    'noteTagCount',
    'provider',
    'providerAccountId',
    'providerActionBindingHash',
    'providerActionDraftId',
    'providerActionType',
    'recipientCount',
    'rowCount',
    'fromChildRunId',
    'contentHash',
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

Map<String, dynamic> _safeWorkspaceImportMetadata(
  Map<String, dynamic> metadata,
) {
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

Map<String, dynamic> _safeCopiedWorkspaceMetadata(
  Map<String, dynamic> metadata,
) {
  const allowed = {
    agentWorkspaceExtractionStatusMetadataKey,
    'artifactType',
    'attendeeCount',
    'byteCount',
    'columnCount',
    'contentCharCount',
    'attachmentCount',
    'draftStatus',
    'durationMinutes',
    'format',
    'generated',
    'generatedBy',
    'hasCalendarTarget',
    'hasSourceContext',
    'noteTagCount',
    'recipientCount',
    'rowCount',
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

const Set<String> _dataExtensions = {
  'csv',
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

class _ArtifactRevisionConflict implements Exception {
  const _ArtifactRevisionConflict();
}
