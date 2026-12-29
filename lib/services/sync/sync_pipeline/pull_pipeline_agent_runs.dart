// SPDX-License-Identifier: MIT
part of 'pull_pipeline.dart';

/// Pulls agent runs with the shared owner and revision rules.
extension PullPipelineAgentRuns on PullPipeline {
  /// Pull terminal agent runs and their embedded timelines from remote.
  Future<SyncResult> _pullAgentRuns(
    DateTime? since, {
    PullWindow? v2Window,
    Set<String>? syncIds,
    bool persistCursor = true,
    Map<int, String>? unresolvedParentLinks,
    VoidCallback? onItemCompleted,
    String? runId,
  }) async {
    var pulled = 0;
    DateTime? maxServerUpdatedAt;
    final quarantined = <SyncQuarantinedRow>[];
    unresolvedParentLinks ??= <int, String>{};

    try {
      final querySince = v2Window == null
          ? _context.querySinceWithOverlap(since)
          : null;
      AppLogger.instance.event(
        LogEvents.syncEntityPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('agent_run'),
          'phase': LogValue.token('query'),
          'mode': LogValue.token(
            v2Window != null
                ? 'change_sequence'
                : since != null
                ? 'timestamp'
                : 'all',
          ),
          if (since != null)
            'cursorMs': LogValue.number(since.millisecondsSinceEpoch),
        },
      );
      await for (final remoteRecords in SyncRemotePager.pages(
        buildQuery: () {
          var query = _context.supabase
              .from('sync_agent_runs')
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
        boundPage: _context.boundPullPage('agent_run', 'pull_page'),
      )) {
        for (final remote in remoteRecords) {
          _context.requireOwner();
          var step = 'read';
          Object? rowSyncId;
          DateTime? rowServerUpdatedAt;
          try {
            final syncId = remote['sync_id'] as String;
            rowSyncId = syncId;
            final isDeleted = remote['is_deleted'] as bool? ?? false;
            final revision = remote['revision'] as int? ?? 1;
            final conversationSyncId =
                remote['conversation_sync_id'] as String?;
            final serverUpdatedAt = _context.remoteUpdatedAt(remote);
            rowServerUpdatedAt = serverUpdatedAt;

            step = 'decrypt';
            final decrypted = await _context.encryption.decryptAgentRun(
              EncryptedSyncData(
                encryptedContent: remote['encrypted_data'] as String,
                nonce: remote['nonce'] as String,
              ),
              context: SyncCiphertextContext(
                ownerUserId: _context.requireOwner(),
                recordType: 'sync_agent_runs',
                recordId: syncId,
                revision: revision,
              ),
            );
            _context.sessionKeyProven = true;
            _context.requireOwner();

            if (isDeleted) {
              step = 'tombstone';
              await _db.transaction(() async {
                _context.requireOwner();
                var existing = await (_db.select(
                  _db.agentRuns,
                )..where((run) => run.syncId.equals(syncId))).getSingleOrNull();
                existing ??= await _localRows.adoptAmbiguousCreate<AgentRun>(
                  entityType: 'agent_run',
                  remoteSyncId: syncId,
                  remoteRevision: revision,
                  loadCandidate: (entityId) => (_db.select(
                    _db.agentRuns,
                  )..where((run) => run.id.equals(entityId))).getSingleOrNull(),
                  payloadMatches: (candidate) =>
                      _localRows.agentRunPayloadMatches(candidate, decrypted),
                  bindLocalIdentity: (entityId) =>
                      (_db.update(_db.agentRuns)
                            ..where((run) => run.id.equals(entityId))
                            ..where((run) => run.syncId.isNull()))
                          .write(AgentRunsCompanion(syncId: Value(syncId))),
                );
                final queuedRevision = await _context.compareRevision(
                  pendingSync: existing?.pendingSync ?? false,
                  entityType: 'agent_run',
                  entityId: existing?.id ?? -1,
                  remoteRevision: revision,
                );
                final hasUnknownBase = queuedRevision.hasUnknownBase;
                final serverAdvancedBeyondBase =
                    queuedRevision.serverAdvancedBeyondBase;
                if (existing == null) return;
                final remoteWins =
                    revision >= existing.localRevision ||
                    hasUnknownBase ||
                    serverAdvancedBeyondBase ||
                    queuedRevision.isAttemptedCreate ||
                    (existing.pendingSync && !existing.isDeleted);
                if (!remoteWins) return;

                var recoveredAttemptedCreate = false;
                if (queuedRevision.isAttemptedCreate) {
                  _context.requireOwner();
                  await _queueManager.recoverAttemptedCreateAck(
                    entityType: 'agent_run',
                    entityId: existing.id,
                    operation: SyncOperation.delete,
                    acknowledgedRevision: revision,
                  );
                  recoveredAttemptedCreate = true;
                }
                if (existing.pendingSync && !recoveredAttemptedCreate) {
                  // Agent runs are immutable terminal snapshots. The remote
                  // row is this device's own create or a newer terminal
                  // snapshot, so adopting it loses no local work.
                  _context.requireOwner();
                  await _queueManager.removeForEntity(
                    entityType: 'agent_run',
                    entityId: existing.id,
                  );
                }
                _context.requireOwner();
                await (_db.update(
                  _db.agentRuns,
                )..where((run) => run.id.equals(existing!.id))).write(
                  AgentRunsCompanion(
                    isDeleted: const Value(true),
                    pendingSync: const Value(false),
                    localRevision: Value(revision),
                    updatedAt: Value(serverUpdatedAt),
                  ),
                );
              });
              pulled++;
              onItemCompleted?.call();
              maxServerUpdatedAt = _context.maxTimestamp(
                maxServerUpdatedAt,
                serverUpdatedAt,
              );
              continue;
            }

            step = 'parent';
            int? conversationId;
            var absentParentReason = 'parent_absent_remote';
            if (conversationSyncId != null) {
              var conversation =
                  await (_db.select(_db.conversations)..where(
                        (conversation) =>
                            conversation.syncId.equals(conversationSyncId),
                      ))
                      .getSingleOrNull();
              if (conversation == null &&
                  !_quarantinedConversationSyncIds.contains(
                    conversationSyncId,
                  )) {
                final parent = await _context.boundedPullRead(
                  _context.supabase
                      .from('sync_conversations')
                      .select('is_deleted')
                      .eq('user_id', _context.requireOwner())
                      .eq('sync_id', conversationSyncId)
                      .maybeSingle(),
                  entityType: 'conversation',
                  operationName: 'agent_run_parent_probe',
                );
                _context.requireOwner();
                if (parent?['is_deleted'] == true) {
                  absentParentReason = 'parent_tombstoned';
                }
                if (parent != null && parent['is_deleted'] != true) {
                  // An old live parent can sit before the incremental window.
                  // Re-fetch it without moving the normal conversation cursor.
                  await _pullConversations(
                    null,
                    syncIds: {conversationSyncId},
                    persistCursor: false,
                    runId: runId,
                  );
                  conversation =
                      await (_db.select(_db.conversations)..where(
                            (row) => row.syncId.equals(conversationSyncId),
                          ))
                          .getSingleOrNull();
                  if (conversation == null) {
                    step = 'parent-quarantined';
                    throw StateError('live conversation parent not applied');
                  }
                }
              }
              if (conversation == null || conversation.isDeleted) {
                if (_quarantinedConversationSyncIds.contains(
                  conversationSyncId,
                )) {
                  step = 'parent-quarantined';
                  throw StateError(
                    'parent conversation quarantined this cycle',
                  );
                }
                // Match messages: an absent parent outside this cycle's
                // quarantine cannot be recovered by holding this cursor.
                AppLogger.instance.event(
                  conversation == null
                      ? LogEvents.syncParentResolutionDegraded
                      : LogEvents.syncParentResolutionTrace,
                  fields: {
                    'runRef': LogValue.ref(SyncLog.runRef(runId)),
                    'entityType': LogValue.token('agent_run'),
                    'relation': LogValue.token('conversation'),
                    'reason': LogValue.token(
                      conversation == null
                          ? absentParentReason
                          : 'parent_tombstoned',
                    ),
                    'entityRef': LogValue.ref(LogRef.uuid(syncId)),
                    'parentRef': LogValue.ref(LogRef.uuid(conversationSyncId)),
                  },
                );
                pulled++;
                onItemCompleted?.call();
                maxServerUpdatedAt = _context.maxTimestamp(
                  maxServerUpdatedAt,
                  serverUpdatedAt,
                );
                continue;
              }
              conversationId = conversation.id;
            }

            int? assistantMessageId;
            final assistantMessageSyncId =
                decrypted['assistant_message_sync_id'] as String?;
            if (assistantMessageSyncId != null) {
              assistantMessageId =
                  (await (_db.select(_db.messages)..where(
                            (message) =>
                                message.syncId.equals(assistantMessageSyncId) &
                                message.isDeleted.equals(false),
                          ))
                          .getSingleOrNull())
                      ?.id;
            }

            int? parentRunId;
            final parentRunSyncId = decrypted['parent_run_sync_id'] as String?;
            if (parentRunSyncId != null) {
              parentRunId =
                  (await (_db.select(_db.agentRuns)..where(
                            (run) =>
                                run.syncId.equals(parentRunSyncId) &
                                run.isDeleted.equals(false),
                          ))
                          .getSingleOrNull())
                      ?.id;
            }

            step = 'apply';
            final localId = await _db.transaction<int?>(() async {
              var existing = await (_db.select(
                _db.agentRuns,
              )..where((run) => run.syncId.equals(syncId))).getSingleOrNull();
              existing ??= await _localRows.adoptAmbiguousCreate<AgentRun>(
                entityType: 'agent_run',
                remoteSyncId: syncId,
                remoteRevision: revision,
                loadCandidate: (entityId) =>
                    (_db.select(_db.agentRuns)
                          ..where((run) => run.id.equals(entityId))
                          ..where(
                            (run) => conversationId == null
                                ? run.conversationId.isNull()
                                : run.conversationId.equals(conversationId),
                          ))
                        .getSingleOrNull(),
                payloadMatches: (candidate) =>
                    _localRows.agentRunPayloadMatches(candidate, decrypted),
                bindLocalIdentity: (entityId) =>
                    (_db.update(_db.agentRuns)
                          ..where((run) => run.id.equals(entityId))
                          ..where((run) => run.syncId.isNull()))
                        .write(AgentRunsCompanion(syncId: Value(syncId))),
              );
              final queuedRevision = await _context.compareRevision(
                pendingSync: existing?.pendingSync ?? false,
                entityType: 'agent_run',
                entityId: existing?.id ?? -1,
                remoteRevision: revision,
              );
              final hasUnknownBase = queuedRevision.hasUnknownBase;
              final serverAdvancedBeyondBase =
                  queuedRevision.serverAdvancedBeyondBase;
              if (existing == null) {
                step = 'insert';
                return _localRows.createLocalAgentRun(
                  syncId,
                  decrypted,
                  revision,
                  conversationId: conversationId,
                  assistantMessageId: assistantMessageId,
                  parentRunId: parentRunId,
                  runId: runId,
                );
              }
              var recoveredAttemptedCreate = false;
              if (queuedRevision.isAttemptedCreate) {
                _context.requireOwner();
                await _queueManager.recoverAttemptedCreateAck(
                  entityType: 'agent_run',
                  entityId: existing.id,
                  operation: SyncOperation.update,
                  acknowledgedRevision: revision,
                );
                recoveredAttemptedCreate = true;
              }
              final remoteWins =
                  existing.localRevision < revision ||
                  hasUnknownBase ||
                  serverAdvancedBeyondBase ||
                  queuedRevision.isAttemptedCreate ||
                  (existing.pendingSync && existing.localRevision == revision);
              final equalRevisionDeviceWins =
                  existing.pendingSync &&
                  existing.localRevision == revision &&
                  !hasUnknownBase &&
                  !serverAdvancedBeyondBase &&
                  !queuedRevision.isAttemptedCreate;
              if (!remoteWins || equalRevisionDeviceWins) {
                return existing.id;
              }
              if (existing.pendingSync && !recoveredAttemptedCreate) {
                // Agent runs are immutable terminal snapshots. The remote row
                // is this device's own create or a newer terminal snapshot,
                // so adopting it loses no local work and needs no conflict
                // copy.
                _context.requireOwner();
                await _queueManager.removeForEntity(
                  entityType: 'agent_run',
                  entityId: existing.id,
                );
              }
              step = 'update';
              _context.requireOwner();
              await _localRows.updateLocalAgentRun(
                existing.id,
                syncId,
                decrypted,
                revision,
                conversationId: conversationId,
                assistantMessageId: assistantMessageId,
                parentRunId: parentRunId,
              );
              return existing.id;
            });
            if (localId != null && parentRunSyncId != null) {
              if (parentRunId == null) {
                unresolvedParentLinks[localId] = parentRunSyncId;
              } else {
                unresolvedParentLinks.remove(localId);
              }
            }
            pulled++;
            onItemCompleted?.call();
            maxServerUpdatedAt = _context.maxTimestamp(
              maxServerUpdatedAt,
              serverUpdatedAt,
            );
          } catch (e) {
            if (e is SyncOwnershipException) rethrow;
            if (_context.isDecryptError(e)) {
              if (v2Window == null) {
                await _context.advanceCursorIfSafe(
                  'agent_run',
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
              entityType: 'agent_run',
              syncId: rowSyncId,
              step: step,
              error: e,
              serverUpdatedAt: rowServerUpdatedAt,
              runId: runId,
            );
          }
        }
      }

      for (final link in unresolvedParentLinks.entries.toList()) {
        final parent =
            await (_db.select(_db.agentRuns)..where(
                  (run) =>
                      run.syncId.equals(link.value) &
                      run.isDeleted.equals(false),
                ))
                .getSingleOrNull();
        if (parent != null) {
          _context.requireOwner();
          await (_db.update(_db.agentRuns)
                ..where((run) => run.id.equals(link.key)))
              .write(AgentRunsCompanion(parentRunId: Value(parent.id)));
          unresolvedParentLinks.remove(link.key);
          AppLogger.instance.event(
            LogEvents.syncParentResolutionTrace,
            fields: {
              'runRef': LogValue.ref(SyncLog.runRef(runId)),
              'entityType': LogValue.token('agent_run'),
              'relation': LogValue.token('parent_run'),
              'reason': LogValue.token('parent_linked'),
              'rowRef': LogValue.ref(LogRef.rowId(link.key)),
              'parentRef': LogValue.ref(LogRef.rowId(parent.id)),
            },
          );
        }
      }

      if (persistCursor) {
        await _context.completeEntityWindow(
          'agent_run',
          _context.entityWatermark(maxServerUpdatedAt, quarantined),
          v2Window,
          hasQuarantinedRows: quarantined.isNotEmpty,
        );
      }
      AppLogger.instance.event(
        LogEvents.syncEntityPullTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('agent_run'),
          'phase': LogValue.token('complete'),
          'pulled': LogValue.count(pulled),
          'quarantined': LogValue.count(quarantined.length),
        },
      );
      return quarantined.isEmpty
          ? SyncResult.success(pulledCount: pulled)
          : SyncResult.partial(quarantined: quarantined, pulledCount: pulled);
      // log-hygiene: ignore boundedRemote emitted the one line for this outcome
    } on BoundedRemoteTimeout catch (e) {
      // boundedRemote emitted sync.pull.timed_out with the entity type.
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      if (e is SyncEncryptionException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncEntityPullFailed,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('agent_run'),
        },
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      return SyncResult.failure(SyncLog.errorSummary(e), cause: e);
    }
  }
}
