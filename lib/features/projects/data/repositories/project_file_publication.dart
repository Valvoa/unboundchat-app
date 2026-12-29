// SPDX-License-Identifier: MIT
part of 'project_repository.dart';

/// Publishes the legacy head, revision and workspace mirror in one final CAS.
extension _ProjectFilePublication on ProjectRepository {
  Future<ProjectFile> _insertProjectFile({
    required Project project,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    String? nativeStageLocator,
    String? nativeFileUuid,
    required String filePath,
    required String fileName,
    required ProjectFileKind kind,
    required String createdBy,
    String? mimeType,
    int? agentRunId,
    Map<String, dynamic>? metadata,
  }) async {
    final stored = File(filePath);
    final stat = await stored.stat();
    if (stat.size > ProjectRepository.maxProjectFileSize) {
      throw const FileSystemException('Project file exceeds size limit');
    }
    final resolvedMime = mimeType ?? lookupMimeType(filePath);
    final extraction = await _textExtractor.extractText(
      filePath,
      resolvedMime: resolvedMime,
    );
    final hash = await _contentHash(stored);
    final now = DateTime.now();
    final safeMetadata = jsonEncode({
      if (metadata != null) ..._safeProjectImportMetadata(metadata),
      projectFileExtractionStatusMetadataKey: extraction.status.name,
    });

    final prepared = await _mirror.prepare(
      sourcePath: filePath,
      sizeBytes: stat.size,
    );
    final id = await _writeThrough(
      prepared: prepared,
      nativeStageLocator: nativeStageLocator,
      () async {
        await _requirePublicationProject(project.id);
        await _checkWorkspaceExpectation(project.id, fileName, expectation);
        final id = await _db
            .into(_db.projectFiles)
            .insert(
              ProjectFilesCompanion.insert(
                projectId: project.id,
                filePath: filePath,
                fileName: await _mirror.nameForNewFile(project.id, fileName),
                kind: kind,
                fileSize: stat.size,
                mimeType: Value(resolvedMime),
                contentHash: Value(hash),
                extractedText: Value(extraction.text),
                metadata: Value(safeMetadata),
                createdAt: Value(now),
                updatedAt: Value(now),
                syncId: Value(nativeFileUuid ?? _uuid.v4()),
              ),
            );
        final revisionId = await _db
            .into(_db.projectFileRevisions)
            .insert(
              ProjectFileRevisionsCompanion.insert(
                projectFileId: id,
                revisionNumber: 1,
                filePath: filePath,
                fileSize: stat.size,
                contentHash: Value(hash),
                mimeType: Value(resolvedMime),
                metadata: Value(safeMetadata),
                createdAt: Value(now),
                createdBy: Value(_safeActor(createdBy)),
                agentRunId: Value(agentRunId),
              ),
            );
        await _mirror.created(
          (await getFile(projectId: project.id, fileId: id))!,
          await _revision(revisionId),
          prepared,
        );
        return id;
      },
    );
    await _touchProject(project.id);
    return (await getFile(projectId: project.id, fileId: id))!;
  }

  // Publication owns this check: preparation runs outside the transaction and
  // a project deletion must fence both the legacy head and workspace mirror.
  Future<void> _requirePublicationProject(int projectId) async {
    if (await getProject(projectId) != null) return;
    const error = WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    AppLogger.instance.event(
      LogEvents.agentWorkspaceFileMutationDegraded,
      fields: {
        'reason': LogValue.token('project_deleted'),
        'projectId': LogValue.count(projectId),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(error.errorCode),
      },
    );
    throw error;
  }

  /// Runs a legacy file write and its `/project` write-through atomically, so
  /// neither store can show a change the other lacks.
  ///
  /// `/project` bytes [prepared] before the transaction are discarded when it
  /// fails, since no row references them then.
  Future<T> _writeThrough<T>(
    Future<T> Function() write, {
    PreparedProjectBlob? prepared,
    String? nativeStageLocator,
  }) async {
    final nativeStorage = nativeStageLocator == null
        ? null
        : await _workspaceStorage();
    late final T result;
    try {
      result = await _translated(
        () => _db.transaction(() async {
          final value = await write();
          if (nativeStageLocator != null) {
            await nativeStorage!.consumePublication(nativeStageLocator);
          }
          return value;
        }),
      );
    } catch (error, stack) {
      if (prepared != null) {
        await _mirror.discard(prepared, preservePrimaryFailure: true);
      }
      if (nativeStageLocator != null) {
        await nativeStorage!.rejectPublication(
          nativeStageLocator,
          preservePrimaryFailure: true,
        );
      }
      Error.throwWithStackTrace(error, stack);
    }
    if (prepared != null) await _mirror.finish(prepared);
    if (nativeStageLocator != null) {
      await nativeStorage!.finishPublication(nativeStageLocator);
    }
    return result;
  }

  Future<T> _translated<T>(Future<T> Function() action) async {
    try {
      return await action();
    } on ProjectWorkspaceConflictException catch (error) {
      throw ProjectFileOperationException(switch (error.conflict) {
        ProjectWorkspaceConflict.targetExists =>
          ProjectFileOperationError.targetConflict,
        ProjectWorkspaceConflict.invalidName =>
          ProjectFileOperationError.invalidFileName,
      });
    }
  }

  Future<ProjectFileRevision> _revision(int id) => (_db.select(
    _db.projectFileRevisions,
  )..where((t) => t.id.equals(id))).getSingle();

  Future<ProjectFile> _updateProjectFileWithRevision({
    required ProjectFile file,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    String? nativeStageLocator,
    String? nativeFileUuid,
    required String newPath,
    required String fileName,
    required String? mimeType,
    required ProjectFileKind kind,
    required int revisionNumber,
    required String createdBy,
    int? agentRunId,
    Map<String, dynamic>? metadata,
  }) async {
    final stored = File(newPath);
    final stat = await stored.stat();
    final hash = await _contentHash(stored);
    final extraction = await _textExtractor.extractText(
      newPath,
      resolvedMime: mimeType,
    );
    final now = DateTime.now();
    final safeMetadata = jsonEncode({
      if (metadata != null) ..._safeProjectImportMetadata(metadata),
      projectFileExtractionStatusMetadataKey: extraction.status.name,
    });
    final prepared = await _mirror.prepare(
      legacyFileId: file.id,
      sourcePath: newPath,
      sizeBytes: stat.size,
    );
    return _writeThrough(
      prepared: prepared,
      nativeStageLocator: nativeStageLocator,
      () async {
        await _requirePublicationProject(file.projectId);
        await _checkWorkspaceExpectation(
          file.projectId,
          file.fileName,
          expectation,
        );
        // The bytes were copied outside the transaction: another write to this
        // file may have committed meanwhile and taken [revisionNumber].
        final current = await getFile(
          projectId: file.projectId,
          fileId: file.id,
        );
        if (current?.currentRevision != file.currentRevision) {
          throw StateError('Project file revision changed.');
        }
        await (_db.update(
          _db.projectFiles,
        )..where((t) => t.id.equals(file.id))).write(
          ProjectFilesCompanion(
            syncId: Value(file.syncId ?? nativeFileUuid),
            filePath: Value(newPath),
            fileName: Value(fileName),
            kind: Value(kind),
            mimeType: Value(mimeType),
            fileSize: Value(stat.size),
            contentHash: Value(hash),
            extractedText: Value(extraction.text),
            metadata: Value(safeMetadata),
            currentRevision: Value(revisionNumber),
            updatedAt: Value(now),
            localRevision: Value(file.localRevision + 1),
          ),
        );
        final revisionId = await _db
            .into(_db.projectFileRevisions)
            .insert(
              ProjectFileRevisionsCompanion.insert(
                projectFileId: file.id,
                revisionNumber: revisionNumber,
                filePath: newPath,
                fileSize: stat.size,
                contentHash: Value(hash),
                mimeType: Value(mimeType),
                metadata: Value(safeMetadata),
                createdAt: Value(now),
                createdBy: Value(_safeActor(createdBy)),
                agentRunId: Value(agentRunId),
              ),
            );
        final updated = (await getFile(
          projectId: file.projectId,
          fileId: file.id,
        ))!;
        await _mirror.contentChanged(
          updated,
          await _revision(revisionId),
          renamed: fileName != file.fileName,
          prepared: prepared,
        );
        return updated;
      },
    );
  }
}
