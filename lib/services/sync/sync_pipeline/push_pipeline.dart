// SPDX-License-Identifier: MIT
import 'dart:ui';

import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:uuid/uuid.dart';

import '../../../core/database/cascade_delete.dart';
import '../../../core/database/conversation_preferences_store.dart';
import '../../../core/database/cost_event_attribution.dart';
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart' hide SyncState;
import '../../../core/errors/exceptions.dart';
import '../../../core/utils/log_ref.dart';
import '../../../features/agent/domain/agent_memory.dart'
    show isSyncableAgentMemoryType;
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../conversation_preference_sync.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_log.dart';
import '../queue/held_conversation_deletes.dart';
import '../sync_queue_manager.dart';
import '../sync_types.dart';
import '../sync_push_refresh_failure.dart';
import 'push_batch_selection.dart';
import 'sync_state_machine.dart';
import 'pull_pipeline_conversation_base.dart';

part 'push_pipeline_conversations.dart';
part 'push_pipeline_agent_memories.dart';
part 'push_pipeline_agent_runs.dart';
part 'push_pipeline_cost_events.dart';
part 'push_pipeline_tombstones.dart';
part 'push_pipeline_acknowledgement.dart';

/// Drains local queued sync operations and writes encrypted rows upstream.
class PushPipeline {
  final AppDatabase _db;
  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SyncQueueManager _queueManager;
  final SupabaseClient _supabase;
  final SyncStateMachine _state;
  final SyncTimeouts _timeouts;
  final Future<String?> Function(Conversation)? _folderSyncIdForConversation;
  late final SyncIdentityGuard _ownershipGuard;
  final Future<void> Function()? _requireSyncOn;
  final Uuid _uuid = const Uuid();

  PushPipeline({
    required AppDatabase db,
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    required SyncQueueManager queueManager,
    required SupabaseClient supabase,
    required SyncStateMachine state,
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
    Future<String?> Function(Conversation)? folderSyncIdForConversation,
    Future<void> Function()? requireSyncOn,
  }) : _db = db,
       _requireSyncOn = requireSyncOn,
       _encryption = encryption,
       _auth = auth,
       _queueManager = queueManager,
       _supabase = supabase,
       _state = state,
       _timeouts = timeouts,
       _folderSyncIdForConversation = folderSyncIdForConversation {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _supabase.auth.currentUser?.id,
        );
  }

  /// Drain the push queue.
  ///
  /// Processes ALL pending operations in batches of 50, looping until the
  /// queue is empty (or no progress is made and items remain in retry-wait).
  /// [onItemCompleted] fires after each successful item — used by the
  /// orchestrator to advance the progress bar in real time.
  /// [onItemQueued] fires when an item is added to the queue mid-drain
  /// (e.g., a parent conversation enqueued for a child message).
  /// [heldEntityTypes] names entity types whose pull left rows unapplied this
  /// cycle; see [_isHeldAmbiguousCreate].
  Future<SyncResult> drain({
    VoidCallback? onItemCompleted,
    VoidCallback? onItemQueued,
    String? runId,
    Set<String> heldEntityTypes = const {},
    bool deferRefreshFailure = false,
  }) async {
    _requireOwner();
    int pushedCount = 0;
    int skippedCount = 0;
    int failedCount = 0;
    int recoveredCount = 0;
    int batchNumber = 0;
    int revisionConflictCount = 0;

    // The preference row is durable intent even if a queue hint was cleared
    // during a reset/import. Never reset a retained hint's retry/claim state.
    for (final preference in await (_db.select(
      _db.conversationPreferences,
    )..where((t) => t.pendingSync.equals(true))).get()) {
      final hint =
          await (_db.select(_db.syncQueue)..where(
                (t) =>
                    t.entityType.equals('conversation_preference') &
                    t.entityId.equals(preference.id),
              ))
              .get();
      _requireOwner();
      if (hint.isEmpty) {
        await _queueManager.enqueue(
          entityType: 'conversation_preference',
          entityId: preference.id,
          syncId: preference.syncId,
          operation: SyncOperation.update,
        );
      }
    }

    // Reconciled conflict rows move out of their temporary hold only after
    // local state proves that pull advanced beyond the rejected snapshot.
    await _queueManager.rederiveBaseRevisionsAfterConflict();
    _requireOwner();

    // Auto-recover items stuck at max retries (transient failures
    // that may have resolved, e.g. missing server table during migration)
    await _queueManager.autoRecoverStuckItems();
    _requireOwner();

    // Get initial total count for progress tracking
    int totalPending = await _queueManager.getPendingCount();
    _requireOwner();
    int initialTotal = totalPending;
    var revisionConflictDetected = false;
    final conflictedEntityTypes = <String>{};

    try {
      while (true) {
        batchNumber++;

        final operations = await selectPushBatch(
          _queueManager,
          _requireOwner,
          heldEntityTypes,
          runId,
        );

        if (operations.isEmpty) {
          final remainingPending = await _queueManager.getPendingCount();
          if (remainingPending == 0) {
            _state.setStatus(
              _state.currentStatus.copyWith(
                pendingChanges: 0,
                pendingFolders: 0,
                pendingConversations: 0,
                pendingMessages: 0,
                pendingAttachments: 0,
              ),
            );
          }
          if (batchNumber == 1) {
            AppLogger.instance.event(
              LogEvents.syncPushTrace,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'reason': LogValue.token('empty'),
              },
            );
          } else {
            AppLogger.instance.event(
              LogEvents.syncPushObserved,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'phase': LogValue.token('batches_complete'),
                'batch': LogValue.count(batchNumber),
              },
            );
          }
          break;
        }

        final stats = await _queueManager.getStats();
        _requireOwner();
        totalPending = stats.pendingCount;

        AppLogger.instance.event(
          LogEvents.syncPushBatchStarted,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'batch': LogValue.count(batchNumber),
            'count': LogValue.count(operations.length),
          },
        );

        final pendingFolders = stats.countByEntityType['folder'] ?? 0;
        final pendingConversations =
            stats.countByEntityType['conversation'] ?? 0;
        final pendingMessages = stats.countByEntityType['message'] ?? 0;
        final pendingAttachments = stats.countByEntityType['attachment'] ?? 0;

        final progress = initialTotal > 0
            ? 0.1 + (0.4 * (1 - (totalPending / initialTotal)))
            : 0.1;
        _state.setStatus(
          _state.currentStatus.copyWith(
            progress: progress,
            pendingChanges: totalPending,
            pendingFolders: pendingFolders,
            pendingConversations: pendingConversations,
            pendingMessages: pendingMessages,
            pendingAttachments: pendingAttachments,
          ),
        );

        int batchPushed = 0;
        int batchSkipped = 0;
        int batchBusy = 0;
        int consecutiveNetworkErrors = 0;

        for (final op in operations) {
          // Before the claim, which already marks the row as attempted.
          await _requireSyncOn?.call();
          _requireOwner();
          final claimToken = await _queueManager.claimForProcessing(op);
          _requireOwner();
          if (claimToken == null) {
            skippedCount++;
            batchSkipped++;
            continue;
          }

          try {
            AppLogger.instance.event(
              LogEvents.syncPushItemTrace,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'entityType': LogValue.token(op.entityType),
                'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                'operation': LogValue.name(op.operation),
                'phase': LogValue.token('processing'),
                'retryCount': LogValue.count(op.retryCount),
              },
            );

            switch (op.entityType) {
              case 'conversation_preference':
                await ConversationPreferenceSync(
                  db: _db,
                  encryption: _encryption,
                  supabase: _supabase,
                  guard: _ownershipGuard,
                  timeouts: _timeouts,
                ).push(op.entityId);
                break;
              case 'folder':
                await _pushFolder(op, runId: runId);
                if (op.operation == SyncOperation.delete) {
                  _requireOwner();
                  await _purgeDeletedFolder(op.entityId);
                }
                break;
              case 'conversation':
                final mayPurgeConversation = await _pushConversation(
                  op,
                  runId: runId,
                );
                if (mayPurgeConversation &&
                    op.operation == SyncOperation.delete) {
                  _requireOwner();
                  await _purgeDeletedConversation(op.entityId);
                }
                break;
              case 'message':
                final mayPurgeMessage = await _pushMessage(op, runId: runId);
                if (mayPurgeMessage && op.operation == SyncOperation.delete) {
                  _requireOwner();
                  await _purgeDeletedMessage(op.entityId);
                }
                break;
              case 'tool_data':
                await _pushToolData(op, runId: runId);
                if (op.operation == SyncOperation.delete) {
                  _requireOwner();
                  await _purgeDeletedToolData(op.entityId);
                }
                break;
              case 'agent_memory':
                await _pushAgentMemory(op, runId: runId);
                if (op.operation == SyncOperation.delete) {
                  _requireOwner();
                  await _purgeDeletedAgentMemory(op.entityId);
                }
                break;
              case 'agent_run':
                await _pushAgentRun(op, runId: runId);
                // Agent-run tombstones stay local after server acknowledgement.
                break;
              case 'cost_event':
                await _pushCostEvent(op, runId: runId);
                break;
              case 'attachment':
                // Legacy queue rows are only upload hints. AttachmentSyncService
                // independently scans local attachment state after this drain.
                break;
            }

            _requireOwner();
            await _queueManager.markCompleted(op.id, claimToken: claimToken);
            pushedCount++;
            batchPushed++;
            consecutiveNetworkErrors = 0;
            onItemCompleted?.call();
            AppLogger.instance.event(
              LogEvents.syncPushItemTrace,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'entityType': LogValue.token(op.entityType),
                'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                'phase': LogValue.token('complete'),
              },
            );
          } catch (e, stackTrace) {
            if (e is SyncOwnershipException) rethrow;
            if (e is BoundedRemoteTimeout) {
              // UNKNOWN outcome: the upsert may have landed. Do not charge a
              // retry — markFailed would let five timeouts strand a change
              // whose write succeeded. boundedRemote emitted the structured
              // timeout event with this operation's safe fields.
              _requireOwner();
              await _queueManager.markNetworkFailed(
                op.id,
                e.toString(),
                claimToken: claimToken,
              );
              _state.setStatus(
                _state.currentStatus.copyWith(
                  state: SyncState.offline,
                  reason: SyncStatusReason.networkErrorWillRetry,
                ),
              );
              batchSkipped++;
              skippedCount++;
              consecutiveNetworkErrors++;
              if (consecutiveNetworkErrors >= 3) {
                AppLogger.instance.event(
                  LogEvents.syncPushBatchDegraded,
                  fields: {
                    'runRef': LogValue.ref(SyncLog.runRef(runId)),
                    'reason': LogValue.token('network_errors'),
                    'count': LogValue.count(consecutiveNetworkErrors),
                  },
                );
                final remaining =
                    operations.length - batchPushed - batchSkipped;
                skippedCount += remaining;
                break;
              }
              continue;
            }
            if ((deferRefreshFailure ? syncPushRefreshFailure(e) : null)
                case final refresh?) {
              _requireOwner();
              await _queueManager.markNetworkFailed(
                op.id,
                SyncStatusReason.pendingRetry.code,
                claimToken: claimToken,
              );
              return SyncResult.failure(
                SyncStatusReason.pendingRetry.code,
                reason: SyncStatusReason.pendingRetry,
                pushedCount: pushedCount,
                cause: SyncReasonException(
                  SyncStatusReason.pendingRetry,
                  cause: refresh,
                ),
              );
            }
            if (e is _LocalSnapshotSuperseded) {
              AppLogger.instance.event(
                LogEvents.syncPushItemObserved,
                fields: {
                  'entityType': LogValue.token(op.entityType),
                  'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                  'reason': LogValue.token('local_snapshot_superseded'),
                },
                error: e,
              );
              skippedCount++;
              batchSkipped++;
              continue;
            }
            if (_isDuplicateKeyError(e)) {
              AppLogger.instance.event(
                LogEvents.syncPushItemObserved,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token(op.entityType),
                  'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                  'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                  'reason': LogValue.token('duplicate_recovery'),
                },
              );
              final recovered = await _recoverSyncIdFromServer(op);
              if (recovered) {
                _requireOwner();
                await _queueManager.markCompleted(
                  op.id,
                  claimToken: claimToken,
                );
                recoveredCount++;
                pushedCount++;
                batchPushed++;
                onItemCompleted?.call();
                continue;
              }
            }

            if (e.toString().contains('Parent conversation not synced')) {
              final conversationId = switch (op.entityType) {
                'message' =>
                  (await (_db.select(_db.messages)
                            ..where((t) => t.id.equals(op.entityId)))
                          .getSingleOrNull())
                      ?.conversationId,
                'agent_run' =>
                  (await (_db.select(_db.agentRuns)
                            ..where((t) => t.id.equals(op.entityId)))
                          .getSingleOrNull())
                      ?.conversationId,
                _ => null,
              };

              if (conversationId != null) {
                final conversation = await (_db.select(
                  _db.conversations,
                )..where((t) => t.id.equals(conversationId))).getSingleOrNull();

                if (conversation == null) {
                  if (op.entityType == 'agent_run') {
                    skippedCount++;
                    batchSkipped++;
                    continue;
                  }
                  AppLogger.instance.event(
                    LogEvents.syncPushItemDegraded,
                    fields: {
                      'runRef': LogValue.ref(SyncLog.runRef(runId)),
                      'entityType': LogValue.token('message'),
                      'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                      'reason': LogValue.token('parent_deleted'),
                    },
                  );
                  _requireOwner();
                  await _queueManager.markFailed(
                    op.id,
                    'Parent conversation deleted',
                    claimToken: claimToken,
                  );
                  failedCount++;
                  continue;
                }

                if (conversation.syncId == null ||
                    conversation.syncId!.isEmpty) {
                  AppLogger.instance.event(
                    LogEvents.syncPushItemObserved,
                    fields: {
                      'runRef': LogValue.ref(SyncLog.runRef(runId)),
                      'entityType': LogValue.token('conversation'),
                      'rowRef': LogValue.ref(LogRef.rowId(conversation.id)),
                      'entityRef': LogValue.ref(
                        LogRef.uuid(conversation.syncId),
                      ),
                      'reason': LogValue.token('parent_queued'),
                    },
                  );
                  final queueId = await _queueManager.enqueue(
                    entityType: 'conversation',
                    entityId: conversation.id,
                    operation: SyncOperation.create,
                    skipIfExists: true,
                  );
                  if (queueId > 0) {
                    onItemQueued?.call();
                  }
                }
              }

              AppLogger.instance.event(
                LogEvents.syncPushItemTrace,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token(op.entityType),
                  'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                  'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                  'phase': LogValue.token('skipped'),
                  'reason': LogValue.token('parent_unsynced'),
                },
              );
              skippedCount++;
              batchSkipped++;
              continue;
            }

            if (_isNetworkError(e)) {
              _requireOwner();
              await _queueManager.markNetworkFailed(
                op.id,
                e.toString(),
                claimToken: claimToken,
              );
              AppLogger.instance.event(
                LogEvents.syncPushItemDegraded,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token(op.entityType),
                  'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                  'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                  'reason': LogValue.token('network_error'),
                },
                error: e,
                localErrorDetail: true,
              );
              _state.setStatus(
                _state.currentStatus.copyWith(
                  state: SyncState.offline,
                  reason: SyncStatusReason.networkErrorWillRetry,
                ),
              );
              batchSkipped++;
              skippedCount++;
              consecutiveNetworkErrors++;
              if (consecutiveNetworkErrors >= 3) {
                AppLogger.instance.event(
                  LogEvents.syncPushBatchDegraded,
                  fields: {
                    'runRef': LogValue.ref(SyncLog.runRef(runId)),
                    'reason': LogValue.token('network_errors'),
                    'count': LogValue.count(consecutiveNetworkErrors),
                  },
                );
                final remaining =
                    operations.length - batchPushed - batchSkipped;
                skippedCount += remaining;
                break;
              }
              continue;
            }

            final cause = SyncLog.unwrapCause(e);
            if (cause is PostgrestException && cause.code == '55P03') {
              // Admission is temporarily owned by another transaction. A busy
              // server says nothing about row validity; never spend the finite
              // retry budget and strand a correct offline/guest-era mutation.
              _requireOwner();
              await _queueManager.markNetworkFailed(
                op.id,
                'server_busy',
                claimToken: claimToken,
              );
              // boundedRemote alone reports the refusal; markNetworkFailed
              // persists its backoff silently. This observation records the
              // queue disposition and its next-cycle obligation.
              AppLogger.instance.event(
                LogEvents.syncPushItemObserved,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token(op.entityType),
                  'reason': LogValue.token('server_busy'),
                },
              );
              batchBusy++;
              batchSkipped++;
              skippedCount++;
              continue;
            }

            final serverWriteBlockReason = _serverWriteBlockReason(e);
            if (serverWriteBlockReason != null) {
              AppLogger.instance.event(
                LogEvents.syncPushBlocked,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token(op.entityType),
                  'operation': LogValue.name(op.operation),
                  'reason': LogValue.token(serverWriteBlockReason),
                },
                error: SyncLog.unwrapCause(e),
                stackTrace: stackTrace,
                localErrorDetail: true,
              );
              return SyncResult.failure(serverWriteBlockReason);
            }

            if (_isRevisionConflictError(e)) {
              revisionConflictDetected = true;
              revisionConflictCount++;
              conflictedEntityTypes.add(op.entityType);
              if (_isBaseRevisionConflictError(e)) {
                await _queueManager.markRevisionConflictFailed(
                  op.id,
                  claimToken: claimToken,
                );
              } else {
                _requireOwner();
                await _queueManager.markFailed(
                  op.id,
                  e.toString(),
                  claimToken: claimToken,
                );
              }
              failedCount++;
              AppLogger.instance.event(
                LogEvents.syncPushItemObserved,
                fields: {
                  'runRef': LogValue.ref(SyncLog.runRef(runId)),
                  'entityType': LogValue.token(op.entityType),
                  'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                  'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                  'reason': LogValue.token('revision_conflict'),
                },
              );
              continue;
            }
            _requireOwner();
            await _queueManager.markFailed(
              op.id,
              e.toString(),
              claimToken: claimToken,
            );
            failedCount++;
            AppLogger.instance.event(
              LogEvents.syncPushItemDegraded,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'entityType': LogValue.token(op.entityType),
                'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
                'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
                'reason': LogValue.token('push_failed'),
              },
              error: e,
              localErrorDetail: true,
            );
          }
        }

        AppLogger.instance.event(
          batchBusy > 0 &&
                  batchBusy == batchSkipped &&
                  batchBusy + batchPushed == operations.length
              ? LogEvents.syncPushObserved
              : batchSkipped > 0
              ? LogEvents.syncPushBatchDegraded
              : LogEvents.syncPushBatchOk,
          fields: {
            'runRef': LogValue.ref(SyncLog.runRef(runId)),
            'batch': LogValue.count(batchNumber),
            'pushed': LogValue.count(batchPushed),
            'skipped': LogValue.count(batchSkipped),
          },
        );

        if (batchPushed == 0 && batchSkipped == operations.length) {
          final waitingCount = await _queueManager.getWaitingCount();
          if (waitingCount > 0) {
            AppLogger.instance.event(
              batchBusy == batchSkipped
                  ? LogEvents.syncPushObserved
                  : LogEvents.syncPushBatchDegraded,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'reason': LogValue.token('waiting_retry'),
                'count': LogValue.count(waitingCount),
              },
            );
            _state.setStatus(
              _state.currentStatus.copyWith(
                state: SyncState.offline,
                reason: SyncStatusReason.pendingRetry,
                pendingChanges: waitingCount,
              ),
            );
          } else {
            AppLogger.instance.event(
              LogEvents.syncPushBatchBlocked,
              fields: {
                'runRef': LogValue.ref(SyncLog.runRef(runId)),
                'reason': LogValue.token('no_progress'),
              },
            );
          }
          break;
        }
      }

      AppLogger.instance.event(
        LogEvents.syncPushObserved,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'phase': LogValue.token('complete'),
          'pushed': LogValue.count(pushedCount),
          'recovered': LogValue.count(recoveredCount),
          'skipped': LogValue.count(skippedCount),
          'failed': LogValue.count(failedCount),
        },
      );

      if (revisionConflictDetected) {
        return SyncResult(
          success: false,
          error: 'REVISION_CONFLICT',
          pushedCount: pushedCount,
          conflictCount: revisionConflictCount,
          conflictedEntityTypes: conflictedEntityTypes,
        );
      }

      return SyncResult.success(pushedCount: pushedCount);
    } catch (e, stackTrace) {
      if (e is SyncOwnershipException) rethrow;
      if (identical(e, deviceSyncStopped)) rethrow;
      AppLogger.instance.event(
        LogEvents.syncPushFailed,
        fields: {'runRef': LogValue.ref(SyncLog.runRef(runId))},
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
      return SyncResult.failure(e.toString(), cause: e);
    }
  }

  bool _isDuplicateKeyError(dynamic error) {
    final errorStr = error.toString();
    return errorStr.contains('23505') || errorStr.contains('duplicate key');
  }

  bool _isRevisionConflictError(dynamic error) {
    if (error is LoggableError &&
        error.errorCode == AppErrorCode.syncServerAckUpdatedAtMissing) {
      return true;
    }
    final errorStr = error.toString();
    // 'PT409' is what a current server raises for a permanent revision
    // conflict; '40001' is the pre-20260922100000 code and is kept so this
    // build still classifies conflicts correctly against an older server.
    return errorStr.contains('PT409') ||
        errorStr.contains('40001') ||
        errorStr.contains('SYNC_REVISION_CONFLICT') ||
        errorStr.contains('SYNC_ACK_MISSING') ||
        errorStr.contains('SYNC_ACK_SUPERSEDED') ||
        errorStr.contains('SYNC_PARENT_NOT_ACTIVE');
  }

  bool _isBaseRevisionConflictError(dynamic error) {
    final cause = SyncLog.unwrapCause(error);
    if (cause is PostgrestException) {
      return cause.message.contains('SYNC_REVISION_CONFLICT');
    }
    return cause.toString().contains('SYNC_REVISION_CONFLICT');
  }

  bool _isNetworkError(dynamic error) {
    final errorStr = error.toString().toLowerCase();
    return errorStr.contains('socketexception') ||
        errorStr.contains('failed host lookup') ||
        errorStr.contains('connection refused') ||
        errorStr.contains('connection timed out') ||
        errorStr.contains('network is unreachable') ||
        errorStr.contains('no address associated') ||
        errorStr.contains('connection reset') ||
        errorStr.contains('software caused connection abort') ||
        errorStr.contains('clientexception');
  }

  String? _serverWriteBlockReason(Object error) =>
      serverWriteBlockReason(error, source: 'push_write');

  Future<T> _boundedPushWrite<T>(Future<T> operation, SyncQueueData op) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPushTimedOut,
      within: _timeouts.write,
      fields: {
        'entityType': LogValue.token(op.entityType),
        'operation': LogValue.name(op.operation),
        'budget': LogValue.elapsed(_timeouts.write),
      },
    );
  }

  String _requireOwner() =>
      _ownershipGuard.requireOwnedAuthenticatedPartition();

  Future<Never> _handleSupersededServerAck(
    SyncQueueData op,
    int acknowledgedRevision,
  ) async {
    await _queueManager.advanceBaseRevisionAfterAck(
      queueId: op.id,
      expectedBaseRevision: op.baseRevision,
      acknowledgedRevision: acknowledgedRevision,
    );
    throw const _LocalSnapshotSuperseded();
  }

  Future<bool> _recoverSyncIdFromServer(SyncQueueData op) async {
    try {
      if (op.entityType == 'conversation') {
        final conversation = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

        if (conversation == null) return false;

        _requireOwner();
        await (_db.update(
          _db.conversations,
        )..where((t) => t.id.equals(conversation.id))).write(
          ConversationsCompanion(
            syncedAt: Value(DateTime.now()),
            pendingSync: const Value(false),
          ),
        );

        AppLogger.instance.event(
          LogEvents.syncSyncIdRecoveryObserved,
          fields: {
            'entityType': LogValue.token('conversation'),
            'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
            'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
          },
        );
        return true;
      } else if (op.entityType == 'message') {
        final message = await (_db.select(
          _db.messages,
        )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

        if (message == null) return false;

        _requireOwner();
        await (_db.update(
          _db.messages,
        )..where((t) => t.id.equals(message.id))).write(
          MessagesCompanion(
            syncedAt: Value(DateTime.now()),
            pendingSync: const Value(false),
          ),
        );

        AppLogger.instance.event(
          LogEvents.syncSyncIdRecoveryObserved,
          fields: {
            'entityType': LogValue.token('message'),
            'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
            'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
          },
        );
        return true;
      }

      return false;
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncSyncIdRecoveryFailed,
        error: SyncLog.unwrapCause(e),
        localErrorDetail: true,
      );
      return false;
    }
  }

  Future<bool> _pushMessage(SyncQueueData op, {String? runId}) async {
    final message = await (_db.select(
      _db.messages,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

    if (message == null) return true;

    final conversation = await (_db.select(
      _db.conversations,
    )..where((t) => t.id.equals(message.conversationId))).getSingleOrNull();
    if (conversation?.kind != ConversationKind.local) {
      _requireOwner();
      await (_db.update(_db.messages)..where((t) => t.id.equals(message.id)))
          .write(const MessagesCompanion(pendingSync: Value(false)));
      return false;
    }

    if (!message.pendingSync) return true;
    if (message.isDeleted != (op.operation == SyncOperation.delete)) {
      throw const _LocalSnapshotSuperseded();
    }
    if (message.isDeleted && message.syncId == null) {
      _requireOwner();
      final acknowledged =
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(message.id))
                ..where((t) => t.localRevision.equals(message.localRevision))
                ..where((t) => t.isDeleted.equals(true)))
              .write(const MessagesCompanion(pendingSync: Value(false)));
      if (acknowledged != 1) throw const _LocalSnapshotSuperseded();
      return true;
    }

    if (conversation?.syncId == null ||
        (conversation!.syncedAt == null && conversation.pendingSync)) {
      throw Exception('Parent conversation not synced');
    }

    final syncId = message.syncId ?? _uuid.v4();
    if (message.syncId == null) {
      final reserved = await _queueManager.reserveCreateSyncId(
        queueId: op.id,
        entityType: 'message',
        entityId: message.id,
        localRevision: message.localRevision,
        syncId: syncId,
      );
      if (!reserved) throw const _LocalSnapshotSuperseded();
    }

    List<Citation>? citations;
    if (message.webSearchUsed) {
      citations = await (_db.select(
        _db.citations,
      )..where((t) => t.messageId.equals(message.id))).get();
    }

    final pushedRevision = _expectedAckRevision(op);
    final encrypted = await _encryption.encryptMessage(
      message,
      context: SyncCiphertextContext(
        ownerUserId: _requireOwner(),
        recordType: 'sync_messages',
        recordId: syncId,
        revision: pushedRevision,
      ),
      citations: citations,
    );

    final msgNowUtc = DateTime.now().toUtc().toIso8601String();
    if (op.operation == SyncOperation.delete) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('message'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRef': LogValue.ref(LogRef.uuid(conversation.syncId)),
          'phase': LogValue.token('write'),
          'deleted': LogValue.flag(true),
          'revision': LogValue.number(pushedRevision),
          'updatedAt': LogValue.token(msgNowUtc),
        },
      );
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_messages').upsert({
          'user_id': _requireOwner(),
          'conversation_sync_id': conversation.syncId,
          'sync_id': syncId,
          'encrypted_data': '',
          'nonce': '',
          'is_deleted': true,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': msgNowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('message'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write_complete'),
          'deleted': LogValue.flag(true),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('message'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'parentRef': LogValue.ref(LogRef.uuid(conversation.syncId)),
          'phase': LogValue.token('write'),
          'deleted': LogValue.flag(false),
          'revision': LogValue.number(pushedRevision),
          'updatedAt': LogValue.token(msgNowUtc),
        },
      );
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_messages').upsert({
          'user_id': _requireOwner(),
          'conversation_sync_id': conversation.syncId,
          'sync_id': syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': false,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': msgNowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('message'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write_complete'),
          'deleted': LogValue.flag(false),
        },
      );
    }

    final ack = await _readServerSyncAck(
      'sync_messages',
      syncId,
      op: op,
      expectedRevision: _expectedAckRevision(op),
      expectedDeleted: message.isDeleted,
    );
    final acknowledgedRevision = ack.revision;
    _requireOwner();
    final acknowledged =
        await (_db.update(_db.messages)
              ..where((t) => t.id.equals(message.id))
              ..where((t) => t.localRevision.equals(message.localRevision))
              ..where((t) => t.isDeleted.equals(message.isDeleted)))
            .write(
              MessagesCompanion(
                syncId: Value(syncId),
                syncedAt: Value(_ackedSyncedAt(ack)),
                localRevision: Value(acknowledgedRevision),
                pendingSync: const Value(false),
              ),
            );
    if (acknowledged != 1) {
      _requireOwner();
      // An edit may supersede the snapshot without undoing the server create.
      // Retain first-write evidence independently of the still-pending edit.
      await (_db.update(_db.messages)
            ..where((t) => t.id.equals(message.id))
            ..where((t) => t.syncId.equals(syncId))
            ..where((t) => t.syncedAt.isNull()))
          .write(MessagesCompanion(syncedAt: Value(_ackedSyncedAt(ack))));
      _requireOwner();
      await _handleSupersededServerAck(op, acknowledgedRevision);
    }
    return true;
  }

  Future<void> _pushFolder(SyncQueueData op, {String? runId}) async {
    final folder = await (_db.select(
      _db.folders,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

    if (folder == null) return;
    if (!folder.pendingSync) return;
    if (folder.isDeleted != (op.operation == SyncOperation.delete)) {
      throw const _LocalSnapshotSuperseded();
    }
    if (folder.isDeleted && folder.syncId == null) {
      _requireOwner();
      final acknowledged =
          await (_db.update(_db.folders)
                ..where((t) => t.id.equals(folder.id))
                ..where((t) => t.localRevision.equals(folder.localRevision))
                ..where((t) => t.isDeleted.equals(true)))
              .write(const FoldersCompanion(pendingSync: Value(false)));
      if (acknowledged != 1) throw const _LocalSnapshotSuperseded();
      return;
    }

    final syncId = folder.syncId ?? _uuid.v4();
    if (folder.syncId == null) {
      final reserved = await _queueManager.reserveCreateSyncId(
        queueId: op.id,
        entityType: 'folder',
        entityId: folder.id,
        localRevision: folder.localRevision,
        syncId: syncId,
      );
      if (!reserved) throw const _LocalSnapshotSuperseded();
    }

    final pushedRevision = _expectedAckRevision(op);
    final encrypted = await _encryption.encryptFolder(
      folder,
      context: SyncCiphertextContext(
        ownerUserId: _requireOwner(),
        recordType: 'sync_folders',
        recordId: syncId,
        revision: pushedRevision,
      ),
    );

    final folderNowUtc = DateTime.now().toUtc().toIso8601String();
    if (op.operation == SyncOperation.delete) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write'),
          'deleted': LogValue.flag(true),
          'revision': LogValue.number(pushedRevision),
          'updatedAt': LogValue.token(folderNowUtc),
        },
      );
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_folders').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': true,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': folderNowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write_complete'),
          'deleted': LogValue.flag(true),
        },
      );
    } else {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write'),
          'deleted': LogValue.flag(false),
          'revision': LogValue.number(pushedRevision),
          'updatedAt': LogValue.token(folderNowUtc),
        },
      );
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_folders').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': false,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': folderNowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('folder'),
          'entityRef': LogValue.ref(LogRef.uuid(syncId)),
          'phase': LogValue.token('write_complete'),
          'deleted': LogValue.flag(false),
        },
      );
    }

    final ack = await _readServerSyncAck(
      'sync_folders',
      syncId,
      op: op,
      expectedRevision: _expectedAckRevision(op),
      expectedDeleted: folder.isDeleted,
    );
    final acknowledgedRevision = ack.revision;
    _requireOwner();
    final acknowledged =
        await (_db.update(_db.folders)
              ..where((t) => t.id.equals(folder.id))
              ..where((t) => t.localRevision.equals(folder.localRevision))
              ..where((t) => t.isDeleted.equals(folder.isDeleted)))
            .write(
              FoldersCompanion(
                syncId: Value(syncId),
                syncedAt: Value(_ackedSyncedAt(ack)),
                localRevision: Value(acknowledgedRevision),
                pendingSync: const Value(false),
              ),
            );
    if (acknowledged != 1) {
      _requireOwner();
      await _handleSupersededServerAck(op, acknowledgedRevision);
    }
  }

  Future<void> _pushToolData(SyncQueueData op, {String? runId}) async {
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('tool_data'),
        'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
        'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
        'operation': LogValue.name(op.operation),
        'phase': LogValue.token('started'),
      },
    );
    final toolData = await (_db.select(
      _db.toolData,
    )..where((t) => t.id.equals(op.entityId))).getSingleOrNull();

    if (toolData == null) {
      AppLogger.instance.event(
        LogEvents.syncPushItemTrace,
        fields: {
          'runRef': LogValue.ref(SyncLog.runRef(runId)),
          'entityType': LogValue.token('tool_data'),
          'rowRef': LogValue.ref(LogRef.rowId(op.entityId)),
          'entityRef': LogValue.ref(LogRef.uuid(op.syncId)),
          'phase': LogValue.token('skipped'),
          'reason': LogValue.token('local_missing'),
        },
      );
      return;
    }
    if (!toolData.pendingSync) return;
    if (toolData.isDeleted != (op.operation == SyncOperation.delete)) {
      throw const _LocalSnapshotSuperseded();
    }
    if (toolData.isDeleted && toolData.syncId == null) {
      _requireOwner();
      final acknowledged =
          await (_db.update(_db.toolData)
                ..where((t) => t.id.equals(toolData.id))
                ..where((t) => t.localRevision.equals(toolData.localRevision))
                ..where((t) => t.isDeleted.equals(true)))
              .write(const ToolDataCompanion(pendingSync: Value(false)));
      if (acknowledged != 1) throw const _LocalSnapshotSuperseded();
      return;
    }

    final conversation = await (_db.select(
      _db.conversations,
    )..where((t) => t.id.equals(toolData.conversationId))).getSingleOrNull();
    if (conversation != null && conversation.kind != ConversationKind.local) {
      _requireOwner();
      await (_db.update(_db.toolData)..where((t) => t.id.equals(toolData.id)))
          .write(const ToolDataCompanion(pendingSync: Value(false)));
      return;
    }
    if (conversation == null ||
        conversation.syncId == null ||
        (conversation.syncedAt == null && conversation.pendingSync)) {
      throw Exception('Parent conversation not synced');
    }

    final syncId = toolData.syncId ?? _uuid.v4();
    if (toolData.syncId == null) {
      final reserved = await _queueManager.reserveCreateSyncId(
        queueId: op.id,
        entityType: 'tool_data',
        entityId: toolData.id,
        localRevision: toolData.localRevision,
        syncId: syncId,
      );
      if (!reserved) throw const _LocalSnapshotSuperseded();
    }

    final pushedRevision = _expectedAckRevision(op);
    final encrypted = await _encryption.encryptToolData(
      toolData,
      context: SyncCiphertextContext(
        ownerUserId: _requireOwner(),
        recordType: 'sync_tool_data',
        recordId: syncId,
        revision: pushedRevision,
      ),
    );

    final nowUtc = DateTime.now().toUtc().toIso8601String();
    if (op.operation == SyncOperation.delete) {
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_tool_data').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'conversation_sync_id': conversation.syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': true,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': nowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
    } else {
      _requireOwner();
      await _boundedPushWrite(
        _supabase.from('sync_tool_data').upsert({
          'user_id': _requireOwner(),
          'sync_id': syncId,
          'conversation_sync_id': conversation.syncId,
          'encrypted_data': encrypted.encryptedContent,
          'nonce': encrypted.nonce,
          'is_deleted': false,
          'revision': pushedRevision,
          'base_revision': _wireBaseRevision(op),
          'updated_at': nowUtc,
        }, onConflict: 'user_id,sync_id'),
        op,
      );
    }

    final ack = await _readServerSyncAck(
      'sync_tool_data',
      syncId,
      op: op,
      expectedRevision: _expectedAckRevision(op),
      expectedDeleted: toolData.isDeleted,
    );
    final acknowledgedRevision = ack.revision;
    _requireOwner();
    final acknowledged =
        await (_db.update(_db.toolData)
              ..where((t) => t.id.equals(toolData.id))
              ..where((t) => t.localRevision.equals(toolData.localRevision))
              ..where((t) => t.isDeleted.equals(toolData.isDeleted)))
            .write(
              ToolDataCompanion(
                syncId: Value(syncId),
                localRevision: Value(acknowledgedRevision),
                pendingSync: const Value(false),
              ),
            );
    if (acknowledged != 1) {
      _requireOwner();
      await _handleSupersededServerAck(op, acknowledgedRevision);
    }
    AppLogger.instance.event(
      LogEvents.syncPushItemTrace,
      fields: {
        'runRef': LogValue.ref(SyncLog.runRef(runId)),
        'entityType': LogValue.token('tool_data'),
        'rowRef': LogValue.ref(LogRef.rowId(toolData.id)),
        'entityRef': LogValue.ref(LogRef.uuid(syncId)),
        'phase': LogValue.token('complete'),
      },
    );
  }
}

class _LocalSnapshotSuperseded with LoggableError implements Exception {
  const _LocalSnapshotSuperseded();

  @override
  String get errorCode => AppErrorCode.syncLocalSnapshotSuperseded;
}

class _MissingServerUpdatedAt with LoggableError implements Exception {
  const _MissingServerUpdatedAt();

  @override
  String get errorCode => AppErrorCode.syncServerAckUpdatedAtMissing;

  @override
  String toString() => errorCode;
}
