// SPDX-License-Identifier: MIT
part of 'pull_pipeline.dart';

/// Pulls conversations with the shared owner and revision rules.
extension PullPipelineConversations on PullPipeline {
  /// Pull conversations from remote
  /// Returns SyncResult and updates lastSyncTime using server timestamps
  /// [onItemCompleted] is called after each item is successfully pulled for real-time progress updates.
  Future<SyncResult> _pullConversations(
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    VoidCallback? onItemCompleted,
    String? runId,
  }) async {
    int pulled = 0;
    int conflicts = 0;
    int totalRemote = 0;
    DateTime? maxServerUpdatedAt;
    final quarantined = <SyncQuarantinedRow>[];

    try {
      // Pull tombstones too so remote deletes cascade locally.
      final querySince = v2Window == null
          ? _context.querySinceWithOverlap(since)
          : null;
      if (v2Window != null) {
        AppLogger.instance.event(
          LogEvents.syncEntityPullTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'phase': LogValue.token('query'),
            'mode': LogValue.token('change_sequence'),
            'lowerSequence': LogValue.token(v2Window.lowerExclusive.toString()),
            'upperSequence': LogValue.token(v2Window.upperInclusive.toString()),
          },
        );
      } else if (querySince != null) {
        AppLogger.instance.event(
          LogEvents.syncEntityPullTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'phase': LogValue.token('query'),
            'mode': LogValue.token('overlap'),
            'querySinceMs': LogValue.number(querySince.millisecondsSinceEpoch),
            if (since != null)
              'cursorMs': LogValue.number(since.millisecondsSinceEpoch),
          },
        );
      } else {
        AppLogger.instance.event(
          LogEvents.syncEntityPullTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('conversation'),
            'phase': LogValue.token('query'),
            'mode': LogValue.token('all'),
          },
        );
      }

      await for (final remoteConvs in SyncRemotePager.pages(
        buildQuery: () {
          var query = _context.supabase
              .from('sync_conversations')
              .select()
              .eq('user_id', _context.requireOwner());
          if (v2Window != null && v2Window.lowerExclusive > BigInt.zero) {
            query = query.gt('change_seq', v2Window.lowerExclusive.toString());
          } else if (querySince != null) {
            query = query.gt('updated_at', querySince.toIso8601String());
          }
          if (syncIds != null) {
            query = query.inFilter('sync_id', syncIds.toList());
          }
          return query;
        },
        keyset: v2Window == null
            ? const SyncRemoteKeyset.timestamp()
            : SyncRemoteKeyset.sequence(upperBound: v2Window.upperInclusive),
        boundPage: _context.boundPullPage('conversation', 'pull_page'),
      )) {
        totalRemote += remoteConvs.length;
        for (final remote in remoteConvs) {
          _context.requireOwner();
          // Declared outside the try so the failure handler can name the row
          // and the stage it reached. Without the stage, a constraint thrown
          // by the insert and one thrown while binding a queued create are
          // indistinguishable in the log.
          var step = 'read';
          var rowConflicts = 0;
          Object? rowSyncId;
          DateTime? rowServerUpdatedAt;
          try {
            final syncId = remote['sync_id'] as String;
            rowSyncId = syncId;
            final isDeleted = remote['is_deleted'] as bool? ?? false;
            final revision = remote['revision'] as int? ?? 1;

            final serverUpdatedAt = _context.remoteUpdatedAt(remote);
            rowServerUpdatedAt = serverUpdatedAt;

            step = 'decrypt';
            final data = await _context.encryption.decryptConversation(
              EncryptedSyncData(
                encryptedContent: remote['encrypted_data'] as String,
                nonce: remote['nonce'] as String,
              ),
              context: SyncCiphertextContext(
                ownerUserId: _context.requireOwner(),
                recordType: 'sync_conversations',
                recordId: syncId,
                revision: revision,
              ),
            );
            // One successful decrypt proves the session key; later crypto
            // failures are per-row damage, not a wrong passphrase.
            _context.sessionKeyProven = true;
            _context.requireOwner();

            final folderSyncId = data['folder_sync_id'] as String?;
            if (!isDeleted &&
                folderSyncId != null &&
                _quarantinedFolderSyncIds.contains(folderSyncId)) {
              // Applying now would store folderId = null and advance the
              // cursor past this row, so repairing the folder later could
              // never restore the assignment. Hold it with its parent.
              _context.quarantineRow(
                quarantine: quarantined,
                entityType: 'conversation',
                syncId: syncId,
                step: 'parent-quarantined',
                error: StateError('parent folder quarantined this cycle'),
                serverUpdatedAt: serverUpdatedAt,
                runId: runId,
              );
              continue;
            }

            if (isDeleted) {
              step = 'tombstone';
              final applied = await _db.transaction<bool>(() async {
                var local = await (_db.select(
                  _db.conversations,
                )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
                var adoptedAttemptedCreate = false;
                if (local == null) {
                  local = await _localRows.adoptAmbiguousCreate<Conversation>(
                    entityType: 'conversation',
                    remoteSyncId: syncId,
                    remoteRevision: revision,
                    loadCandidate: (entityId) => (_db.select(
                      _db.conversations,
                    )..where((t) => t.id.equals(entityId))).getSingleOrNull(),
                    payloadMatches: (candidate) => _localRows
                        .conversationPayloadMatchesExceptRead(candidate, data),
                    bindLocalIdentity: (entityId) =>
                        (_db.update(_db.conversations)
                              ..where((t) => t.id.equals(entityId))
                              ..where((t) => t.syncId.isNull()))
                            .write(
                              ConversationsCompanion(syncId: Value(syncId)),
                            ),
                  );
                  adoptedAttemptedCreate = local != null;
                }
                final queuedRevision = await _context.compareRevision(
                  pendingSync: local?.pendingSync ?? false,
                  entityType: 'conversation',
                  entityId: local?.id ?? -1,
                  remoteRevision: revision,
                );
                final hasUnknownBase = queuedRevision.hasUnknownBase;
                final serverAdvancedBeyondBase =
                    queuedRevision.serverAdvancedBeyondBase;
                if (local == null) return false;
                final localId = local.id;

                final equalRevisionIsNew =
                    revision == local.localRevision &&
                    (!local.isDeleted ||
                        _context.isNewerThanPersistedSecond(
                          serverUpdatedAt,
                          local.syncedAt,
                        ));
                final remoteWins =
                    revision > local.localRevision ||
                    hasUnknownBase ||
                    serverAdvancedBeyondBase ||
                    queuedRevision.isAttemptedCreate ||
                    (local.pendingSync &&
                        (!local.isDeleted ||
                            revision == local.localRevision)) ||
                    equalRevisionIsNew;
                if (!remoteWins) return false;

                final localMessages = await (_db.select(
                  _db.messages,
                )..where((t) => t.conversationId.equals(localId))).get();
                final localToolData = await (_db.select(
                  _db.toolData,
                )..where((t) => t.conversationId.equals(localId))).get();
                final localAgentMemories = await (_db.select(
                  _db.agentMemories,
                )..where((t) => t.conversationId.equals(localId))).get();
                final localAgentRuns = await (_db.select(
                  _db.agentRuns,
                )..where((t) => t.conversationId.equals(localId))).get();
                final hasPendingDescendants =
                    localMessages.any((message) => message.pendingSync) ||
                    localToolData.any((record) => record.pendingSync) ||
                    localAgentMemories.any((memory) => memory.pendingSync) ||
                    localAgentRuns.any((run) => run.pendingSync);
                if (!local.isDeleted &&
                    (local.pendingSync || hasPendingDescendants) &&
                    (!adoptedAttemptedCreate || hasPendingDescendants)) {
                  await _localRows.createConversationConflictCopy(local);
                  rowConflicts++;
                }
                if (local.pendingSync) {
                  _context.requireOwner();
                  await _queueManager.removeForEntity(
                    entityType: 'conversation',
                    entityId: local.id,
                  );
                }
                _context.requireOwner();
                await (_db.update(
                  _db.conversations,
                )..where((t) => t.id.equals(localId))).write(
                  ConversationsCompanion(
                    isDeleted: const Value(true),
                    pendingSync: const Value(false),
                    syncedAt: Value(serverUpdatedAt),
                    localRevision: Value(revision),
                  ),
                );
                final localMessageIds = localMessages
                    .map((message) => message.id)
                    .toList(growable: false);
                final localAttachments = localMessageIds.isEmpty
                    ? const <Attachment>[]
                    : await (_db.select(_db.attachments)..where(
                            (table) => table.messageId.isIn(localMessageIds),
                          ))
                          .get();
                for (final message in localMessages) {
                  if (message.pendingSync) {
                    _context.requireOwner();
                    await _queueManager.removeForEntity(
                      entityType: 'message',
                      entityId: message.id,
                    );
                  }
                }
                for (final attachment in localAttachments) {
                  _context.requireOwner();
                  await _queueManager.removeForEntity(
                    entityType: 'attachment',
                    entityId: attachment.id,
                  );
                }
                for (final record in localToolData) {
                  if (record.pendingSync) {
                    _context.requireOwner();
                    await _queueManager.removeForEntity(
                      entityType: 'tool_data',
                      entityId: record.id,
                    );
                  }
                }
                for (final memory in localAgentMemories) {
                  if (memory.pendingSync) {
                    _context.requireOwner();
                    await _queueManager.removeForEntity(
                      entityType: 'agent_memory',
                      entityId: memory.id,
                    );
                  }
                }
                // Pending agent runs are device-wins entities. Keep their
                // queue rows; the cascade below only detaches the deleted
                // conversation FK and their next push reconciles the payload.
                await _db.deleteConversationChildrenCascade(localId);
                return true;
              });
              if (applied) {
                conflicts += rowConflicts;
                pulled++;
                onItemCompleted?.call();
              }
              maxServerUpdatedAt = _context.maxTimestamp(
                maxServerUpdatedAt,
                serverUpdatedAt,
              );
              continue;
            }

            step = 'lookup';
            final applied = await _db.transaction<bool>(() async {
              var local = await (_db.select(
                _db.conversations,
              )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
              if (local == null) step = 'adopt';
              local ??= await _localRows.adoptAmbiguousCreate<Conversation>(
                entityType: 'conversation',
                remoteSyncId: syncId,
                remoteRevision: revision,
                loadCandidate: (entityId) => (_db.select(
                  _db.conversations,
                )..where((t) => t.id.equals(entityId))).getSingleOrNull(),
                payloadMatches: (candidate) => _localRows
                    .conversationPayloadMatchesExceptRead(candidate, data),
                bindLocalIdentity: (entityId) =>
                    (_db.update(_db.conversations)
                          ..where((t) => t.id.equals(entityId))
                          ..where((t) => t.syncId.isNull()))
                        .write(ConversationsCompanion(syncId: Value(syncId))),
              );
              final queuedRevision = await _context.compareRevision(
                pendingSync: local?.pendingSync ?? false,
                entityType: 'conversation',
                entityId: local?.id ?? -1,
                remoteRevision: revision,
              );
              final hasUnknownBase = queuedRevision.hasUnknownBase;
              final serverAdvancedBeyondBase =
                  queuedRevision.serverAdvancedBeyondBase;

              if (local == null) {
                step = 'insert';
                await createLocalConversation(
                  syncId,
                  data,
                  revision,
                  runId: runId,
                );
                _context.requireOwner();
                await ConversationConflictBase(
                  _db,
                ).remember(syncId, revision, data);
                return true;
              }
              if (local.isDeleted && local.pendingSync) {
                if (revision >= local.localRevision ||
                    hasUnknownBase ||
                    serverAdvancedBeyondBase ||
                    queuedRevision.isAttemptedCreate) {
                  _context.requireOwner();
                  await (_db.update(
                    _db.conversations,
                  )..where((t) => t.id.equals(local!.id))).write(
                    ConversationsCompanion(
                      localRevision: Value(revision + 1),
                      syncedAt: Value(serverUpdatedAt),
                    ),
                  );
                  if (queuedRevision.isAttemptedCreate) {
                    _context.requireOwner();
                    await _queueManager.recoverAttemptedCreateAck(
                      entityType: 'conversation',
                      entityId: local.id,
                      operation: SyncOperation.delete,
                      acknowledgedRevision: revision,
                    );
                  } else if (hasUnknownBase || serverAdvancedBeyondBase) {
                    _context.requireOwner();
                    await _queueManager.advanceEntityBaseRevisionAfterAck(
                      entityType: 'conversation',
                      entityId: local.id,
                      expectedBaseRevision: queuedRevision.baseRevision,
                      acknowledgedRevision: revision,
                    );
                  }
                }
                return true;
              }
              if (queuedRevision.isAttemptedCreate &&
                  !await _localRows.conversationPayloadMatchesExceptRead(
                    local,
                    data,
                  )) {
                _context.requireOwner();
                await _queueManager.recoverAttemptedCreateAck(
                  entityType: 'conversation',
                  entityId: local.id,
                  operation: SyncOperation.update,
                  acknowledgedRevision: revision,
                );
                return false;
              }

              final samePayloadExceptRead = await _localRows
                  .conversationPayloadMatchesExceptRead(local, data);
              final equalRevisionIsNew =
                  local.localRevision == revision &&
                  (_context.isNewerThanPersistedSecond(
                        serverUpdatedAt,
                        local.syncedAt,
                      ) ||
                      _context.conversationReadMarkerAdvanced(local, data) ||
                      !samePayloadExceptRead);
              final remoteWins =
                  local.localRevision < revision ||
                  hasUnknownBase ||
                  serverAdvancedBeyondBase ||
                  queuedRevision.isAttemptedCreate ||
                  (local.pendingSync && local.localRevision == revision) ||
                  equalRevisionIsNew;
              if (!remoteWins) {
                if (!local.pendingSync &&
                    local.localRevision == revision &&
                    samePayloadExceptRead) {
                  _context.requireOwner();
                  await ConversationConflictBase(
                    _db,
                  ).remember(syncId, revision, data);
                }
                return false;
              }

              var preserveLocalEdits = false;
              final readOnlyServerChange =
                  local.pendingSync &&
                  serverAdvancedBeyondBase &&
                  await ConversationConflictBase(
                    _db,
                  ).matches(syncId, queuedRevision.baseRevision, data);
              if (local.pendingSync) {
                if (readOnlyServerChange) {
                  // The stored base proves that the server kept every content
                  // field. Preserve all queued edits, not just the read mark.
                  preserveLocalEdits = true;
                } else if (samePayloadExceptRead) {
                  final remoteReadRaw = data['last_read_at'] as String?;
                  final remoteRead = remoteReadRaw == null
                      ? null
                      : DateTime.tryParse(remoteReadRaw);
                  preserveLocalEdits =
                      local.lastReadAt != null &&
                      (remoteRead == null ||
                          local.lastReadAt!.isAfter(remoteRead));
                } else {
                  await _localRows.createConversationConflictCopy(local);
                  rowConflicts++;
                }

                if (!preserveLocalEdits) {
                  _context.requireOwner();
                  await _queueManager.removeForEntity(
                    entityType: 'conversation',
                    entityId: local.id,
                  );
                }
              }

              if (preserveLocalEdits) {
                _context.requireOwner();
                await (_db.update(
                  _db.conversations,
                )..where((t) => t.id.equals(local!.id))).write(
                  ConversationsCompanion(
                    localRevision: Value(revision + 1),
                    syncedAt: Value(serverUpdatedAt),
                    lastReadAt: _localRows.newerConversationRead(local, data),
                  ),
                );
                if (queuedRevision.isAttemptedCreate) {
                  _context.requireOwner();
                  await _queueManager.recoverAttemptedCreateAck(
                    entityType: 'conversation',
                    entityId: local.id,
                    operation: SyncOperation.update,
                    acknowledgedRevision: revision,
                  );
                } else if (hasUnknownBase || serverAdvancedBeyondBase) {
                  _context.requireOwner();
                  await _queueManager.advanceEntityBaseRevisionAfterAck(
                    entityType: 'conversation',
                    entityId: local.id,
                    expectedBaseRevision: queuedRevision.baseRevision,
                    acknowledgedRevision: revision,
                  );
                }
              } else {
                step = 'update';
                _context.requireOwner();
                await _localRows.updateLocalConversation(
                  local.id,
                  data,
                  syncId,
                  revision,
                  serverUpdatedAt: serverUpdatedAt,
                  runId: runId,
                );
              }
              _context.requireOwner();
              await ConversationConflictBase(
                _db,
              ).remember(syncId, revision, data);
              step = 'commit';
              return true;
            });
            if (applied) {
              conflicts += rowConflicts;
              pulled++;
              onItemCompleted?.call();
            }
            maxServerUpdatedAt = _context.maxTimestamp(
              maxServerUpdatedAt,
              serverUpdatedAt,
            );
          } catch (e) {
            if (e is SyncOwnershipException) rethrow;
            // A row we cannot read and a row we cannot apply are different
            // failures. Undecryptable data means the key is wrong or the
            // ciphertext is damaged, and grinding through the rest of the
            // account cannot fix it, so stop and surface the passphrase
            // prompt. Everything else decrypted fine and failed against the
            // local database: quarantine it and keep the cycle going.
            if (_context.isDecryptError(e)) {
              AppLogger.instance.event(
                LogEvents.syncRowDecryptionDegraded,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token('conversation'),
                },
                error: e,
                localErrorDetail: true,
              );
              if (v2Window == null) {
                await _context.advanceCursorIfSafe(
                  'conversation',
                  _context.entityWatermark(maxServerUpdatedAt, quarantined),
                );
              }
              return SyncResult.failure(
                'Failed to decrypt sync data. Please check your passphrase.',
                cause: e,
              );
            }
            _context.quarantineRow(
              quarantine: quarantined,
              entityType: 'conversation',
              syncId: rowSyncId,
              step:
                  e is SyncReasonException &&
                      e.reason == SyncStatusReason.pendingDependencies
                  ? 'deferred_parent'
                  : step,
              error: e,
              serverUpdatedAt: rowServerUpdatedAt,
              runId: runId,
            );
            continue;
          }
        }
      }
      AppLogger.instance.event(
        LogEvents.syncEntityPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
          'phase': LogValue.token('complete'),
          'total': LogValue.count(totalRemote),
        },
      );

      // Update lastSyncTime using the max server timestamp (not client time)
      // This prevents clock skew issues between client and server
      if (persistCursor) {
        await _context.completeEntityWindow(
          'conversation',
          _context.entityWatermark(maxServerUpdatedAt, quarantined),
          v2Window,
          hasQuarantinedRows: quarantined.isNotEmpty,
        );
      }

      return quarantined.isEmpty
          ? SyncResult.success(pulledCount: pulled, conflictCount: conflicts)
          : SyncResult.partial(
              quarantined: quarantined,
              pulledCount: pulled,
              conflictCount: conflicts,
            );
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout catch (e) {
      // boundedRemote emitted sync.pull.timed_out with the entity type.
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      if (e is SyncEncryptionException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncEntityPullDegraded,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('conversation'),
        },
        error: e,
      );
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    }
  }
}
