// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

final class _RuntimeV2Pending {
  const _RuntimeV2Pending({
    required this.type,
    required this.id,
    required this.syncId,
    required this.revision,
    required this.deleted,
    required this.payload,
    this.parentSyncId,
    this.conversationSyncId,
    this.projectSyncId,
    this.file,
  });

  final String type;
  final int id;
  final String? syncId;
  final int revision;
  final bool deleted;
  final Map<String, Object?> payload;
  final String? parentSyncId;
  final String? conversationSyncId;
  final String? projectSyncId;
  final WorkspaceFile? file;
}

/// A row whose bytes this device can never upload at its current revision.
///
/// It leaves the queue as local-only; the next local edit queues it again.
final class _RuntimeV2Unuploadable implements Exception {
  const _RuntimeV2Unuploadable(this.errorCode);

  final String errorCode;
}

extension _RuntimeV2SyncPush on RuntimeV2SyncService {
  /// Whether the server already holds a parent row; its children may then
  /// go up even while the parent's own newer edit is failing.
  Future<bool> _remoteHas(String type, String syncId) async =>
      await _remoteRead(
        _supabase
            .from(_runtimeV2Table(type))
            .select('sync_id')
            .eq('user_id', _owner())
            .eq('sync_id', syncId)
            .maybeSingle(),
        type,
      ) !=
      null;

  /// Takes a row that can never upload at this revision out of the queue.
  ///
  /// Guarded by content: an edit made meanwhile keeps its own sync claim.
  Future<void> _markLocalOnly(_RuntimeV2Pending row, int remoteRevision) async {
    if (row.type != 'workspace_file') {
      throw ArgumentError.value(row.type, 'type');
    }
    await _db.transaction(() async {
      if (!_sameLocalState(await _currentRow(row.type, row.id), row)) return;
      await (_db.update(
        _db.workspaceFiles,
      )..where((t) => t.id.equals(row.id))).write(
        WorkspaceFilesCompanion(
          // A push-only conflict can let this edit win over a newer server
          // revision. Keep the revision actually weighed so a later pull
          // cannot replace these bytes with that same older remote content.
          localRevision: Value(remoteRevision),
          pendingSync: const Value(false),
          syncDisposition: const Value('localOnly'),
        ),
      );
    });
  }

  /// Whether [current] still says exactly what [sent] captured.
  ///
  /// Local edits leave a queued row's revision alone (see
  /// [runtimeV2EditRevision]), so only the synced content tells an edit made
  /// while a push was in flight apart.
  bool _sameLocalState(_RuntimeV2Pending? current, _RuntimeV2Pending sent) =>
      current != null &&
      (sent.syncId == null || current.syncId == sent.syncId) &&
      current.revision == sent.revision &&
      current.deleted == sent.deleted &&
      _samePayload(current.payload, sent.payload);

  /// [type]'s row [id] as a push would send it now, whether queued or not.
  ///
  /// Null when the row is gone or cannot be sent yet.
  Future<_RuntimeV2Pending?> _currentRow(String type, int id) async =>
      (await _localRows(type, id: id)).firstOrNull;

  /// The queued rows of [type], or only row [id] when given.
  Future<List<_RuntimeV2Pending>> _localRows(
    String type, {
    int? id,
    int afterId = 0,
    int? throughId,
    void Function(int count, int lastId, int horizon)? onPage,
  }) async {
    switch (type) {
      case 'project':
        final rows = await _readLocalPage(
          _db.projects,
          _db.projects.id,
          id == null
              ? _db.projects.pendingSync.equals(true)
              : _db.projects.id.equals(id),
          id: id,
          afterId: afterId,
          throughId: throughId,
          onPage: onPage,
        );
        final folders = await _parentSyncIds(
          _db.folders,
          _db.folders.id,
          _db.folders.syncId,
          {
            for (final row in rows)
              if (row.syncId == null && row.legacyFolderId != null)
                row.legacyFolderId!,
          },
        );
        return [
          for (final row in rows)
            _RuntimeV2Pending(
              type: type,
              id: row.id,
              syncId: row.syncId ?? folders[row.legacyFolderId],
              revision: row.localRevision,
              deleted: row.isDeleted,
              payload: RuntimeV2SyncPayload.project(
                name: row.name,
                icon: row.icon,
                description: row.description,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
              ),
            ),
        ];
      case 'agent_skill':
        final rows = await _readLocalPage(
          _db.agentSkills,
          _db.agentSkills.id,
          id == null
              ? _db.agentSkills.pendingSync.equals(true)
              : _db.agentSkills.id.equals(id),
          id: id,
          afterId: afterId,
          throughId: throughId,
          onPage: onPage,
        );
        return [
          for (final row in rows)
            _RuntimeV2Pending(
              type: type,
              id: row.id,
              syncId: row.syncId,
              revision: row.localRevision,
              deleted: row.isDeleted,
              payload: RuntimeV2SyncPayload.skill(
                name: row.name,
                category: row.category,
                description: row.description,
                frontmatterJson: row.frontmatterJson,
                body: row.body,
                provenance: row.provenance,
                state: row.state,
                pinned: row.pinned,
                contentHash: row.contentHash,
                bundledKey: row.bundledKey,
                bundledVersion: row.bundledVersion,
                bundledContentHash: row.bundledContentHash,
                bundledUpdateAvailable: row.bundledUpdateAvailable,
                createdBy: row.createdBy,
                updatedBy: row.updatedBy,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
                archivedAt: row.archivedAt,
              ),
            ),
        ];
      case 'agent_skill_file':
        final rows = await _readLocalPage(
          _db.agentSkillFiles,
          _db.agentSkillFiles.id,
          id == null
              ? _db.agentSkillFiles.pendingSync.equals(true)
              : _db.agentSkillFiles.id.equals(id),
          id: id,
          afterId: afterId,
          throughId: throughId,
          onPage: onPage,
        );
        final parents = await _parentSyncIds(
          _db.agentSkills,
          _db.agentSkills.id,
          _db.agentSkills.syncId,
          {for (final row in rows) row.skillId},
        );
        final result = <_RuntimeV2Pending>[];
        for (final row in rows) {
          final parentSyncId = parents[row.skillId];
          if (parentSyncId == null) continue;
          result.add(
            _RuntimeV2Pending(
              type: type,
              id: row.id,
              syncId: row.syncId,
              revision: row.localRevision,
              deleted: row.isDeleted,
              parentSyncId: parentSyncId,
              payload: RuntimeV2SyncPayload.skillFile(
                skillSyncId: parentSyncId,
                path: row.path,
                kind: row.kind,
                content: row.content,
                isBinary: row.isBinary,
                sizeBytes: row.sizeBytes,
                contentHash: row.contentHash,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
              ),
            ),
          );
        }
        return result;
      case 'task':
        final rows = await _readLocalPage(
          _db.tasks,
          _db.tasks.id,
          id == null
              ? _db.tasks.pendingSync.equals(true)
              : _db.tasks.id.equals(id),
          id: id,
          afterId: afterId,
          throughId: throughId,
          onPage: onPage,
        );
        final conversations = await _parentSyncIds(
          _db.conversations,
          _db.conversations.id,
          _db.conversations.syncId,
          {
            for (final row in rows)
              if (row.sourceConversationId != null) row.sourceConversationId!,
          },
        );
        final result = <_RuntimeV2Pending>[];
        for (final row in rows) {
          final conversationSyncId = conversations[row.sourceConversationId];
          if (row.sourceConversationId != null && conversationSyncId == null) {
            continue;
          }
          result.add(
            _RuntimeV2Pending(
              type: type,
              id: row.id,
              syncId: row.syncId ?? row.taskUuid,
              revision: row.localRevision,
              deleted: row.isDeleted,
              conversationSyncId: conversationSyncId,
              payload: RuntimeV2SyncPayload.task(
                uuid: row.taskUuid,
                title: row.title,
                notes: row.notes,
                dueAt: row.dueAt,
                allDay: row.allDay,
                priority: row.priority,
                status: row.status,
                completedAt: row.completedAt,
                remindAt: row.remindAt,
                sourceConversationSyncId: conversationSyncId,
                sortOrder: row.sortOrder,
                legacyMemoryUuid: row.legacyMemoryUuid,
                createdBy: row.createdBy,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
                deletedAt: row.deletedAt,
              ),
            ),
          );
        }
        return result;
      case 'workspace_file':
        final rows = await _readLocalPage(
          _db.workspaceFiles,
          _db.workspaceFiles.id,
          id == null
              ? _db.workspaceFiles.pendingSync.equals(true) &
                    (_db.workspaceFiles.syncDisposition
                            .equals('repairRequired')
                            .not() |
                        _db.workspaceFiles.isDeleted.equals(true))
              : _db.workspaceFiles.id.equals(id),
          id: id,
          afterId: afterId,
          throughId: throughId,
          onPage: onPage,
        );
        final projects = await _parentSyncIds(
          _db.projects,
          _db.projects.id,
          _db.projects.syncId,
          {
            for (final row in rows)
              if (row.projectId != null) row.projectId!,
          },
        );
        final conversations = await _parentSyncIds(
          _db.conversations,
          _db.conversations.id,
          _db.conversations.syncId,
          {
            for (final row in rows)
              if (row.conversationId != null) row.conversationId!,
          },
        );
        final attachments = await _parentSyncIds(
          _db.attachments,
          _db.attachments.id,
          _db.attachments.syncId,
          {
            for (final row in rows)
              if (row.attachmentId != null) row.attachmentId!,
          },
        );
        final result = <_RuntimeV2Pending>[];
        for (final row in rows) {
          final scopeSyncId = row.projectId != null
              ? projects[row.projectId]
              : conversations[row.conversationId];
          if (row.scope != 'home' && scopeSyncId == null) continue;
          final attachmentSyncId = attachments[row.attachmentId];
          if (row.attachmentId != null && attachmentSyncId == null) continue;
          result.add(
            _RuntimeV2Pending(
              type: type,
              id: row.id,
              syncId: row.syncId ?? row.fileUuid,
              revision: row.localRevision,
              deleted: row.isDeleted,
              projectSyncId: row.scope == 'project' ? scopeSyncId : null,
              conversationSyncId: row.scope == 'chat' ? scopeSyncId : null,
              file: row,
              payload: RuntimeV2SyncPayload.workspaceFile(
                uuid: row.fileUuid,
                scope: row.scope,
                scopeSyncId: scopeSyncId,
                attachmentSyncId: attachmentSyncId,
                path: row.path,
                name: row.name,
                mimeType: row.mimeType,
                kind: row.kind,
                sizeBytes: row.sizeBytes,
                contentHash: row.contentHash,
                extractedText: row.extractedText,
                origin: row.origin,
                metadata: row.metadata,
                createdAt: row.createdAt,
                updatedAt: row.updatedAt,
                deletedAt: row.deletedAt,
                deletedBy: row.deletedBy,
              ),
            ),
          );
        }
        return result;
      default:
        throw ArgumentError.value(type, 'type');
    }
  }

  /// Bounds both the pending payloads and their snapshot horizon. A scalar
  /// indexed MAX in the first page avoids hydrating another row or scanning
  /// the whole queue into Dart. Inserts above that horizon wait for next cycle.
  Future<List<D>> _readLocalPage<T extends HasResultSet, D>(
    ResultSetImplementation<T, D> table,
    Expression<int> key,
    Expression<bool> filter, {
    required int? id,
    required int afterId,
    required int? throughId,
    required void Function(int count, int lastId, int horizon)? onPage,
  }) async {
    _owner();
    final horizon = CustomExpression<int>(
      '(SELECT COALESCE(MAX(id), 0) FROM "${table.entityName}")',
    );
    final query = _db.select(table).join([])
      ..addColumns([key, horizon])
      ..where(filter);
    if (id == null) {
      query
        ..where(key.isBiggerThanValue(afterId))
        ..orderBy([OrderingTerm.asc(key)])
        ..limit(100);
      if (throughId != null) query.where(key.isSmallerOrEqualValue(throughId));
    } else {
      query.limit(1);
    }
    final results = await query.get();
    _owner();
    if (id == null) {
      onPage?.call(
        results.length,
        results.isEmpty ? afterId : results.last.read(key)!,
        throughId ?? (results.isEmpty ? afterId : results.first.read(horizon)!),
      );
    }
    return [for (final row in results) row.readTable(table)];
  }

  /// Projects only IDs for the at-most-100 children in this page. Parent body,
  /// conversation content and unrelated rows never enter the push snapshot.
  Future<Map<int, String?>> _parentSyncIds<T extends HasResultSet, D>(
    ResultSetImplementation<T, D> table,
    Expression<int> key,
    Expression<String> syncId,
    Set<int> ids,
  ) async {
    if (ids.isEmpty) return const {};
    _owner();
    final query = _db.selectOnly(table)
      ..addColumns([key, syncId])
      ..where(key.isIn(ids));
    final rows = await query.get();
    _owner();
    return {for (final row in rows) row.read(key)!: row.read(syncId)};
  }

  Future<bool> _pushRow(_RuntimeV2Pending row) async {
    final type = row.type;
    final table = _runtimeV2Table(type);
    final syncId = row.syncId ?? RuntimeV2SyncService._uuid.v4();
    if (row.syncId == null || await _storedSyncId(type, row.id) == null) {
      final reserved = _db.transaction(() => _reserveSyncId(row, syncId));
      if (!await reserved) return false;
    }
    final owner = _owner();
    final remote = await _remoteRead(
      _supabase
          .from(table)
          .select()
          .eq('user_id', owner)
          .eq('sync_id', syncId)
          .maybeSingle(),
      type,
    );
    final remoteRevision = remote?['revision'] as int?;
    if (remote != null) {
      final remotePayload = await _encryption.decryptJson(
        EncryptedSyncData(
          encryptedContent: remote['encrypted_data'] as String,
          nonce: remote['nonce'] as String,
        ),
        context: SyncCiphertextContext(
          ownerUserId: owner,
          recordType: table,
          recordId: syncId,
          revision: remoteRevision!,
        ),
      );
      final theirs = _RuntimeV2Remote(
        revision: remoteRevision,
        deleted: remote['is_deleted'] == true,
        payload: remotePayload,
        row: remote,
      );
      if (_samePayload(remotePayload, row.payload) &&
          theirs.deleted == row.deleted) {
        // The upload may have landed on an earlier cycle that stopped before
        // the older copies went.
        if (_keepsNoHistory(row)) await _forgetRemoteHistory(syncId);
        await _ackRow(row, syncId, remoteRevision);
        return true;
      }
      final isLegacyFolderUpgrade =
          type == 'project' &&
          remotePayload['kind'] != 'project' &&
          remotePayload['name'] == row.payload['name'] &&
          remotePayload['icon'] == row.payload['icon'];
      // A queued row sits one revision above the server revision this device
      // last acknowledged, however many edits it holds; any other server
      // revision is another device's write this one has not seen, and the
      // newer of the two edits wins.
      if (!isLegacyFolderUpgrade && remoteRevision != row.revision - 1) {
        if (!_localIsNewer(row, theirs)) {
          _logConflict(row, remoteWon: true, stage: 'push');
          return _takeRemote(row, syncId, theirs);
        }
        _logConflict(
          row,
          remoteWon: false,
          stage: 'push',
          revived: theirs.deleted && !row.deleted,
        );
      }
      // Built on the tombstone or newer than it: the server never undeletes,
      // so the edit goes up under a new identity.
      if (theirs.deleted && !row.deleted) {
        await _revive(row, expectedSyncId: syncId);
        final revived = await _currentRow(type, row.id);
        // Only a row that really took its new identity goes round again.
        return revived != null &&
            revived.syncId != row.syncId &&
            await _pushRow(revived);
      }
    }
    if (remote == null && row.deleted) {
      if (_keepsNoHistory(row)) await _forgetRemoteHistory(syncId);
      await _ackRow(row, syncId, row.revision);
      return true;
    }
    String? blobPath;
    if (row.file != null && !row.deleted) {
      try {
        blobPath = await _uploadCurrentBlob(row.file!, owner, syncId);
      } on _RuntimeV2Unuploadable {
        // This scope knows the server revision this push just read. The
        // queue handler still records and logs the local-only outcome.
        await _markLocalOnly(row, remoteRevision ?? 0);
        rethrow;
      }
    }
    final nextRevision = (remoteRevision ?? 0) + 1;
    final write = await _wireRow(row, owner, syncId, remoteRevision, blobPath);
    _owner();
    await _remoteWrite(
      _supabase.from(table).upsert(write, onConflict: 'user_id,sync_id'),
      type,
    );
    final ack = await _remoteRead(
      _supabase
          .from(table)
          .select('revision,is_deleted')
          .eq('user_id', owner)
          .eq('sync_id', syncId)
          .maybeSingle(),
      type,
    );
    if (ack?['revision'] != nextRevision || ack?['is_deleted'] != row.deleted) {
      throw StateError('runtime_v2_ack_unknown:$type');
    }
    // Before the ack: when this fails, the row stays queued and the next
    // cycle's same-payload path removes the older copies.
    if (_keepsNoHistory(row)) await _forgetRemoteHistory(syncId);
    await _ackRow(row, syncId, nextRevision);
    return true;
  }

  /// Encrypts [row] as the write that follows server revision [remote].
  Future<Map<String, Object?>> _wireRow(
    _RuntimeV2Pending row,
    String owner,
    String syncId,
    int? remote, [
    String? blobPath,
  ]) async {
    final type = row.type;
    final revision = (remote ?? 0) + 1;
    final encrypted = await _encryption.encryptJson(
      row.payload,
      context: SyncCiphertextContext(
        ownerUserId: owner,
        recordType: _runtimeV2Table(type),
        recordId: syncId,
        revision: revision,
      ),
    );
    return {
      'user_id': owner,
      'sync_id': syncId,
      'encrypted_data': encrypted.encryptedContent,
      'nonce': encrypted.nonce,
      'is_deleted': row.deleted,
      'revision': revision,
      'base_revision': remote ?? -1,
      'updated_at': DateTime.now().toUtc().toIso8601String(),
      if (type == 'agent_skill_file') 'skill_sync_id': row.parentSyncId,
      if (type == 'task') 'conversation_sync_id': row.conversationSyncId,
      if (type == 'workspace_file') ...{
        'project_sync_id': row.projectSyncId,
        'conversation_sync_id': row.conversationSyncId,
        'blob_path': blobPath,
      },
    };
  }

  /// Whether [row] is a workspace file that keeps no version history
  /// ([workspaceKeepsNoHistory]).
  bool _keepsNoHistory(_RuntimeV2Pending row) =>
      row.type == 'workspace_file' &&
      workspaceKeepsNoHistory(
        '${row.payload['scope']}',
        '${row.payload['path']}',
      );

  /// Atomically retires unreferenced keys on the server. A successful purge
  /// keeps any unknown issued PUT obligation in the service-owned retry ledger.
  Future<void> _forgetRemoteHistory(String syncId) async {
    _owner();
    final receipt = await _generationBlobStore.forgetWorkspaceHistory(syncId);
    _owner();
    await refreshRemoteCleanupPendingCount();
    AppLogger.instance.event(
      receipt.pendingCount == 0
          ? LogEvents.syncWorkspaceHistoryForgetOk
          : LogEvents.syncPushBatchDegraded,
      fields: {
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'count': LogValue.count(receipt.deletedCount),
        'pendingCount': LogValue.count(receipt.pendingCount),
      },
    );
  }

  /// Applies [remote], newer than queued [row], here as a pull would.
  ///
  /// The row leaves the queue either way: a remote write with nowhere to
  /// live here (its parent is deleted on this device) still beat the edit.
  /// Returns whether anything went up.
  Future<bool> _takeRemote(
    _RuntimeV2Pending row,
    String syncId,
    _RuntimeV2Remote remote,
  ) async {
    if (row.type == 'project' &&
        remote.payload['kind'] != 'project' &&
        !remote.deleted) {
      await _adoptLegacyFolder(row, remote);
      final adopted = await _currentRow(row.type, row.id);
      // Only a row that really took the folder on goes round again.
      return adopted != null &&
          adopted.revision == remote.revision + 1 &&
          await _pushRow(adopted);
    }
    await _applyRemote(row.type, syncId, remote, replacing: row);
    return false;
  }

  /// Takes a newer legacy folder's name and icon into queued project [row].
  ///
  /// A folder-shaped row has no project to apply to, and it still has to be
  /// upgraded to the project shape, so the adopted project goes up on top.
  Future<void> _adoptLegacyFolder(
    _RuntimeV2Pending row,
    _RuntimeV2Remote remote,
  ) async {
    final name = _runtimeV2RequiredString(remote.payload, 'name');
    await (_db.update(
      _db.projects,
    )..where((t) => t.id.equals(row.id) & t.pendingSync.equals(true))).write(
      ProjectsCompanion(
        name: Value(name),
        icon: Value(remote.payload['icon'] as String?),
        updatedAt: Value(
          _runtimeV2Date(remote.payload['updated_at']) ??
              _runtimeV2RequiredDate(remote.row['updated_at'], 'updated_at'),
        ),
        localRevision: Value(remote.revision + 1),
      ),
    );
  }

  bool _samePayload(Map<String, dynamic> remote, Map<String, Object?> local) {
    if (remote.length != local.length) return false;
    for (final entry in local.entries) {
      if (remote[entry.key] != entry.value) return false;
    }
    return true;
  }

  Future<bool> _isPending(String type, int id) async {
    final table = switch (type) {
      'project' => 'projects',
      'agent_skill' => 'agent_skills',
      'agent_skill_file' => 'agent_skill_files',
      'task' => 'tasks',
      'workspace_file' => 'workspace_files',
      _ => throw ArgumentError.value(type, 'type'),
    };
    final result = await _db
        .customSelect(
          'SELECT pending_sync FROM $table WHERE id = ?',
          variables: [Variable(id)],
        )
        .getSingleOrNull();
    return result?.read<bool>('pending_sync') ?? false;
  }

  Future<String?> _storedSyncId(String type, int id) async {
    switch (type) {
      case 'project':
        return _readStoredSyncId(
          _db.projects,
          _db.projects.id,
          _db.projects.syncId,
          id,
        );
      case 'agent_skill':
        return _readStoredSyncId(
          _db.agentSkills,
          _db.agentSkills.id,
          _db.agentSkills.syncId,
          id,
        );
      case 'agent_skill_file':
        return _readStoredSyncId(
          _db.agentSkillFiles,
          _db.agentSkillFiles.id,
          _db.agentSkillFiles.syncId,
          id,
        );
      case 'task':
        return _readStoredSyncId(_db.tasks, _db.tasks.id, _db.tasks.syncId, id);
      case 'workspace_file':
        return _readStoredSyncId(
          _db.workspaceFiles,
          _db.workspaceFiles.id,
          _db.workspaceFiles.syncId,
          id,
        );
      default:
        throw ArgumentError.value(type, 'type');
    }
  }

  /// Checks a captured row's identity without rehydrating its content.
  Future<String?> _readStoredSyncId<T extends HasResultSet, D>(
    ResultSetImplementation<T, D> table,
    Expression<int> key,
    Expression<String> syncId,
    int id,
  ) async {
    final query = _db.selectOnly(table)
      ..addColumns([syncId])
      ..where(key.equals(id));
    return (await query.getSingleOrNull())?.read(syncId);
  }

  Future<bool> _reserveSyncId(_RuntimeV2Pending row, String syncId) async {
    final id = row.id;
    final revision = row.revision;
    final updated = switch (row.type) {
      'project' =>
        await (_db.update(_db.projects)..where(
              (t) =>
                  t.id.equals(id) &
                  t.localRevision.equals(revision) &
                  t.syncId.isNull(),
            ))
            .write(ProjectsCompanion(syncId: Value(syncId))),
      'agent_skill' =>
        await (_db.update(_db.agentSkills)..where(
              (t) =>
                  t.id.equals(id) &
                  t.localRevision.equals(revision) &
                  t.syncId.isNull(),
            ))
            .write(AgentSkillsCompanion(syncId: Value(syncId))),
      'agent_skill_file' =>
        await (_db.update(_db.agentSkillFiles)..where(
              (t) =>
                  t.id.equals(id) &
                  t.localRevision.equals(revision) &
                  t.syncId.isNull(),
            ))
            .write(AgentSkillFilesCompanion(syncId: Value(syncId))),
      'task' =>
        await (_db.update(_db.tasks)..where(
              (t) =>
                  t.id.equals(id) &
                  t.localRevision.equals(revision) &
                  t.syncId.isNull(),
            ))
            .write(TasksCompanion(syncId: Value(syncId))),
      'workspace_file' =>
        await (_db.update(_db.workspaceFiles)..where(
              (t) =>
                  t.id.equals(id) &
                  t.localRevision.equals(revision) &
                  t.syncId.isNull(),
            ))
            .write(WorkspaceFilesCompanion(syncId: Value(syncId))),
      _ => throw ArgumentError.value(row.type, 'type'),
    };
    if (updated == 1 && row.type == 'project') {
      // Its unsent folder is the same cloud row, never a second, empty project.
      const unsent =
          'SELECT f.id FROM folders f JOIN projects p ON p.legacy_folder_id = '
          'f.id WHERE p.id = ? AND p.is_deleted = 0 AND f.sync_id IS NULL';
      for (final change in [
        "DELETE FROM sync_queue WHERE entity_type = 'folder' AND entity_id",
        'UPDATE folders SET pending_sync = 0, sync_id = (SELECT sync_id FROM '
            'projects WHERE legacy_folder_id = folders.id) WHERE id',
      ]) {
        await _db.customStatement('$change IN ($unsent)', [id]);
      }
    }
    return updated == 1;
  }

  /// Records that the server holds [row] at [revision].
  ///
  /// The row leaves the queue only while it still says exactly what went up.
  /// An edit made meanwhile keeps it queued one revision above [revision],
  /// so the next push sends the edit on top of this one.
  Future<void> _ackRow(
    _RuntimeV2Pending row,
    String syncId,
    int revision,
  ) => _db.transaction(() async {
    _owner();
    final current = await _currentRow(row.type, row.id);
    // An acknowledgement owns its physical sync identity, never a row that
    // another operation rekeyed or already advanced while the request awaited.
    if (current == null || current.syncId != syncId) return;
    if (current.revision > revision + 1 ||
        (!await _isPending(row.type, row.id) && current.revision > revision)) {
      return;
    }
    final acked = _sameLocalState(current, row);
    final id = row.id;
    final localRevision = Value(acked ? revision : revision + 1);
    final pendingSync = acked ? const Value(false) : const Value<bool>.absent();
    switch (row.type) {
      case 'project':
        await (_db.update(_db.projects)..where((t) => t.id.equals(id))).write(
          ProjectsCompanion(
            syncId: Value(syncId),
            localRevision: localRevision,
            pendingSync: pendingSync,
          ),
        );
      case 'agent_skill':
        await (_db.update(
          _db.agentSkills,
        )..where((t) => t.id.equals(id))).write(
          AgentSkillsCompanion(
            syncId: Value(syncId),
            localRevision: localRevision,
            pendingSync: pendingSync,
          ),
        );
      case 'agent_skill_file':
        await (_db.update(
          _db.agentSkillFiles,
        )..where((t) => t.id.equals(id))).write(
          AgentSkillFilesCompanion(
            syncId: Value(syncId),
            localRevision: localRevision,
            pendingSync: pendingSync,
          ),
        );
      case 'task':
        await (_db.update(_db.tasks)..where((t) => t.id.equals(id))).write(
          TasksCompanion(
            syncId: Value(syncId),
            localRevision: localRevision,
            pendingSync: pendingSync,
          ),
        );
      case 'workspace_file':
        await (_db.update(
          _db.workspaceFiles,
        )..where((t) => t.id.equals(id))).write(
          WorkspaceFilesCompanion(
            syncId: Value(syncId),
            localRevision: localRevision,
            pendingSync: pendingSync,
            syncDisposition: acked
                ? const Value('acknowledged')
                : const Value.absent(),
          ),
        );
    }
  });

  Future<String?> _uploadCurrentBlob(
    WorkspaceFile file,
    String owner,
    String syncId,
  ) async {
    if (file.attachmentId != null) return null;
    if (file.sizeBytes > _runtimeV2SyncMaxBlobBytes) {
      throw const _RuntimeV2Unuploadable('runtime_v2_blob_too_large');
    }
    final storage = await _storage();
    final locator = p.isAbsolute(file.storagePath)
        ? await _adoptPointer(storage, file)
        : file.storagePath;
    final bytes = await _readCurrentWorkspaceBytes(storage.absolute(locator));
    if (bytes.length != file.sizeBytes ||
        sha256.convert(bytes).toString() != file.contentHash) {
      throw StateError('runtime_v2_blob_changed');
    }
    // Revision numbers are per device, and another device's upload for the
    // same number may be what the server row points at right now. A key of
    // its own means a push that then loses the row write overwrites nothing.
    final segment =
        '${file.currentRevision}-${RuntimeV2SyncService._uuid.v4()}';
    final path =
        '$owner/workspace/$syncId/$segment/v${_encryption.authorizedWriteFormat}/file.bin';
    final encrypted = await _encryption.encryptAttachmentData(
      Uint8List.fromList(bytes),
      context: SyncCiphertextContext(
        ownerUserId: owner,
        recordType: 'sync_workspace_files',
        recordId: syncId,
        revision: 1,
      ),
    );
    final nonce = base64.decode(encrypted.nonce);
    final content = encrypted.encryptedContent.codeUnits;
    final combined = Uint8List(nonce.length + content.length)
      ..setRange(0, nonce.length, nonce)
      ..setRange(nonce.length, nonce.length + content.length, content);
    // Up to 25 MiB, and reading it took a while.
    await requireSyncOn?.call();
    _owner();
    return _putGenerationBlob(path, combined);
  }

  /// Moves a v58 pointer row's bytes into workspace storage before upload.
  ///
  /// Sync uploads only store-owned revision blobs. Returns the new locator,
  /// already written to the row. Bytes that no longer match the row's queued
  /// size and hash are recorded and retried next cycle, so the payload that
  /// goes up always describes the blob that goes with it.
  Future<String> _adoptPointer(
    WorkspaceStoragePaths storage,
    WorkspaceFile file,
  ) => storage.runAdmitted(() async {
    storage.bindPublicationDatabase(_db);
    final AdoptedWorkspaceBlob blob;
    try {
      blob = await storage.adoptPointer(file, identity: _db.localDataIdentity);
    } on WorkspaceException catch (error) {
      throw _RuntimeV2Unuploadable(error.errorCode);
    } on FormatException {
      // The pointer resolves outside the old root its legacy id vouches for.
      throw const _RuntimeV2Unuploadable(AppErrorCode.workspacePathInvalid);
    }
    try {
      await _db.transaction(() async {
        _owner();
        final updated =
            await (_db.update(_db.workspaceFiles)..where(
                  (t) =>
                      t.id.equals(file.id) &
                      t.fileUuid.equals(file.fileUuid) &
                      t.localRevision.equals(file.localRevision) &
                      t.storagePath.equals(file.storagePath),
                ))
                .write(
                  WorkspaceFilesCompanion(
                    storagePath: Value(blob.locator),
                    sizeBytes: Value(blob.sizeBytes),
                    contentHash: Value(blob.contentHash),
                  ),
                );
        if (updated != 1) throw StateError('runtime_v2_local_changed');
        await (_db.update(_db.workspaceFileRevisions)..where(
              (t) =>
                  t.fileId.equals(file.id) &
                  t.revisionNumber.equals(file.currentRevision) &
                  t.storagePath.equals(file.storagePath),
            ))
            .write(
              WorkspaceFileRevisionsCompanion(
                storagePath: Value(blob.locator),
                sizeBytes: Value(blob.sizeBytes),
                contentHash: Value(blob.contentHash),
              ),
            );
        await storage.consumePublication(blob.locator);
      });
    } catch (error, stack) {
      await storage.rejectPublication(
        blob.locator,
        preservePrimaryFailure: true,
      );
      Error.throwWithStackTrace(error, stack);
    }
    await storage.finishPublication(blob.locator);
    if (blob.sizeBytes != file.sizeBytes ||
        blob.contentHash != file.contentHash) {
      throw StateError('runtime_v2_blob_changed');
    }
    return blob.locator;
  });
}

/// A stable code for a contained row failure, when the error carries one.
///
/// Runtime-sync state errors carry source-literal codes; anything else is
/// described by the logger's error type alone.
String? _runtimeV2ErrorCode(Object error) => switch (error) {
  LoggableError(:final errorCode) => errorCode,
  StateError(:final message) when message.startsWith('runtime_v2_') => message,
  _ => null,
};
