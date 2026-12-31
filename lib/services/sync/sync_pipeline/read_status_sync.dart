// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';
import 'package:supabase_flutter/supabase_flutter.dart';

import '../../../core/database/database.dart';
import '../../../core/utils/log_ref.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../bounded_postgrest.dart';
import '../sync_auth_service.dart';
import '../sync_encryption_service.dart';
import '../sync_identity_guard.dart';
import '../sync_queue_manager.dart';
import 'realtime_subscription.dart';
import 'cursor_manager.dart';
import 'pull_pipeline_conversation_base.dart';
import 'sync_state_machine.dart';

/// Pushes a conversation's `lastReadAt` without overwriting a newer remote
/// conversation snapshot.
///
/// Each attempt reads the authoritative remote payload, merges only the
/// monotonic read marker, and submits the server revision it read as the
/// optimistic-concurrency base. A concurrent remote edit rejects that write;
/// the bounded retry reads and merges the newer payload.
///
/// A merge that cannot finish now (offline, a timeout, sync not ready, or a
/// row upload still queued) is kept for [retryPending], which runs after the
/// next successful sync cycle. The pending conversations live in this
/// partition's database, so a restart keeps them and an account switch never
/// sees them.
class ReadStatusSync {
  final SyncTimeouts _timeouts;
  final AppDatabase _db;
  final SyncEncryptionService _encryption;
  final SyncAuthService _auth;
  final SupabaseClient _supabase;
  final RealtimeSubscription _realtime;
  final bool Function() _isReady;
  final Future<bool> Function()? _syncIsOff;
  final SyncQueueManager _queueManager;
  final SyncStateMachine _state;
  late final SyncIdentityGuard _ownershipGuard;
  final Future<String?> Function(Conversation)? _folderSyncIdForConversation;
  late final _PendingReadMerges _pending = _PendingReadMerges(_db);

  ReadStatusSync({
    required AppDatabase db,
    required SyncEncryptionService encryption,
    required SyncAuthService auth,
    required SupabaseClient supabase,
    required RealtimeSubscription realtime,
    required SyncQueueManager queueManager,
    required SyncStateMachine state,
    required bool Function() isReady,
    Future<bool> Function()? syncIsOff,
    SyncIdentityGuard? ownershipGuard,
    SyncTimeouts timeouts = const SyncTimeouts(),
    Future<String?> Function(Conversation)? folderSyncIdForConversation,
  }) : _timeouts = timeouts,
       _db = db,
       _encryption = encryption,
       _auth = auth,
       _supabase = supabase,
       _queueManager = queueManager,
       _state = state,
       _realtime = realtime,
       _isReady = isReady,
       _syncIsOff = syncIsOff,
       _folderSyncIdForConversation = folderSyncIdForConversation {
    _ownershipGuard =
        ownershipGuard ??
        SyncIdentityGuard.fromCurrentSession(
          currentSupabaseUserId: () => _auth.userId,
        );
  }

  String _requireOwner() =>
      _ownershipGuard.requireOwnedAuthenticatedPartition();

  Future<T> _boundedReadStatusRead<T>(
    Future<T> operation, {
    required String operationName,
  }) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPullTimedOut,
      within: _timeouts.read,
      fields: {
        'entityType': LogValue.token('read_status'),
        'operation': LogValue.token(operationName),
        'budget': LogValue.elapsed(_timeouts.read),
      },
    );
  }

  Future<T> _boundedReadStatusWrite<T>(
    Future<T> operation, {
    required String operationName,
  }) {
    return boundedRemote(
      operation,
      event: LogEvents.syncPushTimedOut,
      within: _timeouts.write,
      fields: {
        'entityType': LogValue.token('read_status'),
        'operation': LogValue.token(operationName),
        'budget': LogValue.elapsed(_timeouts.write),
      },
    );
  }

  /// Serializes the local marker write and its remote merge with every full
  /// sync operation. This prevents a read-marker acknowledgement from
  /// advancing the server while leaving the local base revision behind.
  Future<void> push(int conversationId, {DateTime? readAt}) async {
    await _merge(conversationId, readAt: readAt);
  }

  /// Merges the markers earlier merges left behind, after a sync cycle that
  /// reached the server.
  ///
  /// One pass per successful cycle, ending at the first merge that fails
  /// again: a device that drops offline waits for the next successful cycle
  /// instead of retrying in a loop. Only the account that owns this partition
  /// is ever sent its markers.
  Future<void> retryPending() async {
    if (!_isReady() || _state.isWiping) return;
    var merged = 0;
    var pendingCount = 0;
    try {
      _requireOwner();
      final pending = await _pending.load();
      pendingCount = pending.length;
      if (pending.isEmpty) return;
      for (final conversationId in pending.take(_retryBatch)) {
        final outcome = await _merge(conversationId);
        if (outcome == _MergeOutcome.failed) break;
        if (outcome == _MergeOutcome.settled) merged++;
      }
      AppLogger.instance.event(
        LogEvents.syncReadStatusTrace,
        fields: {
          'reason': LogValue.token('retry_pass'),
          'pendingCount': LogValue.count(pendingCount),
          'mergedCount': LogValue.count(merged),
        },
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        error is SyncOwnershipException
            ? LogEvents.syncReadStatusTrace
            : LogEvents.syncReadStatusDegraded,
        fields: {
          'reason': LogValue.token('retry_pass'),
          'pendingCount': LogValue.count(pendingCount),
          'mergedCount': LogValue.count(merged),
        },
        error: error,
        stackTrace: stackTrace,
      );
    }
  }

  /// Merges at most this many markers per pass, so a long offline spell
  /// spreads its backlog over several cycles.
  static const _retryBatch = 20;

  Future<_MergeOutcome> _merge(int conversationId, {DateTime? readAt}) async {
    _requireOwner();
    while (_state.isSyncing) {
      await _state.waitUntilIdle();
      _requireOwner();
    }
    if (_state.isWiping) return _MergeOutcome.failed;

    _state.acquireLock();
    try {
      if (readAt != null) {
        final current = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
        _requireOwner();
        if (current != null &&
            !current.isDeleted &&
            (current.lastReadAt == null ||
                readAt.isAfter(current.lastReadAt!))) {
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(conversationId)))
              .write(ConversationsCompanion(lastReadAt: Value(readAt)));
        }
      }
      final outcome = await _pushLocked(conversationId);
      _requireOwner();
      final settled = outcome == _MergeOutcome.settled;
      if (await _pending.record(conversationId, pending: !settled) &&
          !settled) {
        AppLogger.instance.event(
          LogEvents.syncReadStatusTrace,
          fields: {
            'reason': LogValue.token('retry_pending'),
            'rowRef': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
      }
      return outcome;
    } finally {
      _state.releaseLock();
    }
  }

  /// Whether the server copy now holds this device's marker, or never will
  /// need it from this merge.
  Future<_MergeOutcome> _pushLocked(int conversationId) async {
    _requireOwner();
    if (!_isReady() || (await _syncIsOff?.call() ?? false)) {
      AppLogger.instance.event(
        LogEvents.syncReadStatusTrace,
        fields: {'reason': LogValue.token('not_ready')},
      );
      return _MergeOutcome.failed;
    }

    try {
      final conversation = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conversationId))).getSingleOrNull();
      if (conversation == null) {
        AppLogger.instance.event(
          LogEvents.syncReadStatusTrace,
          fields: {
            'reason': LogValue.token('conversation_missing'),
            'rowRef': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
        return _MergeOutcome.settled;
      }
      if (conversation.syncId == null) {
        AppLogger.instance.event(
          LogEvents.syncReadStatusTrace,
          fields: {
            'reason': LogValue.token('conversation_unsynced'),
            'rowRef': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
        // Its first upload carries the marker.
        return _MergeOutcome.settled;
      }
      if (conversation.isDeleted) return _MergeOutcome.settled;
      if (conversation.pendingSync) {
        AppLogger.instance.event(
          LogEvents.syncReadStatusTrace,
          fields: {
            'reason': LogValue.token('conversation_pending'),
            'rowRef': LogValue.ref(LogRef.rowId(conversationId)),
          },
        );
        // The queued upload carries the marker, unless a remote edit wins
        // over it: then only a later merge can bring the marker back.
        return _MergeOutcome.waiting;
      }

      const maxAttempts = 3;
      for (var attempt = 1; attempt <= maxAttempts; attempt++) {
        _requireOwner();
        final remote = await _boundedReadStatusRead(
          _supabase
              .from('sync_conversations')
              .select('encrypted_data,nonce,is_deleted,revision,updated_at')
              .eq('user_id', _requireOwner())
              .eq('sync_id', conversation.syncId!)
              .maybeSingle(),
          operationName: 'authoritative_read',
        );
        if (remote?['is_deleted'] == true) return _MergeOutcome.settled;
        _requireOwner();

        late final EncryptedSyncData encrypted;
        late final int baseRevision;
        late final int pushedRevision;
        late final int expectedQueueBaseRevision;
        Map<String, dynamic>? unchangedContent;
        if (remote == null) {
          baseRevision = -1;
          pushedRevision = 1;
          expectedQueueBaseRevision = conversation.localRevision;
          String? folderSyncId = await _folderSyncIdForConversation?.call(
            conversation,
          );
          if (_folderSyncIdForConversation == null &&
              conversation.folderId != null) {
            final folder =
                await (_db.select(_db.folders)
                      ..where((t) => t.id.equals(conversation.folderId!)))
                    .getSingleOrNull();
            folderSyncId = folder?.syncId;
          }
          encrypted = await _encryption.encryptConversation(
            conversation,
            context: SyncCiphertextContext(
              ownerUserId: _requireOwner(),
              recordType: 'sync_conversations',
              recordId: conversation.syncId!,
              revision: pushedRevision,
            ),
            folderSyncId: folderSyncId,
          );
        } else {
          baseRevision = remote['revision'] as int? ?? 1;
          pushedRevision = baseRevision + 1;
          expectedQueueBaseRevision = conversation.localRevision;
          final data = await _encryption.decryptConversation(
            EncryptedSyncData(
              encryptedContent: remote['encrypted_data'] as String,
              nonce: remote['nonce'] as String,
            ),
            context: SyncCiphertextContext(
              ownerUserId: _requireOwner(),
              recordType: 'sync_conversations',
              recordId: conversation.syncId!,
              revision: baseRevision,
            ),
          );
          final remoteReadRaw = data['last_read_at'] as String?;
          final remoteRead = remoteReadRaw == null
              ? null
              : DateTime.tryParse(remoteReadRaw);
          final localRead = conversation.lastReadAt;
          if (localRead == null ||
              (remoteRead != null && !localRead.isAfter(remoteRead))) {
            return _MergeOutcome.settled;
          }
          if (await ConversationConflictBase(
            _db,
          ).matches(conversation.syncId!, conversation.localRevision, data)) {
            unchangedContent = data;
          }
          data['last_read_at'] = localRead.toUtc().toIso8601String();
          encrypted = await _encryption.encryptJson(
            data,
            context: SyncCiphertextContext(
              ownerUserId: _requireOwner(),
              recordType: 'sync_conversations',
              recordId: conversation.syncId!,
              revision: pushedRevision,
            ),
          );
        }

        try {
          _requireOwner();
          await _boundedReadStatusWrite(
            _supabase.from('sync_conversations').upsert({
              'user_id': _requireOwner(),
              'sync_id': conversation.syncId,
              'encrypted_data': encrypted.encryptedContent,
              'nonce': encrypted.nonce,
              'is_deleted': false,
              'revision': pushedRevision,
              'base_revision': baseRevision,
              'updated_at': DateTime.now().toUtc().toIso8601String(),
            }, onConflict: 'user_id,sync_id'),
            operationName: 'upsert',
          );
        } catch (error) {
          // An unknown write must leave this loop. The next invocation reads
          // the authoritative payload again before deciding what to push.
          if (attempt < maxAttempts && _isRevisionConflict(error)) {
            continue;
          }
          rethrow;
        }

        final ack = await _boundedReadStatusRead(
          _supabase
              .from('sync_conversations')
              .select('revision,is_deleted')
              .eq('user_id', _requireOwner())
              .eq('sync_id', conversation.syncId!)
              .maybeSingle(),
          operationName: 'ack_read',
        );
        final serverRevision = ack?['revision'] as int?;
        _requireOwner();
        final serverIsDeleted = ack?['is_deleted'] as bool?;
        if (serverRevision != pushedRevision || serverIsDeleted != false) {
          throw StateError(
            'SYNC_ACK_SUPERSEDED: sync_conversations expected '
            'revision=$pushedRevision isDeleted=false but read '
            'revision=$serverRevision isDeleted=$serverIsDeleted',
          );
        }
        final acknowledgedRevision = serverRevision!;
        // A read-marker write acknowledges the remote payload, not necessarily
        // the content this device has seen. Keep the old base unless its saved
        // digest proves the remote changes were read-marker-only. A later pull
        // can then adopt unseen edits or preserve a concurrent local conflict.
        if (remote == null || unchangedContent != null) {
          await _db.transaction(() async {
            _requireOwner();
            final acknowledged =
                await (_db.update(_db.conversations)
                      ..where((t) => t.id.equals(conversationId))
                      ..where(
                        (t) =>
                            t.localRevision.equals(conversation.localRevision),
                      )
                      ..where((t) => t.pendingSync.equals(false))
                      ..where((t) => t.isDeleted.equals(false)))
                    .write(
                      ConversationsCompanion(
                        localRevision: Value(acknowledgedRevision),
                      ),
                    );
            if (acknowledged != 1) {
              _requireOwner();
              await _queueManager.advanceEntityBaseRevisionAfterAck(
                entityType: 'conversation',
                entityId: conversationId,
                expectedBaseRevision: expectedQueueBaseRevision,
                acknowledgedRevision: acknowledgedRevision,
              );
            }

            if (unchangedContent != null) {
              _requireOwner();
              await ConversationConflictBase(_db).remember(
                conversation.syncId!,
                acknowledgedRevision,
                unchangedContent,
              );
            }
          });
        }

        _requireOwner();
        await _realtime.incrementVersion();
        AppLogger.instance.event(
          LogEvents.syncReadStatusTrace,
          fields: {
            'reason': LogValue.token('complete'),
            'rowRef': LogValue.ref(LogRef.rowId(conversationId)),
            'entityRef': LogValue.ref(LogRef.uuid(conversation.syncId)),
            'previousRevision': LogValue.number(conversation.localRevision),
            'nextRevision': LogValue.number(acknowledgedRevision),
            'baseAdvanced': LogValue.flag(
              remote == null || unchangedContent != null,
            ),
          },
        );

        return _MergeOutcome.settled;
      }
    } catch (e) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncReadStatusDegraded,
        fields: {'rowRef': LogValue.ref(LogRef.rowId(conversationId))},
        error: e,
        localErrorDetail: true,
      );
    }
    return _MergeOutcome.failed;
  }

  bool _isRevisionConflict(Object error) {
    // 'PT409' is what a current server raises for a permanent revision
    // conflict; '40001' is the pre-20260922100000 code and is kept for older
    // servers.
    return error is PostgrestException &&
        (error.code == 'PT409' ||
            error.code == '40001' ||
            error.message.toLowerCase().contains('stale sync revision'));
  }
}

enum _MergeOutcome {
  /// The server copy holds the marker, or never needs it from this device.
  settled,

  /// A queued upload of the conversation should carry the marker.
  waiting,

  /// The merge could not run or did not finish; the next successful cycle
  /// tries again.
  failed,
}

/// Conversations whose marker merge has not landed yet.
///
/// Kept under a reserved key in this partition's `sync_state` table, next to
/// its pull cursors, so a restart keeps them and another account's partition
/// never sees them. A forced re-pull preserves these pending user intents.
/// Sign-out and partition wipes still drop them with the sync bookkeeping;
/// the read markers themselves stay on the conversations.
final class _PendingReadMerges {
  _PendingReadMerges(this._db);

  static const _key = CursorManager.readStatusRetryKey;

  final AppDatabase _db;

  Future<List<int>> load() async {
    final row = await (_db.select(
      _db.syncState,
    )..where((t) => t.entityType.equals(_key))).getSingleOrNull();
    final raw = row?.lastSyncCursor;
    if (raw == null) return <int>[];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map && decoded['v'] == 1 && decoded['ids'] is List) {
        return [
          for (final id in decoded['ids'] as List)
            if (id is int) id,
        ];
      }
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.syncReadStatusDegraded,
        fields: {'reason': LogValue.token('retry_state_invalid')},
        error: error,
      );
    }
    return <int>[];
  }

  /// Adds or removes [conversationId]; returns whether anything changed.
  Future<bool> record(int conversationId, {required bool pending}) {
    return _db.transaction(() async {
      final ids = await load();
      if (ids.contains(conversationId) == pending) return false;
      if (pending) {
        ids.add(conversationId);
      } else {
        ids.remove(conversationId);
      }
      final rows = _db.delete(_db.syncState)
        ..where((t) => t.entityType.equals(_key));
      await rows.go();
      if (ids.isNotEmpty) {
        await _db
            .into(_db.syncState)
            .insert(
              SyncStateCompanion.insert(
                entityType: _key,
                lastSyncCursor: Value(jsonEncode({'v': 1, 'ids': ids})),
              ),
            );
      }
      return true;
    });
  }
}
