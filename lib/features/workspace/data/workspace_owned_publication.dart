// SPDX-License-Identifier: MIT
part of 'drift_workspace_file_store.dart';

extension _OwnedWorkspacePublication on DriftWorkspaceFileStore {
  Future<WorkspaceEntry> _writeMigrationText(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required Object database,
    required Future<void> Function() acknowledge,
    required WorkspaceFileExpectation expectation,
    String? mimeType,
  }) {
    if (!identical(database, db)) {
      throw const WorkspaceGuardedWriteUnavailable();
    }
    return _write(
      scope,
      path,
      Uint8List.fromList(utf8.encode(content)),
      mimeType: mimeType ?? lookupMimeType(path.name) ?? 'text/plain',
      actor: WorkspaceActor.migration,
      expectation: expectation,
      text: content,
      acknowledge: acknowledge,
    );
  }

  Future<WorkspaceEntry> _writeTextGuarded(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String content, {
    required WorkspaceActor actor,
    required void Function() checkCurrent,
    int? originRunId,
    String? mimeType,
  }) async {
    checkCurrent(); // Before acquiring the existing partition/native owner.
    final published = await _write(
      scope,
      path,
      Uint8List.fromList(utf8.encode(content)),
      mimeType: mimeType ?? lookupMimeType(path.name) ?? 'text/plain',
      actor: actor,
      originRunId: originRunId,
      text: content,
      publicationCheck: checkCurrent,
    );
    // This guarded-writer API carries no stopped-operation receipt contract.
    // Preserve its categorical refusal after joining an admitted commit and
    // cleanup; dedicated owned-cache callers receive the actual entry instead.
    try {
      checkCurrent();
    } catch (error, stack) {
      Error.throwWithStackTrace(
        const WorkspaceGuardedPublicationUncertain(),
        stack,
      );
    }
    return published;
  }

  Future<WorkspaceEntry> _write(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    WorkspaceFileExpectation expectation = const WorkspaceFileExpectation.any(),
    int? expectedRevision,
    int? originRunId,
    String? text,
    void Function()? publicationCheck,
    Future<void> Function()? acknowledge,
  }) => storage.runAdmitted(() async {
    publicationCheck?.call();
    _filePath(path);
    final scopeId = _scopeId(scope, path);
    if (bytes.length > DriftWorkspaceFileStore.maxFileBytes) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    final legacy = await _isLegacy(path);
    publicationCheck?.call();
    if (acknowledge != null && (legacy || _privateBackend != null)) {
      throw const WorkspaceGuardedWriteUnavailable();
    }
    if (legacy) {
      if (publicationCheck != null) {
        throw const WorkspaceGuardedWriteUnavailable();
      }
      return legacyProjects.write(
        scope.projectId!,
        path,
        bytes,
        mimeType: mimeType,
        actor: actor,
        expectedRevision: expectedRevision,
        expectation: expectation,
        originRunId: originRunId,
        text: text,
      );
    }
    if (_privateBackend != null) {
      return _writePrivate(
        scope,
        path,
        bytes,
        mimeType: mimeType,
        actor: actor,
        expectation: expectation,
        expectedRevision: expectedRevision,
        originRunId: originRunId,
        text: text,
        checkCurrent: publicationCheck,
      );
    }
    storage.bindPublicationDatabase(db);
    final captured = await _find(scope, path);
    _refusePrivatePhysical(captured?.storagePath);
    publicationCheck?.call();
    final id = captured?.fileUuid ?? DriftWorkspaceFileStore._uuid.v4();
    final hash = sha256.convert(bytes).toString();
    final locator = await storage.writeUnique(id, bytes);
    late final WorkspaceEntry result;
    try {
      result = await db.transaction(() async {
        await _requireChatPublicationOwner(path, scopeId);
        final existing = await _find(scope, path);
        publicationCheck?.call();
        if (existing?.fileUuid != captured?.fileUuid) {
          throw WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
            currentRevision: existing?.currentRevision,
          );
        }
        expectation.check(
          currentUuid: existing?.fileUuid,
          currentRevision: existing?.currentRevision,
        );
        if (expectedRevision != null &&
            existing?.currentRevision != expectedRevision) {
          throw WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
            currentRevision: existing?.currentRevision,
          );
        }
        await _requireFilePathAvailable(scope, path);
        final revision = (existing?.currentRevision ?? 0) + 1;
        final now = DateTime.now();
        final fileId = existing == null
            ? await db
                  .into(db.workspaceFiles)
                  .insert(
                    WorkspaceFilesCompanion.insert(
                      fileUuid: id,
                      scope: path.mount.name,
                      projectId: path.mount == WorkspaceMount.project
                          ? Value(scopeId)
                          : const Value.absent(),
                      conversationId: path.mount == WorkspaceMount.chat
                          ? Value(scopeId)
                          : const Value.absent(),
                      path: path.relative,
                      name: path.name,
                      kind: _kind(mimeType),
                      sizeBytes: bytes.length,
                      storagePath: locator,
                      mimeType: Value(mimeType),
                      contentHash: Value(hash),
                      extractedText: Value(text),
                      origin: _origin(actor),
                      originRunId: Value(originRunId),
                      syncId: Value(id),
                      pendingSync: const Value(true),
                      syncDisposition: const Value('eligible'),
                      createdAt: Value(now),
                      updatedAt: Value(now),
                    ),
                  )
            : existing.id;
        publicationCheck?.call();
        if (existing != null) {
          await (db.update(
            db.workspaceFiles,
          )..where((t) => t.id.equals(existing.id))).write(
            runtimeV2Edit(
              WorkspaceFilesCompanion(
                sizeBytes: Value(bytes.length),
                storagePath: Value(locator),
                mimeType: Value(mimeType),
                contentHash: Value(hash),
                extractedText: Value(text),
                currentRevision: Value(revision),
                origin: Value(_origin(actor)),
                originRunId: Value(originRunId),
                updatedAt: Value(now),
                pendingSync: const Value(true),
                syncDisposition: const Value('eligible'),
              ),
            ),
          );
        }
        publicationCheck?.call();
        await db
            .into(db.workspaceFileRevisions)
            .insert(
              WorkspaceFileRevisionsCompanion.insert(
                fileId: fileId,
                revisionNumber: revision,
                storagePath: locator,
                sizeBytes: bytes.length,
                contentHash: Value(hash),
                mimeType: Value(mimeType),
                actor: actor.name,
                originRunId: Value(originRunId),
                createdAt: Value(now),
              ),
            );
        publicationCheck?.call();
        await storage.consumePublication(locator);
        await acknowledge?.call();
        final published = _entry((await _find(scope, path))!);
        publicationCheck?.call();
        return published;
      });
    } catch (error, stack) {
      await storage.rejectPublication(locator, preservePrimaryFailure: true);
      Error.throwWithStackTrace(error, stack);
    }
    // Admission inside the transaction fences publication. Once commit has
    // joined, retain cleanup ownership and return its actual receipt, allowing
    // owned-cache callers to disclose a settled effect even after Stop.
    try {
      await storage.finishPublication(locator);
    } catch (error, stack) {
      // SQL already committed. Storage retains the original cleanup owner if
      // its native join fails; callers must not classify this as a fetch or
      // pre-publication failure, nor infer that the committed bytes rolled back.
      Error.throwWithStackTrace(
        const WorkspaceGuardedPublicationUncertain(),
        stack,
      );
    }
    return result;
  });
}
