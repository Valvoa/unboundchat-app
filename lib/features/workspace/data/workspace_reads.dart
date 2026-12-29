// SPDX-License-Identifier: MIT
part of 'drift_workspace_file_store.dart';

extension _WorkspaceReads on DriftWorkspaceFileStore {
  Future<WorkspaceTextPage> _readText(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int offset = 1,
    int limit = 500,
    Future<void>? cancellationSignal,
    void Function()? checkCurrent,
    WorkspaceTextPageCache? cache,
  }) => storage.runAdmitted(() async {
    if (offset < 1 || limit < 1 || limit > 2000) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    void requireCurrent() {
      storage.checkReadCurrent();
      checkCurrent?.call();
    }

    _filePath(path);
    _scopeId(scope, path);
    requireCurrent();
    if (await _isLegacy(path)) {
      return legacyProjects.readText(
        scope.projectId!,
        path,
        offset: offset,
        limit: limit,
        checkCurrent: requireCurrent,
        cancellationSignal: cancellationSignal,
      );
    }
    final metadata = await _find(scope, path);
    if (metadata == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final entry = _entry(metadata);
    var selectedEntry = entry;
    Future<WorkspaceTextSnapshot> loadSelected() async {
      if (PrivateFileLocator.parseIfPrivate(metadata.storagePath) != null) {
        final selected = await readTextSnapshot(
          scope,
          path,
          expectedFileUuid: entry.fileUuid,
          expectedRevision: entry.revision,
          checkCurrent: requireCurrent,
        );
        selectedEntry = selected.entry;
        return WorkspaceTextSnapshot(
          selected.text,
          extractionNote: selected.extractionNote,
        );
      }
      // Fetch the bounded stored preview only on a miss. Warm slices must not
      // transfer the full preview from SQLite again.
      final file = await _find(scope, path, includeCachedText: true);
      if (file == null) {
        throw const WorkspaceException(AppErrorCode.workspaceNotFound);
      }
      selectedEntry = _entry(file);
      return _reader.load(
        selectedEntry,
        await _physicalPath(
          file.storagePath,
          oldProject: file.legacyProjectFileId != null,
          oldRun: file.legacyAgentWorkspaceFileId != null,
        ),
        cachedText: file.extractedText,
        checkCurrent: requireCurrent,
        cancellationSignal: cancellationSignal,
      );
    }

    // Document workers retain their existing cancellation and retirement path.
    final document = const [
      '.pdf',
      '.docx',
      '.xlsx',
      '.pptx',
    ].any(path.name.toLowerCase().endsWith);
    if (cache == null || document) {
      final selected = await loadSelected();
      return selected.page(selectedEntry, offset: offset, limit: limit);
    }
    return cache.read(
      entry: entry,
      offset: offset,
      limit: limit,
      checkCurrent: requireCurrent,
      load: () async {
        final selected = await loadSelected();
        final after = await stat(scope, path);
        requireCurrent();
        if (after == null || !sameWorkspaceEntries([entry], [after])) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
        return (text: selected.text, note: selected.extractionNote);
      },
    );
  });

  Future<Uint8List> _readBytes(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = DriftWorkspaceFileStore.maxFileBytes,
  }) => storage.runAdmitted(() async {
    _filePath(path);
    _scopeId(scope, path);
    storage.checkReadCurrent();
    if (await _isLegacy(path)) {
      final bytes = await legacyProjects.readBytes(
        scope.projectId!,
        path,
        maxBytes: maxBytes,
      );
      if (bytes.length > maxBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      return bytes;
    }
    final file = await _find(scope, path);
    if (file == null) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    if (PrivateFileLocator.parseIfPrivate(file.storagePath) != null) {
      return (await readByteSnapshot(scope, path, maxBytes: maxBytes)).bytes;
    }
    if (file.sizeBytes > maxBytes) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    return storage.readValidatedBytes(
      await _physicalPath(
        file.storagePath,
        oldProject: file.legacyProjectFileId != null,
        oldRun: file.legacyAgentWorkspaceFileId != null,
      ),
      maxBytes: maxBytes,
    );
  });

  Future<WorkspaceByteSnapshot> _readByteSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = DriftWorkspaceFileStore.maxFileBytes,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) => storage.runAdmitted(() async {
    void current() {
      storage.checkReadCurrent();
      checkCurrent?.call();
    }

    Future<T> step<T>(Future<T> Function() action) async {
      current();
      final value = await action();
      current();
      return value;
    }

    _filePath(path);
    _scopeId(scope, path);
    current();
    if (maxBytes < 0 ||
        maxBytes > DriftWorkspaceFileStore.maxFileBytes ||
        (expectedRevision != null && expectedRevision < 1) ||
        (historicalRevision != null && historicalRevision < 1)) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (await step(() => _isLegacy(path))) {
      return step(
        () => legacyProjects.readByteSnapshot(
          db,
          scope.projectId!,
          path,
          maxBytes: maxBytes,
          expectedFileUuid: expectedFileUuid,
          expectedRevision: expectedRevision,
          historicalRevision: historicalRevision,
          checkCurrent: current,
        ),
      );
    }
    final captured = await step(
      () => _captureByteSnapshot(
        scope,
        path,
        expectedFileUuid,
        expectedRevision,
        historicalRevision,
      ),
    );
    final locator = PrivateFileLocator.parseIfPrivate(captured.locator);
    if (locator != null) {
      final reader = _privateReader;
      if (reader == null) {
        throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
      }
      final snapshot = await step(
        () => reader.readSnapshot(
          PrivateWorkspaceReadSelection(
            scope: PrivateWorkspaceScope.values.singleWhere(
              (s) => s.name == path.mount.name,
            ),
            scopeId: _scopeId(scope, path),
            path: path.relative,
            expectedFileUuid: captured.entry.fileUuid,
            expectedCurrentRevision: captured.headRevision,
            historicalRevision: historicalRevision,
          ),
          database: db,
          maximumBytes: maxBytes,
          checkCurrent: current,
        ),
      );
      final metadata = snapshot.metadata;
      return WorkspaceByteSnapshot(
        entry: WorkspaceEntry(
          fileUuid: metadata.fileUuid,
          path: path,
          kind: WorkspaceEntryKind.file,
          mimeType: metadata.mimeType,
          sizeBytes: metadata.sizeBytes,
          revision: metadata.revision,
          contentHash: metadata.contentHash,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            metadata.updatedAtSeconds * 1000,
          ),
          lastWriter: WorkspaceActor.values
              .where((a) => a.name == metadata.writer)
              .firstOrNull,
        ),
        headRevision: metadata.currentRevision,
        source: WorkspaceSnapshotSource.privateAuthenticated,
        bytes: snapshot.bytes,
      );
    }
    if (captured.entry.sizeBytes < 0 || captured.entry.sizeBytes > maxBytes) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    if (captured.oldProject &&
        captured.legacyProjectFileId != null &&
        p.isAbsolute(captured.locator)) {
      final snapshot = await step(
        () => legacyProjects.readByteSnapshot(
          db,
          scope.projectId!,
          path,
          maxBytes: maxBytes,
          expectedFileUuid: captured.entry.fileUuid,
          expectedRevision: captured.headRevision,
          historicalRevision: historicalRevision,
          mappedFileId: captured.fileId,
          checkCurrent: current,
        ),
      );
      final after = await step(
        () => _captureByteSnapshot(
          scope,
          path,
          expectedFileUuid,
          expectedRevision,
          historicalRevision,
        ),
      );
      if (jsonEncode(after.tuple) != jsonEncode(captured.tuple)) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      return snapshot;
    }
    final hash = captured.entry.contentHash;
    if (hash == null || !RegExp(r'^[0-9a-f]{64}$').hasMatch(hash)) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    final physical = await step(
      () => _physicalPath(
        captured.locator,
        oldProject: captured.oldProject,
        oldRun: captured.oldRun,
      ),
    );
    RandomAccessFile? input;
    final builder = BytesBuilder(copy: false);
    late Uint8List bytes;
    try {
      // Capture the descriptor before the next admission check, so every
      // successfully opened handle closes even when authority retires.
      input = await File(physical).open();
      current();
      final length = await step(input.length);
      if (length != captured.entry.sizeBytes || length > maxBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      while (true) {
        final chunk = await step(() => input!.read(64 * 1024));
        if (chunk.isEmpty) break;
        if (chunk.length > maxBytes - builder.length) {
          throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
        }
        builder.add(chunk);
      }
      bytes = builder.takeBytes();
      if (bytes.length != captured.entry.sizeBytes ||
          sha256.convert(bytes).toString() != hash) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
    } finally {
      await input?.close();
      builder.clear();
    }
    current();
    final after = await step(
      () => _captureByteSnapshot(
        scope,
        path,
        expectedFileUuid,
        expectedRevision,
        historicalRevision,
      ),
    );
    if (jsonEncode(after.tuple) != jsonEncode(captured.tuple)) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    return WorkspaceByteSnapshot(
      entry: captured.entry,
      headRevision: captured.headRevision,
      source: WorkspaceSnapshotSource.physicalVerified,
      bytes: bytes,
    );
  });

  Future<_WorkspaceSnapshotCapture> _captureByteSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    String? expectedUuid,
    int? expectedRevision,
    int? history,
  ) async {
    final id = _scopeId(scope, path);
    final historical = history != null;
    final rows = await db
        .customSelect(
          'SELECT w.id file_id,w.legacy_project_file_id legacy_file_id,w.file_uuid,w.scope,w.project_id,w.conversation_id,w.path,'
          'w.current_revision,w.local_revision,w.kind,w.updated_at head_updated_at,'
          '${historical ? "r.id" : "w.id"} entity_id,'
          '${historical ? "r.revision_number" : "w.current_revision"} selected_revision,'
          '${historical ? "r.storage_path" : "w.storage_path"} locator,'
          '${historical ? "r.size_bytes" : "w.size_bytes"} length,'
          '${historical ? "r.content_hash" : "w.content_hash"} hash,'
          '${historical ? "r.mime_type" : "w.mime_type"} mime,'
          '${historical ? "r.actor" : "w.origin"} writer,'
          '${historical ? "r.created_at" : "w.updated_at"} source_updated_at,'
          '${historical ? "r.legacy_project_file_revision_id" : "w.legacy_project_file_id"} old_project,'
          '${historical ? "r.legacy_artifact_revision_id" : "w.legacy_agent_workspace_file_id"} old_run '
          'FROM workspace_files w '
          '${historical ? "JOIN workspace_file_revisions r ON r.file_id=w.id AND r.revision_number=? " : ""}'
          'WHERE w.scope=? AND w.project_id IS ? AND w.conversation_id IS ? '
          'AND w.path=? AND w.is_deleted=0 LIMIT 2',
          variables: [
            if (historical) Variable<int>(history),
            Variable<String>(path.mount.name),
            Variable<int>(path.mount == WorkspaceMount.project ? id : null),
            Variable<int>(path.mount == WorkspaceMount.chat ? id : null),
            Variable<String>(path.relative),
          ],
          readsFrom: {db.workspaceFiles, db.workspaceFileRevisions},
        )
        .get();
    if (rows.length != 1) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final row = rows.single;
    final uuid = row.read<String>('file_uuid');
    final revision = row.read<int>('current_revision');
    if ((expectedUuid != null && expectedUuid != uuid) ||
        (expectedRevision != null && expectedRevision != revision)) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: revision,
      );
    }
    return (
      fileId: row.read<int>('file_id'),
      legacyProjectFileId: row.readNullable<int>('legacy_file_id'),
      entry: WorkspaceEntry(
        fileUuid: uuid,
        path: path,
        kind: WorkspaceEntryKind.file,
        mimeType: row.readNullable<String>('mime'),
        sizeBytes: row.read<int>('length'),
        revision: row.read<int>('selected_revision'),
        contentHash: row.readNullable<String>('hash'),
        updatedAt: DateTime.fromMillisecondsSinceEpoch(
          row.read<int>('source_updated_at') * 1000,
        ),
        lastWriter: WorkspaceActor.values
            .where((a) => a.name == row.read<String>('writer'))
            .firstOrNull,
      ),
      headRevision: revision,
      locator: row.read<String>('locator'),
      oldProject: row.readNullable<int>('old_project') != null,
      oldRun: row.readNullable<int>('old_run') != null,
      tuple: Map<String, Object?>.unmodifiable(row.data),
    );
  }

  Future<WorkspaceTextRevision> _readSelectedTextSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    required bool legacyCompatible,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) => storage.runAdmitted(() async {
    void current() {
      storage.checkReadCurrent();
      checkCurrent?.call();
    }

    current();
    final captured = await readByteSnapshot(
      scope,
      path,
      expectedFileUuid: expectedFileUuid,
      expectedRevision: expectedRevision,
      historicalRevision: historicalRevision,
      checkCurrent: current,
    );
    current();
    final compatibility =
        legacyCompatible &&
        historicalRevision == null &&
        captured.source != WorkspaceSnapshotSource.privateAuthenticated;
    final preview = compatibility
        ? await _readStoredPreview(scope, captured, current)
        : null;
    current();
    try {
      final parsed = compatibility
          ? await _reader.loadObservedBytes(
              captured.entry,
              captured.bytes,
              checkCurrent: current,
            )
          : await _reader.loadBytes(
              captured.entry,
              captured.bytes,
              checkCurrent: current,
            );
      current();
      return WorkspaceTextRevision(
        entry: captured.entry,
        headRevision: captured.headRevision,
        source: captured.source,
        text: parsed.text,
        extractionNote: parsed.extractionNote,
        observedByteSha256: captured.observedByteSha256,
        storedPreview: preview,
      );
    } on CodeNativeCleanupDebt catch (debt) {
      // Preserve the original native owner and SAME active graph lease. The
      // caller receives this exact failed outcome; no cleanup is synthesized.
      storage.retainReadCleanupDebt(
        owner: debt.owner,
        actualRetirement: debt.actualRetirement,
      );
      rethrow;
    } on WorkspaceException catch (error) {
      if (error.errorCode != AppErrorCode.workspaceBinaryFile ||
          preview == null) {
        rethrow;
      }
      current();
      return WorkspaceTextRevision(
        entry: captured.entry,
        headRevision: captured.headRevision,
        source: captured.source,
        text: '',
        observedByteSha256: captured.observedByteSha256,
        storedPreview: preview,
        extractionFailureCode: error.errorCode,
      );
    }
  });

  Future<WorkspaceStoredPreview?> _readStoredPreview(
    WorkspaceScopeBinding scope,
    WorkspaceByteSnapshot selected,
    void Function() current,
  ) async {
    if (selected.source == WorkspaceSnapshotSource.privateAuthenticated) {
      return null;
    }
    final path = selected.entry.path;
    current();
    final unmapped = await _isLegacy(path);
    current();
    if (unmapped) {
      return legacyProjects.readStoredPreview(
        db,
        scope.projectId!,
        selected,
        checkCurrent: current,
      );
    }
    final before = await _captureByteSnapshot(
      scope,
      path,
      selected.entry.fileUuid,
      selected.headRevision,
      null,
    );
    current();
    if (PrivateFileLocator.parseIfPrivate(before.locator) != null) {
      return null;
    }
    if (before.entry.revision != selected.entry.revision ||
        before.entry.sizeBytes != selected.entry.sizeBytes ||
        before.entry.contentHash != selected.entry.contentHash ||
        before.entry.updatedAt != selected.entry.updatedAt) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    if (before.legacyProjectFileId != null && before.oldProject) {
      return legacyProjects.readStoredPreview(
        db,
        scope.projectId!,
        selected,
        mappedFileId: before.fileId,
        checkCurrent: current,
      );
    }
    const units = WorkspaceTextReader.maxSourceBytes;
    const encoded = 3 * units;
    const admitted =
        "typeof(extracted_text)='text' AND length(extracted_text)<=$units "
        'AND length(CAST(extracted_text AS BLOB))<=$encoded';
    final row = await db
        .customSelect(
          'SELECT CASE WHEN $admitted THEN extracted_text ELSE NULL END preview,'
          'extracted_text IS NOT NULL AND NOT ($admitted) rejected '
          'FROM workspace_files WHERE id=? AND file_uuid=? AND current_revision=? '
          'AND local_revision=? AND is_deleted=0 LIMIT 1',
          variables: [
            Variable<int>(before.fileId),
            Variable<String>(selected.entry.fileUuid),
            Variable<int>(selected.headRevision),
            Variable<int>(before.tuple['local_revision'] as int),
          ],
          readsFrom: {db.workspaceFiles},
        )
        .getSingleOrNull();
    current();
    final after = await _captureByteSnapshot(
      scope,
      path,
      selected.entry.fileUuid,
      selected.headRevision,
      null,
    );
    current();
    if (jsonEncode(before.tuple) != jsonEncode(after.tuple) || row == null) {
      throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
    }
    if (row.read<int>('rejected') != 0) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    final text = row.readNullable<String>('preview');
    if (text != null && text.length > units) {
      throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
    }
    return text == null ? null : WorkspaceStoredPreview(text);
  }
}

/// Bounded scalar selection; no cached text or native path authority escapes.
typedef _WorkspaceSnapshotCapture = ({
  int fileId,
  int? legacyProjectFileId,
  WorkspaceEntry entry,
  int headRevision,
  String locator,
  bool oldProject,
  bool oldRun,
  Map<String, Object?> tuple,
});
