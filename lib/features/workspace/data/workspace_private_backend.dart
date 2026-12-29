// SPDX-License-Identifier: MIT
part of 'drift_workspace_file_store.dart';

extension _WorkspacePrivateBackend on DriftWorkspaceFileStore {
  void _refusePrivatePhysical(String? locator) {
    if (locator != null && PrivateFileLocator.parseIfPrivate(locator) != null) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
  }

  PrivateWorkspaceReadSelection _privateSelection(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    WorkspaceFile file,
  ) => PrivateWorkspaceReadSelection(
    scope: PrivateWorkspaceScope.values.byName(path.mount.name),
    scopeId: _scopeId(scope, path),
    path: path.relative,
    expectedFileUuid: file.fileUuid,
    expectedCurrentRevision: file.currentRevision,
  );

  Future<WorkspaceEntry> _writePrivate(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    Uint8List bytes, {
    required String mimeType,
    required WorkspaceActor actor,
    required WorkspaceFileExpectation expectation,
    int? expectedRevision,
    int? originRunId,
    String? text,
    void Function()? checkCurrent,
  }) async {
    void current() {
      storage.checkReadCurrent();
      checkCurrent?.call();
    }

    current();
    final original = await _find(scope, path);
    current();
    expectation.check(
      currentUuid: original?.fileUuid,
      currentRevision: original?.currentRevision,
    );
    if (expectedRevision != null &&
        original?.currentRevision != expectedRevision) {
      throw WorkspaceException(
        AppErrorCode.workspaceRevisionConflict,
        currentRevision: original?.currentRevision,
      );
    }
    final receipt = await _privateBackend!.write(
      PrivateWorkspaceWrite(
        scope: PrivateWorkspaceScope.values.byName(path.mount.name),
        scopeId: _scopeId(scope, path),
        fileUuid: original?.fileUuid ?? DriftWorkspaceFileStore._uuid.v4(),
        path: path.relative,
        mimeType: mimeType,
        kind: PrivateWorkspaceKind.values.byName(_kind(mimeType)),
        actor: PrivateWorkspaceActor.values.byName(actor.name),
        originRunId: originRunId,
        requiresAbsent: original == null,
        expectedRevision: original?.currentRevision,
        expectedFileUuid: original?.fileUuid,
      ),
      bytes,
      database: db,
      authoredText: text,
      checkCurrent: current,
    );
    current();
    final actual = await _find(scope, path);
    current();
    if (actual == null ||
        actual.id != receipt.fileId ||
        actual.fileUuid != receipt.fileUuid ||
        actual.currentRevision != receipt.revision ||
        actual.localRevision != receipt.localRevision ||
        actual.storagePath != receipt.headLocator ||
        actual.sizeBytes != bytes.length ||
        actual.contentHash != sha256.convert(bytes).toString()) {
      throw const PrivateWorkspaceCommitUncertain();
    }
    if (workspaceKeepsNoHistory(path.mount.name, path.relative)) {
      await _privateBackend.forgetRevisions(
        _privateSelection(scope, path, actual),
        database: db,
        checkCurrent: current,
      );
      current();
    }
    return _entry(actual);
  }

  Future<bool> _deletePrivate(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    WorkspaceFile file,
    WorkspaceActor actor,
  ) async {
    storage.checkReadCurrent();
    final result = await _privateBackend!.delete(
      _privateSelection(scope, path, file),
      database: db,
      mutation: PrivateWorkspaceDeletion(
        actor: PrivateWorkspaceActor.values.byName(actor.name),
        changedAt: DateTime.now(),
      ),
      checkCurrent: storage.checkReadCurrent,
    );
    storage.checkReadCurrent();
    return result;
  }

  Future<int> _forgetPrivateAtPath(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final id = _scopeId(scope, path);
    final vars = <Variable>[
      Variable(path.mount.name),
      Variable(path.mount == WorkspaceMount.project ? id : null),
      Variable(path.mount == WorkspaceMount.chat ? id : null),
      Variable(path.relative),
    ];
    const where =
        'scope=? AND project_id IS ? AND conversation_id IS ? AND path=?';
    storage.checkReadCurrent();
    final bound = await db
        .customSelect(
          'SELECT COALESCE(MAX(id),0) watermark FROM workspace_files WHERE $where',
          variables: vars,
          readsFrom: {db.workspaceFiles},
        )
        .getSingle();
    storage.checkReadCurrent();
    final watermark = bound.read<int>('watermark');
    var cursor = 0;
    var removed = 0;
    while (true) {
      final rows = await db
          .customSelect(
            'SELECT id,file_uuid,current_revision FROM workspace_files WHERE $where AND id>? AND id<=? ORDER BY id LIMIT 128',
            variables: [...vars, Variable(cursor), Variable(watermark)],
            readsFrom: {db.workspaceFiles},
          )
          .get();
      storage.checkReadCurrent();
      for (final row in rows) {
        removed += await _privateBackend!.forgetRevisions(
          PrivateWorkspaceReadSelection(
            scope: PrivateWorkspaceScope.values.byName(path.mount.name),
            scopeId: id,
            path: path.relative,
            expectedFileUuid: row.read<String>('file_uuid'),
            expectedCurrentRevision: row.read<int>('current_revision'),
          ),
          database: db,
          checkCurrent: storage.checkReadCurrent,
        );
        storage.checkReadCurrent();
      }
      if (rows.isNotEmpty) cursor = rows.last.read<int>('id');
      if (rows.length < 128) return removed;
    }
  }
}
