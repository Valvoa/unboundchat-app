// SPDX-License-Identifier: MIT
part of 'pull_pipeline.dart';

/// Pulls messages with the shared owner and revision rules.
extension PullPipelineMessages on PullPipeline {
  /// Pull messages from remote
  /// Returns SyncResult and updates lastSyncTime using server timestamps
  /// [onItemCompleted] is called after each item is successfully pulled for real-time progress updates.
  Future<SyncResult> _pullMessages(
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
      // Pull tombstones too. Message deletes are sticky on the server, and
      // pending local edits need a conflict copy before the tombstone wins.
      final querySince = v2Window == null
          ? _context.querySinceWithOverlap(since)
          : null;
      if (v2Window != null) {
        AppLogger.instance.event(
          LogEvents.syncEntityPullTrace,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'entityType': LogValue.token('message'),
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
            'entityType': LogValue.token('message'),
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
            'entityType': LogValue.token('message'),
            'phase': LogValue.token('query'),
            'mode': LogValue.token('all'),
          },
        );
      }

      await for (final remoteMsgs in SyncRemotePager.pages(
        buildQuery: () {
          var query = _context.supabase
              .from('sync_messages')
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
        boundPage: _context.boundPullPage('message', 'pull_page'),
      )) {
        totalRemote += remoteMsgs.length;
        for (final remote in remoteMsgs) {
          _context.requireOwner();
          // Declared outside the try so the failure handler can name the row
          // and the stage it reached.
          var step = 'read';
          Object? rowSyncId;
          DateTime? rowServerUpdatedAt;
          try {
            final syncId = remote['sync_id'] as String;
            rowSyncId = syncId;
            final convSyncId = remote['conversation_sync_id'] as String?;
            final isDeleted = remote['is_deleted'] as bool? ?? false;
            final revision = remote['revision'] as int? ?? 1;

            final serverUpdatedAt = _context.remoteUpdatedAt(remote);
            rowServerUpdatedAt = serverUpdatedAt;

            if (isDeleted) {
              step = 'tombstone';
              final legacyCiphertext = remote['encrypted_data'] as String?;
              final legacyNonce = remote['nonce'] as String?;
              step = 'decrypt';
              final legacyData =
                  legacyCiphertext != null &&
                      legacyCiphertext.isNotEmpty &&
                      legacyNonce != null &&
                      legacyNonce.isNotEmpty
                  ? await _context.encryption.decryptMessage(
                      EncryptedSyncData(
                        encryptedContent: legacyCiphertext,
                        nonce: legacyNonce,
                      ),
                      context: SyncCiphertextContext(
                        ownerUserId: _context.requireOwner(),
                        recordType: 'sync_messages',
                        recordId: syncId,
                        revision: revision,
                      ),
                    )
                  : null;
              if (legacyData != null) {
                // One successful decrypt proves the session key; later crypto
                // failures are per-row damage, not a wrong passphrase.
                _context.sessionKeyProven = true;
                _context.requireOwner();
              }
              step = 'tombstone';
              final applied = await _db.transaction<bool>(() async {
                var local = await (_db.select(
                  _db.messages,
                )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
                var adoptedAttemptedCreate = false;
                if (local == null && convSyncId != null) {
                  final parent =
                      await (_db.select(_db.conversations)
                            ..where((t) => t.syncId.equals(convSyncId)))
                          .getSingleOrNull();
                  if (parent != null) {
                    local = await _localRows.adoptAmbiguousCreate<Message>(
                      entityType: 'message',
                      remoteSyncId: syncId,
                      remoteRevision: revision,
                      loadCandidate: (entityId) =>
                          (_db.select(_db.messages)
                                ..where((t) => t.id.equals(entityId))
                                ..where(
                                  (t) => t.conversationId.equals(parent.id),
                                ))
                              .getSingleOrNull(),
                      // Message tombstones deliberately carry no ciphertext.
                      // Only an already-reserved exact sync ID can identify an
                      // attempted create. Older payload-bearing tombstones
                      // remain readable during the compatibility window.
                      payloadMatches: (candidate) async =>
                          legacyData != null &&
                          _localRows.messagePayloadMatches(
                            candidate,
                            legacyData,
                          ),
                      bindLocalIdentity: (entityId) =>
                          (_db.update(_db.messages)
                                ..where((t) => t.id.equals(entityId))
                                ..where((t) => t.syncId.isNull()))
                              .write(MessagesCompanion(syncId: Value(syncId))),
                    );
                    adoptedAttemptedCreate = local != null;
                  }
                }
                final queuedRevision = await _context.compareRevision(
                  pendingSync: local?.pendingSync ?? false,
                  entityType: 'message',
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

                final hasLocalAttachments =
                    adoptedAttemptedCreate &&
                    await (_db.select(_db.attachments)
                              ..where((t) => t.messageId.equals(localId))
                              ..limit(1))
                            .getSingleOrNull() !=
                        null;
                if (local.pendingSync &&
                    !local.isDeleted &&
                    (!adoptedAttemptedCreate || hasLocalAttachments)) {
                  await _localRows.createMessageConflictCopy(local);
                  conflicts++;
                }
                if (local.pendingSync) {
                  _context.requireOwner();
                  await _queueManager.removeForEntity(
                    entityType: 'message',
                    entityId: local.id,
                  );
                }
                _context.requireOwner();
                await (_db.update(
                  _db.messages,
                )..where((t) => t.id.equals(localId))).write(
                  MessagesCompanion(
                    isDeleted: const Value(true),
                    uiBlockState: const Value(null),
                    pendingSync: const Value(false),
                    syncedAt: Value(serverUpdatedAt),
                    localRevision: Value(revision),
                  ),
                );
                _context.requireOwner();
                await _db.retireMessageAttachments([localId]);
                return true;
              });
              if (applied) {
                pulled++;
                onItemCompleted?.call();
              }
              maxServerUpdatedAt = _context.maxTimestamp(
                maxServerUpdatedAt,
                serverUpdatedAt,
              );
              continue;
            }

            step = 'decrypt';
            final data = await _context.encryption.decryptMessage(
              EncryptedSyncData(
                encryptedContent: remote['encrypted_data'] as String,
                nonce: remote['nonce'] as String,
              ),
              context: SyncCiphertextContext(
                ownerUserId: _context.requireOwner(),
                recordType: 'sync_messages',
                recordId: syncId,
                revision: revision,
              ),
            );
            // One successful decrypt proves the session key; later crypto
            // failures are per-row damage, not a wrong passphrase.
            _context.sessionKeyProven = true;
            _context.requireOwner();

            step = 'lookup';
            final outcome = await UiWorkContext.measureAsync(
              UiWorkKind.syncApply,
              () => _db.transaction<({bool applied, bool parentMissing})>(
                () async {
                  var local = await (_db.select(
                    _db.messages,
                  )..where((t) => t.syncId.equals(syncId))).getSingleOrNull();
                  final parentConv = convSyncId == null
                      ? null
                      : await (_db.select(_db.conversations)
                              ..where((t) => t.syncId.equals(convSyncId)))
                            .getSingleOrNull();
                  if (parentConv == null) {
                    return (applied: false, parentMissing: true);
                  }
                  // A pending parent delete owns every descendant, including
                  // rows already purged by Reset. Never materialize them again.
                  if (parentConv.isDeleted) {
                    AppLogger.instance.event(
                      LogEvents.syncPullObserved,
                      fields: {
                        'entityType': LogValue.token('message'),
                        'reason': LogValue.token('parent_deleted'),
                      },
                    );
                    return (applied: false, parentMissing: false);
                  }
                  if (local == null) step = 'adopt';
                  local ??= await _localRows.adoptAmbiguousCreate<Message>(
                    entityType: 'message',
                    remoteSyncId: syncId,
                    remoteRevision: revision,
                    loadCandidate: (entityId) =>
                        (_db.select(_db.messages)
                              ..where((t) => t.id.equals(entityId))
                              ..where(
                                (t) => t.conversationId.equals(parentConv.id),
                              ))
                            .getSingleOrNull(),
                    payloadMatches: (candidate) async =>
                        _localRows.messagePayloadMatches(candidate, data),
                    bindLocalIdentity: (entityId) =>
                        (_db.update(_db.messages)
                              ..where((t) => t.id.equals(entityId))
                              ..where((t) => t.syncId.isNull()))
                            .write(MessagesCompanion(syncId: Value(syncId))),
                  );
                  final queuedRevision = await _context.compareRevision(
                    pendingSync: local?.pendingSync ?? false,
                    entityType: 'message',
                    entityId: local?.id ?? -1,
                    remoteRevision: revision,
                  );
                  final hasUnknownBase = queuedRevision.hasUnknownBase;
                  final serverAdvancedBeyondBase =
                      queuedRevision.serverAdvancedBeyondBase;

                  if (local == null) {
                    step = 'insert';
                    _context.requireOwner();
                    await _localRows.createLocalMessage(
                      parentConv.id,
                      syncId,
                      data,
                      revision,
                      runId: runId,
                    );
                    return (applied: true, parentMissing: false);
                  }
                  // Observing this server identity proves its first write even
                  // when a coalesced local edit must remain queued. Legacy
                  // rows can lack that evidence without an attempted create.
                  if (local.syncedAt == null) {
                    _context.requireOwner();
                    await (_db.update(_db.messages)
                          ..where((t) => t.id.equals(local!.id))
                          ..where((t) => t.syncId.equals(syncId))
                          ..where((t) => t.syncedAt.isNull()))
                        .write(
                          MessagesCompanion(syncedAt: Value(serverUpdatedAt)),
                        );
                  }
                  if (local.isDeleted && local.pendingSync) {
                    if (revision >= local.localRevision ||
                        hasUnknownBase ||
                        serverAdvancedBeyondBase ||
                        queuedRevision.isAttemptedCreate) {
                      _context.requireOwner();
                      await (_db.update(
                        _db.messages,
                      )..where((t) => t.id.equals(local!.id))).write(
                        MessagesCompanion(
                          localRevision: Value(revision + 1),
                          syncedAt: Value(serverUpdatedAt),
                        ),
                      );
                      if (queuedRevision.isAttemptedCreate) {
                        _context.requireOwner();
                        await _queueManager.recoverAttemptedCreateAck(
                          entityType: 'message',
                          entityId: local.id,
                          operation: SyncOperation.delete,
                          acknowledgedRevision: revision,
                        );
                      } else if (hasUnknownBase || serverAdvancedBeyondBase) {
                        _context.requireOwner();
                        await _queueManager.advanceEntityBaseRevisionAfterAck(
                          entityType: 'message',
                          entityId: local.id,
                          expectedBaseRevision: queuedRevision.baseRevision,
                          acknowledgedRevision: revision,
                        );
                      }
                    }
                    return (applied: true, parentMissing: false);
                  }
                  if (queuedRevision.isAttemptedCreate &&
                      !_localRows.messagePayloadMatches(local, data)) {
                    _context.requireOwner();
                    await _queueManager.recoverAttemptedCreateAck(
                      entityType: 'message',
                      entityId: local.id,
                      operation: SyncOperation.update,
                      acknowledgedRevision: revision,
                    );
                    return (applied: false, parentMissing: false);
                  }
                  final equalRevisionIsNew =
                      local.localRevision == revision &&
                      (_context.isNewerThanPersistedSecond(
                            serverUpdatedAt,
                            local.syncedAt,
                          ) ||
                          !_localRows.messagePayloadMatches(local, data));
                  final remoteWins =
                      local.localRevision < revision ||
                      hasUnknownBase ||
                      serverAdvancedBeyondBase ||
                      queuedRevision.isAttemptedCreate ||
                      (local.pendingSync && local.localRevision == revision) ||
                      equalRevisionIsNew;
                  if (!remoteWins) {
                    return (applied: false, parentMissing: false);
                  }
                  if (local.pendingSync) {
                    if (!_localRows.messagePayloadMatches(local, data)) {
                      await _localRows.createMessageConflictCopy(local);
                      conflicts++;
                    }
                    _context.requireOwner();
                    await _queueManager.removeForEntity(
                      entityType: 'message',
                      entityId: local.id,
                    );
                  }
                  step = 'update';
                  _context.requireOwner();
                  await _localRows.updateLocalMessage(
                    local.id,
                    data,
                    syncId,
                    revision,
                    serverUpdatedAt: serverUpdatedAt,
                    runId: runId,
                  );
                  step = 'commit';
                  return (applied: true, parentMissing: false);
                },
              ),
            );
            if (outcome.parentMissing) {
              if (convSyncId is String &&
                  _quarantinedConversationSyncIds.contains(convSyncId)) {
                // The parent failed to apply this cycle. Counting the child
                // as pulled would advance the message watermark past it and
                // lose it permanently once the parent is repaired; hold it
                // with the parent instead.
                _context.quarantineRow(
                  quarantine: quarantined,
                  entityType: 'message',
                  syncId: syncId,
                  step: 'parent-quarantined',
                  error: StateError(
                    'parent conversation quarantined this cycle',
                  ),
                  serverUpdatedAt: serverUpdatedAt,
                  runId: runId,
                );
                continue;
              }
              AppLogger.instance.event(
                LogEvents.syncParentResolutionDegraded,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token('message'),
                  'relation': LogValue.token('conversation'),
                  'reason': LogValue.token('unresolvable'),
                  'entityRef': LogValue.ref(LogRef.uuid(syncId)),
                  'parentRef': LogValue.ref(LogRef.uuid(convSyncId)),
                },
              );
              pulled++;
              onItemCompleted?.call();
            } else if (outcome.applied) {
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
                  'entityType': LogValue.token('message'),
                },
                error: e,
                localErrorDetail: true,
              );
              if (v2Window == null) {
                await _context.advanceCursorIfSafe(
                  'message',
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
              entityType: 'message',
              syncId: rowSyncId,
              step: step,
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
          'entityType': LogValue.token('message'),
          'phase': LogValue.token('complete'),
          'total': LogValue.count(totalRemote),
        },
      );

      // Update lastSyncTime using the max server timestamp (not client time)
      // This prevents clock skew issues between client and server
      if (persistCursor) {
        await _context.completeEntityWindow(
          'message',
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
          'entityType': LogValue.token('message'),
        },
        error: e,
      );
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    }
  }
}
