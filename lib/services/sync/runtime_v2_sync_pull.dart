// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_service.dart';

extension _RuntimeV2SyncPull on RuntimeV2SyncService {
  Future<RuntimeV2SyncOutcome> _pullType(String type, BigInt horizon) async {
    final cursor = await _cursors.getCursor(type);
    final lower = cursor.isV2 ? cursor.changeSeq! : BigInt.zero;
    if (lower >= horizon) {
      return type == 'task'
          ? reconcileDeviceTaskReminders()
          : const RuntimeV2SyncOutcome();
    }
    final table = _runtimeV2Table(type);
    var pulled = 0;
    var deferred = 0;
    var failed = 0;
    var safeHorizon = horizon;
    final quarantined = <SyncQuarantinedRow>[];
    DateTime? lastUpdatedAt;
    await for (final page in SyncRemotePager.pages(
      buildQuery: () {
        var query = _supabase.from(table).select().eq('user_id', _owner());
        if (lower > BigInt.zero) {
          query = query.gt('change_seq', lower.toString());
        }
        return query;
      },
      keyset: SyncRemoteKeyset.sequence(upperBound: horizon),
      boundPage: (operation) => _remoteRead(operation, type),
    )) {
      for (final remote in page) {
        _owner();
        try {
          final syncId = remote['sync_id'] as String;
          final revision = remote['revision'] as int;
          final payload = await _encryption.decryptJson(
            EncryptedSyncData(
              encryptedContent: remote['encrypted_data'] as String,
              nonce: remote['nonce'] as String,
            ),
            context: SyncCiphertextContext(
              ownerUserId: _owner(),
              recordType: table,
              recordId: syncId,
              revision: revision,
            ),
          );
          if (type == 'project' && payload['kind'] != 'project') continue;
          if (await _applyRemote(
            type,
            syncId,
            _RuntimeV2Remote(
              revision: revision,
              deleted: remote['is_deleted'] as bool? ?? false,
              payload: payload,
              row: remote,
            ),
          )) {
            pulled++;
          }
        } on SyncOwnershipException {
          rethrow;
        } on BoundedRemoteTimeout {
          rethrow;
        } catch (error) {
          final sequence = BigInt.parse('${remote['change_seq']}');
          final beforeFailed = sequence - BigInt.one;
          if (beforeFailed < safeHorizon) safeHorizon = beforeFailed;
          final dependency = error is RuntimeV2SyncDependencyMissing;
          if (dependency) {
            deferred++;
          } else {
            failed++;
          }
          quarantined.add(
            SyncQuarantinedRow(
              entityType: type,
              syncRef: LogRef.uuid(remote['sync_id']).token,
              step: dependency ? 'deferred_parent' : 'runtime_apply',
              summary: dependency ? 'missing_parent' : 'runtime_apply_failed',
              serverUpdatedAt: _runtimeV2Date(remote['updated_at']),
            ),
          );
          AppLogger.instance.event(
            LogEvents.syncPullDegraded,
            fields: {
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncPullOutcomeUnknown,
              ),
              if (error is RuntimeV2SyncDependencyMissing)
                'parentType': LogValue.token(error.parentType),
              'entityType': LogValue.token(type),
              'syncRef': LogValue.ref(LogRef.uuid(remote['sync_id'])),
              'reason': LogValue.token(
                dependency ? 'deferred_parent' : 'runtime_apply_failed',
              ),
            },
            error: error,
          );
        }
        final updatedAt = _runtimeV2Date(remote['updated_at']);
        if (updatedAt != null &&
            (lastUpdatedAt == null || updatedAt.isAfter(lastUpdatedAt))) {
          lastUpdatedAt = updatedAt;
        }
      }
    }
    final reminders = type == 'task'
        ? await reconcileDeviceTaskReminders()
        : const RuntimeV2SyncOutcome();
    _owner();
    if (reminders.deviceReminderRetryCount == 0) {
      await _cursors.setChangeSeqCursor(
        type,
        safeHorizon < lower ? lower : safeHorizon,
        maxUpdatedAt: lastUpdatedAt,
      );
    }
    return RuntimeV2SyncOutcome(
      changedCount: pulled,
      deferredCount: deferred,
      failedCount: failed,
      quarantined: List.unmodifiable(quarantined),
      unavailableDeviceReminders: reminders.unavailableDeviceReminders,
      deviceReminderRetryCount: reminders.deviceReminderRetryCount,
    );
  }

  /// Writes [remote] into the local row with its sync identity.
  ///
  /// [replacing] is a queued local state a push already found older than
  /// [remote]; the pull settles any other queued row itself.
  Future<bool> _applyRemote(
    String type,
    String syncId,
    _RuntimeV2Remote remote, {
    _RuntimeV2Pending? replacing,
  }) async {
    if (type == 'workspace_file') {
      return _applyWorkspaceFile(syncId, remote, replacing);
    }
    // Ciphertext and blob transfer finish before this boundary. All remaining
    // reads, conflict decisions and mutations share one SQLite transaction, so
    // an edit/rekey admitted before commit is weighed using its current state.
    return _db.transaction(() async {
      _owner();
      if (replacing != null) {
        final current = await _currentRow(type, replacing.id);
        if (current == null || current.syncId != syncId) return false;
      }
      return switch (type) {
        'project' => _applyProject(syncId, remote, replacing),
        'agent_skill' => _applySkillIdentity(syncId, remote, replacing),
        'agent_skill_file' => _applySkillFileIdentity(
          syncId,
          remote,
          replacing,
        ),
        'task' => _applyTask(syncId, remote, replacing),
        _ => throw ArgumentError.value(type, 'type'),
      };
    });
  }

  /// Whether [remote] should replace local row [id].
  ///
  /// A row queued here meets a remote write it was not built on only when the
  /// server revision reached its own; the newest edit then wins
  /// ([_settleQueued]). An older server revision is the one the queued edit
  /// already builds on. [queued] is the row's queued state when the caller
  /// has already read it.
  Future<bool> _canApply(
    String type,
    int id,
    int localRevision,
    bool pendingSync,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing, {
    _RuntimeV2Pending? queued,
  }) async {
    if (!pendingSync) return remote.revision > localRevision;
    final local = queued ?? await _currentRow(type, id);
    // Its parent has no sync identity yet; it gets one on a later push.
    if (local == null) throw RuntimeV2SyncDependencyMissing(type);
    if (local.file?.syncDisposition == 'repairRequired' &&
        !remote.deleted &&
        _samePayload(remote.payload, local.payload)) {
      // Matching remote metadata repairs only after its bytes are downloaded,
      // verified and published by the final workspace transaction below.
      return true;
    }
    if (_samePayload(remote.payload, local.payload) &&
        local.deleted == remote.deleted) {
      await _ackRow(local, local.syncId!, remote.revision);
      return false;
    }
    if (remote.revision < local.revision) return false;
    return _settleQueued(local, remote);
  }

  Future<bool> _applyProject(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing,
  ) async {
    final revision = remote.revision;
    final deleted = remote.deleted;
    final data = remote.payload;
    final existing = await (_db.select(
      _db.projects,
    )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
    if (existing != null &&
        !await _canApply(
          'project',
          existing.id,
          existing.localRevision,
          existing.pendingSync,
          remote,
          replacing,
        )) {
      return false;
    }
    if (existing == null && deleted) return false;
    final folder = await (_db.select(
      _db.folders,
    )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
    await _db.transaction(() async {
      _owner();
      if (existing == null) {
        await _db
            .into(_db.projects)
            .insert(
              ProjectsCompanion.insert(
                name: _runtimeV2RequiredString(data, 'name'),
                description: Value(data['description'] as String?),
                icon: Value(data['icon'] as String?),
                createdAt: Value(
                  _runtimeV2RequiredDate(data['created_at'], 'created_at'),
                ),
                updatedAt: Value(
                  _runtimeV2RequiredDate(data['updated_at'], 'updated_at'),
                ),
                legacyFolderId: Value(folder?.id),
                syncId: Value(syncId),
                localRevision: Value(revision),
              ),
            );
      } else {
        await (_db.update(
          _db.projects,
        )..where((t) => t.id.equals(existing.id))).write(
          ProjectsCompanion(
            name: Value(_runtimeV2RequiredString(data, 'name')),
            description: Value(data['description'] as String?),
            icon: Value(data['icon'] as String?),
            updatedAt: Value(
              _runtimeV2RequiredDate(data['updated_at'], 'updated_at'),
            ),
            isDeleted: Value(deleted),
            localRevision: Value(revision),
            pendingSync: const Value(false),
          ),
        );
      }
      final project = await (_db.select(
        _db.projects,
      )..where((t) => t.syncId.equals(syncId))).getSingle();
      if (folder != null) {
        await (_db.update(_db.conversations)..where(
              (t) =>
                  t.folderId.equals(folder.id) &
                  (deleted
                      ? t.projectId.equals(project.id)
                      : t.projectId.isNull()),
            ))
            .write(
              ConversationsCompanion(
                projectId: Value(deleted ? null : project.id),
              ),
            );
      }
    });
    return true;
  }

  Future<bool> _applySkill(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing, {
    bool compare = true,
  }) async {
    final revision = remote.revision;
    final deleted = remote.deleted;
    final data = remote.payload;
    final existing = await (_db.select(
      _db.agentSkills,
    )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
    if (compare &&
        existing != null &&
        !await _canApply(
          'agent_skill',
          existing.id,
          existing.localRevision,
          existing.pendingSync,
          remote,
          replacing,
        )) {
      return false;
    }
    if (existing == null && deleted) return false;
    final requestedName = _runtimeV2RequiredString(data, 'name');
    final name = deleted
        ? requestedName
        : await _reserveSkillName(
            requested: requestedName,
            syncId: syncId,
            bundledKey: data['bundled_key'] as String?,
            replacingId: existing?.id,
          );
    final renamed = name != requestedName;
    final incomingFrontmatter = _runtimeV2RequiredString(
      data,
      'frontmatter_json',
    );
    final frontmatter = renamed
        ? jsonEncode(
            Map<String, Object?>.from(jsonDecode(incomingFrontmatter) as Map)
              ..['name'] = name,
          )
        : incomingFrontmatter;
    final incomingUpdatedAt = _runtimeV2RequiredDate(
      data['updated_at'],
      'updated_at',
    );
    final updatedAt = renamed
        ? incomingUpdatedAt.add(const Duration(microseconds: 1))
        : incomingUpdatedAt;
    _owner();
    if (existing == null) {
      await _db
          .into(_db.agentSkills)
          .insert(
            AgentSkillsCompanion.insert(
              name: name,
              category: Value(data['category'] as String?),
              description: _runtimeV2RequiredString(data, 'description'),
              frontmatterJson: frontmatter,
              body: data['body'] as String? ?? '',
              provenance: _runtimeV2RequiredString(data, 'provenance'),
              state: Value(data['state'] as String? ?? 'active'),
              pinned: Value(data['pinned'] as bool? ?? false),
              contentHash: _runtimeV2RequiredString(data, 'content_hash'),
              bundledKey: Value(data['bundled_key'] as String?),
              bundledVersion: Value(data['bundled_version'] as String?),
              bundledContentHash: Value(
                data['bundled_content_hash'] as String?,
              ),
              bundledUpdateAvailable: Value(
                data['bundled_update_available'] as bool? ?? false,
              ),
              createdBy: _runtimeV2RequiredString(data, 'created_by'),
              updatedBy: _runtimeV2RequiredString(data, 'updated_by'),
              createdAt: Value(
                _runtimeV2RequiredDate(data['created_at'], 'created_at'),
              ),
              updatedAt: Value(updatedAt),
              archivedAt: Value(_runtimeV2Date(data['archived_at'])),
              syncId: Value(syncId),
              localRevision: Value(renamed ? revision + 1 : revision),
              pendingSync: Value(renamed),
            ),
          );
    } else {
      await (_db.update(
        _db.agentSkills,
      )..where((t) => t.id.equals(existing.id))).write(
        AgentSkillsCompanion(
          name: Value(name),
          category: Value(data['category'] as String?),
          description: Value(_runtimeV2RequiredString(data, 'description')),
          frontmatterJson: Value(frontmatter),
          body: Value(data['body'] as String? ?? ''),
          provenance: Value(_runtimeV2RequiredString(data, 'provenance')),
          state: Value(data['state'] as String? ?? 'active'),
          // Accepted remote edits invalidate local receipt authority, even
          // when another device returns the skill to the same visible state.
          currentVersion: Value(existing.currentVersion + 1),
          pinned: Value(data['pinned'] as bool? ?? false),
          contentHash: Value(_runtimeV2RequiredString(data, 'content_hash')),
          bundledKey: Value(data['bundled_key'] as String?),
          bundledVersion: Value(data['bundled_version'] as String?),
          bundledContentHash: Value(data['bundled_content_hash'] as String?),
          bundledUpdateAvailable: Value(
            data['bundled_update_available'] as bool? ?? false,
          ),
          updatedBy: Value(_runtimeV2RequiredString(data, 'updated_by')),
          updatedAt: Value(updatedAt),
          archivedAt: Value(_runtimeV2Date(data['archived_at'])),
          isDeleted: Value(deleted),
          localRevision: Value(renamed ? revision + 1 : revision),
          pendingSync: Value(renamed),
        ),
      );
    }
    final published = await (_db.select(
      _db.agentSkills,
    )..where((row) => row.syncId.equals(syncId))).getSingle();
    if (renamed) {
      await _rememberIdentityAlias(
        'agent_skill_name',
        syncId,
        published.id,
        revision,
        requestedName,
      );
    }
    await _refreshRenamedSkillHash(published.id);
    return true;
  }

  Future<bool> _applySkillFile(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing, {
    bool compare = true,
    bool arbitratePath = false,
  }) async {
    final revision = remote.revision;
    final deleted = remote.deleted;
    final data = remote.payload;
    final existing = await (_db.select(
      _db.agentSkillFiles,
    )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
    if (compare &&
        existing != null &&
        !await _canApply(
          'agent_skill_file',
          existing.id,
          existing.localRevision,
          existing.pendingSync,
          remote,
          replacing,
        )) {
      return false;
    }
    if (existing == null && deleted) return false;
    final parentSyncId = _runtimeV2RequiredString(data, 'skill_sync_id');
    // A tombstone keeps its row's own parent, which may be deleted here too;
    // requiring it live would reject the deletion on every pull.
    final parent = deleted ? null : await _skillForRemoteIdentity(parentSyncId);
    if (!deleted && parent == null) {
      throw const RuntimeV2SyncDependencyMissing('skill');
    }
    // The head tombstone hides its support files, but a winning child still
    // needs its content and remote base acknowledged. Refusing it here strands
    // an older local intent forever because deleted heads are not uploaded.
    _owner();
    final requestedPath = _runtimeV2RequiredString(data, 'path');
    final reservedPath = !deleted && arbitratePath
        ? await _reserveSkillFilePath(
            parent: parent!,
            requested: requestedPath,
            syncId: syncId,
            replacingId: existing?.id,
          )
        : requestedPath;
    final renamed = reservedPath != requestedPath;
    final incomingUpdatedAt = _runtimeV2RequiredDate(
      data['updated_at'],
      'updated_at',
    );
    final updatedAt = renamed
        ? incomingUpdatedAt.add(const Duration(microseconds: 1))
        : incomingUpdatedAt;
    if (existing == null) {
      await _db
          .into(_db.agentSkillFiles)
          .insert(
            AgentSkillFilesCompanion.insert(
              skillId: parent!.id,
              path: reservedPath,
              kind: _runtimeV2RequiredString(data, 'kind'),
              content: data['content'] as String? ?? '',
              isBinary: Value(data['is_binary'] as bool? ?? false),
              sizeBytes: data['size_bytes'] as int,
              contentHash: _runtimeV2RequiredString(data, 'content_hash'),
              createdAt: Value(
                _runtimeV2RequiredDate(data['created_at'], 'created_at'),
              ),
              updatedAt: Value(updatedAt),
              syncId: Value(syncId),
              localRevision: Value(renamed ? revision + 1 : revision),
              pendingSync: Value(renamed),
            ),
          );
    } else {
      await (_db.update(
        _db.agentSkillFiles,
      )..where((t) => t.id.equals(existing.id))).write(
        AgentSkillFilesCompanion(
          skillId: parent == null ? const Value.absent() : Value(parent.id),
          path: Value(reservedPath),
          kind: Value(_runtimeV2RequiredString(data, 'kind')),
          content: Value(data['content'] as String? ?? ''),
          isBinary: Value(data['is_binary'] as bool? ?? false),
          sizeBytes: Value(data['size_bytes'] as int),
          contentHash: Value(_runtimeV2RequiredString(data, 'content_hash')),
          updatedAt: Value(updatedAt),
          isDeleted: Value(deleted),
          localRevision: Value(renamed ? revision + 1 : revision),
          pendingSync: Value(renamed),
        ),
      );
    }
    await _refreshRenamedSkillHash(parent?.id ?? existing!.skillId);
    return true;
  }

  Future<bool> _applyTask(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing,
  ) async {
    final revision = remote.revision;
    final deleted = remote.deleted;
    final data = remote.payload;
    final existing = await (_db.select(
      _db.tasks,
    )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
    if (existing != null &&
        !await _canApply(
          'task',
          existing.id,
          existing.localRevision,
          existing.pendingSync,
          remote,
          replacing,
        )) {
      return false;
    }
    if (existing == null && deleted) return false;
    final sourceSyncId = data['source_conversation_sync_id'] as String?;
    final source = sourceSyncId == null || deleted
        ? null
        : await (_db.select(
            _db.conversations,
          )..where((t) => t.syncId.equals(sourceSyncId))).getSingleOrNull();
    if (sourceSyncId != null && !deleted && source == null) {
      throw const RuntimeV2SyncDependencyMissing('conversation');
    }
    // A task outlives its chat: deleting a chat here unlinks its tasks
    // (deleteConversationChildrenCascade), so a pulled link to a deleted chat
    // is dropped the same way instead of rejecting the task on every pull.
    // A tombstone keeps whatever link its row has.
    final sourceId = source == null || source.isDeleted ? null : source.id;
    _owner();
    if (existing == null) {
      await _db
          .into(_db.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: _runtimeV2RequiredString(data, 'task_uuid'),
              title: _runtimeV2RequiredString(data, 'title'),
              notes: Value(data['notes'] as String?),
              dueAt: Value(_runtimeV2Date(data['due_at'])),
              allDay: Value(data['all_day'] as bool? ?? false),
              priority: Value(data['priority'] as String? ?? 'none'),
              status: Value(data['status'] as String? ?? 'open'),
              completedAt: Value(_runtimeV2Date(data['completed_at'])),
              remindAt: Value(_runtimeV2Date(data['remind_at'])),
              sourceConversationId: Value(sourceId),
              sortOrder: Value(data['sort_order'] as int? ?? 0),
              legacyMemoryUuid: Value(data['legacy_memory_uuid'] as String?),
              createdBy: Value(data['created_by'] as String? ?? 'user'),
              createdAt: Value(
                _runtimeV2RequiredDate(data['created_at'], 'created_at'),
              ),
              updatedAt: Value(
                _runtimeV2RequiredDate(data['updated_at'], 'updated_at'),
              ),
              deletedAt: Value(_runtimeV2Date(data['deleted_at'])),
              syncId: Value(syncId),
              localRevision: Value(revision),
            ),
          );
    } else {
      await (_db.update(
        _db.tasks,
      )..where((t) => t.id.equals(existing.id))).write(
        TasksCompanion(
          title: Value(_runtimeV2RequiredString(data, 'title')),
          notes: Value(data['notes'] as String?),
          dueAt: Value(_runtimeV2Date(data['due_at'])),
          allDay: Value(data['all_day'] as bool? ?? false),
          priority: Value(data['priority'] as String? ?? 'none'),
          status: Value(data['status'] as String? ?? 'open'),
          completedAt: Value(_runtimeV2Date(data['completed_at'])),
          remindAt: Value(_runtimeV2Date(data['remind_at'])),
          sourceConversationId: deleted
              ? const Value.absent()
              : Value(sourceId),
          sortOrder: Value(data['sort_order'] as int? ?? 0),
          legacyMemoryUuid: Value(data['legacy_memory_uuid'] as String?),
          updatedAt: Value(
            _runtimeV2RequiredDate(data['updated_at'], 'updated_at'),
          ),
          deletedAt: Value(_runtimeV2Date(data['deleted_at'])),
          isDeleted: Value(deleted),
          localRevision: Value(revision),
          pendingSync: const Value(false),
        ),
      );
    }
    return true;
  }

  Future<bool> _applyWorkspaceFile(
    String syncId,
    _RuntimeV2Remote remote,
    _RuntimeV2Pending? replacing,
  ) async {
    final admittedStorage = await _storage();
    var retirementPending = false;
    final applied = await admittedStorage.runAdmitted(() async {
      final revision = remote.revision;
      final deleted = remote.deleted;
      final data = remote.payload;
      final existing = await (_db.select(
        _db.workspaceFiles,
      )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
      // The queued edit [remote] is weighed against, if any. The write below
      // replaces exactly that state; an edit made since is settled again.
      final replaced = existing != null && existing.pendingSync
          ? replacing ?? await _currentRow('workspace_file', existing.id)
          : null;
      if (existing != null &&
          !await _canApply(
            'workspace_file',
            existing.id,
            existing.localRevision,
            existing.pendingSync,
            remote,
            replacing,
            queued: replaced,
          )) {
        return false;
      }
      if (existing == null && deleted) return false;
      final keepsNoHistory = workspaceKeepsNoHistory(
        '${data['scope']}',
        '${data['path']}',
      );
      if (deleted) {
        // A tombstone needs neither a parent nor bytes. Its project or chat may
        // already be deleted here too; requiring it live would reject the
        // deletion on every pull.
        final applied = await _db.transaction(() async {
          _owner();
          if (!await _stillReplaces(existing!, replaced, remote)) return false;
          await (_db.update(
            _db.workspaceFiles,
          )..where((t) => t.id.equals(existing.id))).write(
            WorkspaceFilesCompanion(
              path: Value(_runtimeV2RequiredString(data, 'path')),
              name: Value(_runtimeV2RequiredString(data, 'name')),
              metadata: Value(data['metadata'] as String?),
              updatedAt: Value(
                _runtimeV2RequiredDate(data['updated_at'], 'updated_at'),
              ),
              deletedAt: Value(_runtimeV2Date(data['deleted_at'])),
              deletedBy: Value(data['deleted_by'] as String?),
              extractedText: keepsNoHistory
                  ? const Value(null)
                  : const Value.absent(),
              isDeleted: const Value(true),
              localRevision: Value(revision),
              pendingSync: const Value(false),
            ),
          );
          if (keepsNoHistory) {
            await _recordMemoryCleanup(existing.id, existing.fileUuid);
          }
          return true;
        });
        // Every version this device held of a file that keeps no history goes
        // with it.
        if (applied && keepsNoHistory) {
          retirementPending = true;
        }
        return applied;
      }
      final scope = _runtimeV2RequiredString(data, 'scope');
      final parentSyncId = data['scope_sync_id'] as String?;
      final project = scope == 'project' && parentSyncId != null
          ? await (_db.select(
              _db.projects,
            )..where((t) => t.syncId.equals(parentSyncId))).getSingleOrNull()
          : null;
      final conversation = scope == 'chat' && parentSyncId != null
          ? await (_db.select(
              _db.conversations,
            )..where((t) => t.syncId.equals(parentSyncId))).getSingleOrNull()
          : null;
      if ((scope == 'project' && project == null) ||
          (scope == 'chat' && conversation == null)) {
        if (parentSyncId == null) {
          throw const FormatException('Missing workspace scope identity');
        }
        if (await _skipRemoteWorkspaceOrphan(
          scope == 'project' ? 'sync_folders' : 'sync_conversations',
          parentSyncId,
          syncId,
        )) {
          return false;
        }
        throw const RuntimeV2SyncDependencyMissing('workspace');
      }
      // Deleted here, so the file has nowhere to live; the project's or chat's
      // own tombstone already removed its files on this device.
      if ((project?.isDeleted ?? false) || (conversation?.isDeleted ?? false)) {
        return false;
      }
      final attachmentSyncId = data['attachment_sync_id'] as String?;
      final attachment = attachmentSyncId == null
          ? null
          : await (_db.select(_db.attachments)
                  ..where((t) => t.syncId.equals(attachmentSyncId)))
                .getSingleOrNull();
      if (attachmentSyncId != null && attachment == null) {
        if (await _skipRemoteWorkspaceOrphan(
          'sync_attachments',
          attachmentSyncId,
          syncId,
        )) {
          return false;
        }
        throw const RuntimeV2SyncDependencyMissing('attachment');
      }
      final size = data['size_bytes'] as int;
      if (size > _runtimeV2SyncMaxBlobBytes) {
        throw StateError('runtime_v2_blob_too_large');
      }
      Uint8List bytes;
      if (attachment != null) {
        bytes = await File(attachment.filePath).readAsBytes();
      } else {
        final blobPath = remote.row['blob_path'] as String?;
        if (blobPath == null) {
          throw const FormatException('Missing workspace blob');
        }
        final wire = await _blobStore.getObject(blobPath, expectedSize: size);
        if (wire.length < 13) {
          throw const FormatException('Invalid workspace blob');
        }
        final encrypted = EncryptedSyncData(
          encryptedContent: String.fromCharCodes(wire.sublist(12)),
          nonce: base64Encode(wire.sublist(0, 12)),
        );
        bytes = await _encryption.decryptAttachmentData(
          encrypted,
          context: SyncCiphertextContext(
            ownerUserId: _owner(),
            recordType: 'sync_workspace_files',
            recordId: syncId,
            revision: 1,
          ),
        );
      }
      if (bytes.length != size ||
          sha256.convert(bytes).toString() != data['content_hash']) {
        throw StateError('runtime_v2_blob_integrity');
      }
      final fileUuid = _runtimeV2RequiredString(data, 'file_uuid');
      final storage = await _storage();
      storage.bindPublicationDatabase(_db);
      // The download ran outside any transaction, so a local edit may be
      // writing its own next revision blob right now: the pulled bytes take a
      // locator of their own, and the row is re-checked before it points there.
      final storagePath = await storage.writeUnique(fileUuid, bytes);
      final bool applied;
      int? appliedId;
      int? appliedRevision;
      try {
        applied = await _db.transaction(() async {
          _owner();
          if (existing != null &&
              !await _stillReplaces(existing, replaced, remote)) {
            return false;
          }
          final current = existing == null
              ? null
              : await (_db.select(
                  _db.workspaceFiles,
                )..where((t) => t.id.equals(existing.id))).getSingle();
          // A queued edit it replaces keeps its bytes as an older revision.
          final nextLocalRevision = (current?.currentRevision ?? 0) + 1;
          final requestedPath = _runtimeV2RequiredString(data, 'path');
          final reservedPath = await _reserveWorkspacePath(
            scope: scope,
            projectId: project?.id,
            conversationId: conversation?.id,
            requested: requestedPath,
            fileUuid: fileUuid,
            replacingId: current?.id,
            syncId: syncId,
            remote: remote,
          );
          if (reservedPath == null) return true;
          final renamed = reservedPath != requestedPath;
          final incomingUpdatedAt = _runtimeV2RequiredDate(
            data['updated_at'],
            'updated_at',
          );
          final fields = WorkspaceFilesCompanion(
            scope: Value(scope),
            projectId: Value(project?.id),
            conversationId: Value(conversation?.id),
            path: Value(reservedPath),
            name: Value(
              renamed
                  ? p.posix.basename(reservedPath)
                  : _runtimeV2RequiredString(data, 'name'),
            ),
            mimeType: Value(data['mime_type'] as String?),
            kind: Value(_runtimeV2RequiredString(data, 'kind')),
            sizeBytes: Value(size),
            contentHash: Value(data['content_hash'] as String?),
            storagePath: Value(storagePath),
            extractedText: Value(data['extracted_text'] as String?),
            currentRevision: Value(nextLocalRevision),
            syncDisposition: const Value('acknowledged'),
            attachmentId: Value(attachment?.id),
            metadata: Value(data['metadata'] as String?),
            updatedAt: Value(
              renamed
                  ? incomingUpdatedAt.add(const Duration(microseconds: 1))
                  : incomingUpdatedAt,
            ),
            deletedAt: Value(_runtimeV2Date(data['deleted_at'])),
            deletedBy: Value(data['deleted_by'] as String?),
            isDeleted: const Value(false),
            localRevision: Value(renamed ? revision + 1 : revision),
            pendingSync: Value(renamed),
          );
          final id = current == null
              ? await _db
                    .into(_db.workspaceFiles)
                    .insert(
                      fields.copyWith(
                        fileUuid: Value(fileUuid),
                        origin: Value(data['origin'] as String? ?? 'sync'),
                        createdAt: Value(
                          _runtimeV2RequiredDate(
                            data['created_at'],
                            'created_at',
                          ),
                        ),
                        syncId: Value(syncId),
                      ),
                    )
              : current.id;
          if (current != null) {
            await (_db.update(
              _db.workspaceFiles,
            )..where((t) => t.id.equals(current.id))).write(fields);
          }
          await _db
              .into(_db.workspaceFileRevisions)
              .insert(
                WorkspaceFileRevisionsCompanion.insert(
                  fileId: id,
                  revisionNumber: nextLocalRevision,
                  storagePath: storagePath,
                  sizeBytes: size,
                  contentHash: Value(data['content_hash'] as String?),
                  mimeType: Value(data['mime_type'] as String?),
                  actor: 'sync',
                ),
              );
          appliedId = id;
          appliedRevision = nextLocalRevision;
          await storage.consumePublication(storagePath);
          return true;
        });
      } on Object {
        // No row points at the pulled blob; the next pull downloads it again.
        await storage.rejectPublication(
          storagePath,
          preservePrimaryFailure: true,
        );
        rethrow;
      }
      // A newer local edit kept the row; nothing points at the pulled bytes.
      if (!applied || appliedId == null) {
        await storage.discard(storagePath);
      } else {
        await storage.finishPublication(storagePath);
      }
      // The pulled version replaces, rather than adds to, this device's copies
      // of a file that keeps no history.
      if (applied && keepsNoHistory && appliedId != null) {
        await forgetWorkspaceRevisions(
          _db,
          storage,
          appliedId!,
          keepRevision: appliedRevision,
        );
      }
      if (keepsNoHistory) {
        // The final transaction owns any displaced lifetime before removing
        // its plaintext; a refusal leaves the intent for the next phase/startup.
        retirementPending = true;
      }
      return applied;
    });
    // Retirement cannot upgrade the publication/read lease that just settled.
    // Reacquire ordinary admission only after its actual release.
    if (retirementPending) {
      await _cleanupRetiredMemoryBytesOrThrow(admittedStorage);
    }
    return applied;
  }

  /// Whether [existing] still holds what the decision to apply [remote] saw.
  ///
  /// Runs inside the write's transaction, the last word against a local edit
  /// that landed after [_canApply] looked (or during the blob download). Such
  /// an edit is queued, so it is settled against [remote] like any other:
  /// when it is newer, the row is kept, rebased or revived, and this returns
  /// false. [replaced] is the queued state already found older, if any.
  Future<bool> _stillReplaces(
    WorkspaceFile existing,
    _RuntimeV2Pending? replaced,
    _RuntimeV2Remote remote,
  ) async {
    final current = await (_db.select(
      _db.workspaceFiles,
    )..where((t) => t.id.equals(existing.id))).getSingleOrNull();
    if (current == null) throw StateError('runtime_v2_local_changed');
    if (!current.pendingSync) {
      // Only an unsyncable pointer edit changes a row without queueing it;
      // the next pull starts over from what it left.
      if (replaced != null ||
          current.localRevision != existing.localRevision ||
          current.currentRevision != existing.currentRevision) {
        throw StateError('runtime_v2_local_changed');
      }
      return true;
    }
    final local = await _currentRow('workspace_file', current.id);
    if (local == null) {
      throw const RuntimeV2SyncDependencyMissing('workspace_file');
    }
    if (replaced != null && _sameLocalState(local, replaced)) return true;
    return _settleQueued(local, remote);
  }
}
