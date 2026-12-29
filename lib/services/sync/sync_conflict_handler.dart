// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../core/database/cascade_delete.dart';
import '../../core/database/database.dart';
import '../../core/database/local_file_cleanup.dart';
import '../../core/database/tables.dart';
import '../../core/errors/exceptions.dart';
import '../../core/utils/log_ref.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'sync_queue_manager.dart';

/// Represents a sync conflict
class SyncConflict {
  final int id;
  final String entityType; // 'conversation' or 'message'
  final int localId;
  final int? conflictId; // ID of the conflict copy (if any)
  final String localTitle;
  final String? remoteTitle;
  final DateTime localUpdatedAt;
  final DateTime? remoteUpdatedAt;
  final bool hasConflictCopy;

  SyncConflict({
    required this.id,
    required this.entityType,
    required this.localId,
    this.conflictId,
    required this.localTitle,
    this.remoteTitle,
    required this.localUpdatedAt,
    this.remoteUpdatedAt,
    required this.hasConflictCopy,
  });
}

/// Resolution strategy for conflicts
enum ConflictResolution {
  /// Keep the local version, discard remote
  keepLocal,

  /// Keep the remote version, discard local
  keepRemote,

  /// Keep both versions (default behavior)
  keepBoth,

  /// Merge: keep local but update with remote metadata
  merge,
}

/// Outcome of applying one resolution strategy to a set of conflicts.
final class ConflictResolutionBatchResult {
  const ConflictResolutionBatchResult({
    required this.resolved,
    required this.failed,
  });

  final int resolved;
  final int failed;

  int get total => resolved + failed;
}

/// The revision guard that detected a concurrent conflict change.
enum SyncConflictRevisionGuard {
  promote,
  discardPrecondition,
  discardTombstone,
  discardDelete,
}

/// A conflict changed after resolution began, so its mutation was not applied.
final class SyncConflictChangedException implements Exception {
  const SyncConflictChangedException({
    required this.entityType,
    required this.conflictId,
    required this.guard,
    required this.expectedRevision,
    required this.observedRevision,
  });

  final String entityType;
  final int conflictId;
  final SyncConflictRevisionGuard guard;
  final int expectedRevision;
  final int? observedRevision;

  @override
  String toString() => 'Sync conflict changed while resolving';
}

/// Structural link from a conflict copy to the remote-backed row it preserves.
class SyncConflictOrigin {
  final int sourceLocalId;
  final String? sourceSyncId;

  const SyncConflictOrigin({
    required this.sourceLocalId,
    required this.sourceSyncId,
  });
}

enum _ConflictSourceLookup { markerAbsent, syncId, localId, unresolved }

final class _KeepLocalOutcome {
  const _KeepLocalOutcome({
    required this.lookup,
    required this.sourceDiscarded,
    required this.sourceLocalId,
    required this.sourceSyncId,
  });

  final _ConflictSourceLookup lookup;
  final bool sourceDiscarded;
  final int? sourceLocalId;
  final String? sourceSyncId;

  Map<String, LogValue> get logFields => {
    'sourceLookup': LogValue.name(lookup),
    'sourceDiscarded': LogValue.flag(sourceDiscarded),
    'sourceLocalRef': LogValue.ref(LogRef.rowId(sourceLocalId)),
    'sourceSyncRef': LogValue.ref(LogRef.uuid(sourceSyncId)),
  };
}

/// Service for handling sync conflicts
///
/// Conflicts occur when:
/// - Both local and remote have changes to the same entity
/// - Remote deleted an entity that has local changes
///
/// The default strategy is "keep both" - creating a copy marked with
/// "[Sync Conflict]" prefix. Users can then manually resolve conflicts.
class SyncConflictHandler {
  final AppDatabase _db;
  final SyncQueueManager? _queueManager;
  final Future<void> Function()? _beforeDiscardConversationTransaction;

  /// Prefix used to mark conflict copies.
  static const conflictPrefix = '[Sync Conflict]';
  static const conflictMarkerKey = '_unbound_sync_conflict_copy';
  // Prefix-only rows created before structural markers shipped remain
  // discoverable. Rows created after this boundary must carry the marker.
  static final legacyConflictCreatedBefore = DateTime.utc(2026, 7, 24, 21, 30);

  SyncConflictHandler(
    this._db, [
    this._queueManager,
    this._beforeDiscardConversationTransaction,
  ]);

  /// Get all conversation conflicts
  Future<List<SyncConflict>> getConversationConflicts() async {
    try {
      final rows = await _conversationConflictCandidates();
      final conflicts = rows.where(_isConversationConflict);

      return await Future.wait(
        conflicts.map((c) async {
          final origin = conflictOriginFromMetadata(c.agentSettings);
          final source = origin == null
              ? null
              : (await _findConversationConflictSource(c.id, origin)).source;

          _logProjection(
            'conversation',
            c.id,
            source != null && !source.isDeleted,
          );
          return SyncConflict(
            id: c.id,
            entityType: 'conversation',
            localId: c.id,
            localTitle: c.title,
            remoteTitle: source?.isDeleted == false ? source?.title : null,
            remoteUpdatedAt: source?.isDeleted == false
                ? source?.updatedAt
                : null,
            localUpdatedAt: c.updatedAt,
            hasConflictCopy: true,
          );
        }),
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncConflictLoadFailed,
        fields: {
          'entity': LogValue.token('conversation'),
          ...failureReasonFields(e, fallbackCode: AppErrorCode.asyncReadFailed),
        },
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  /// Get all message conflicts
  Future<List<SyncConflict>> getMessageConflicts() async {
    try {
      final rows = await _messageConflictCandidates();
      final conflicts = rows.where(_isMessageConflict);

      return await Future.wait(
        conflicts.map((m) async {
          final origin = conflictOriginFromMetadata(m.requestMetadata);
          final source = origin == null
              ? null
              : (await _findMessageConflictSource(m.id, origin)).source;
          _logProjection('message', m.id, source != null && !source.isDeleted);
          return SyncConflict(
            id: m.id,
            entityType: 'message',
            localId: m.id,
            localTitle: m.content.length > 50
                ? '${m.content.substring(0, 50)}...'
                : m.content,
            remoteTitle: source?.isDeleted == false
                ? _messagePreview(source!.content)
                : null,
            remoteUpdatedAt: source?.isDeleted == false
                ? source?.createdAt
                : null,
            localUpdatedAt: m.createdAt,
            hasConflictCopy: true,
          );
        }),
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncConflictLoadFailed,
        fields: {
          'entity': LogValue.token('message'),
          ...failureReasonFields(e, fallbackCode: AppErrorCode.asyncReadFailed),
        },
        error: e,
        localErrorDetail: true,
      );
      rethrow;
    }
  }

  void _logProjection(String entity, int id, bool available) {
    AppLogger.instance.event(
      LogEvents.syncConflictCopyTrace,
      fields: {
        'entity': LogValue.token(entity),
        'conflictRef': LogValue.ref(LogRef.rowId(id)),
        'phase': LogValue.token('comparison'),
        'state': LogValue.token(
          available ? 'source_available' : 'source_unavailable',
        ),
      },
    );
  }

  static String _messagePreview(String content) =>
      content.length > 50 ? '${content.substring(0, 50)}...' : content;

  /// Get all conflicts (conversations and messages)
  Future<List<SyncConflict>> getAllConflicts() async {
    final convConflicts = await getConversationConflicts();
    final msgConflicts = await getMessageConflicts();
    return [...convConflicts, ...msgConflicts];
  }

  /// Get count of unresolved conflicts
  Future<int> getConflictCount() async {
    final conversations = await _conversationConflictCandidates();
    final messages = await _messageConflictCandidates();
    return conversations.where(_isConversationConflict).length +
        messages.where(_isMessageConflict).length;
  }

  Future<List<Conversation>> _conversationConflictCandidates() {
    return (_db.select(_db.conversations)..where(
          (t) =>
              t.isDeleted.equals(false) &
              (t.agentSettings.like('%$conflictMarkerKey%') |
                  (t.title.like('$conflictPrefix%') &
                      t.syncId.isNull() &
                      t.pendingSync.equals(true) &
                      t.createdAt.isSmallerThanValue(
                        legacyConflictCreatedBefore,
                      ))),
        ))
        .get();
  }

  Future<List<Message>> _messageConflictCandidates() {
    return (_db.select(_db.messages)..where(
          (t) =>
              t.isDeleted.equals(false) &
              (t.requestMetadata.like('%$conflictMarkerKey%') |
                  (t.content.like('$conflictPrefix%') &
                      t.syncId.isNull() &
                      t.pendingSync.equals(true) &
                      t.createdAt.isSmallerThanValue(
                        legacyConflictCreatedBefore,
                      ))),
        ))
        .get();
  }

  bool _isConversationConflict(Conversation conversation) {
    if (conflictOriginFromMetadata(conversation.agentSettings) != null) {
      return true;
    }
    return conversation.title.startsWith(conflictPrefix) &&
        conversation.syncId == null &&
        conversation.pendingSync &&
        conversation.createdAt.toUtc().isBefore(legacyConflictCreatedBefore);
  }

  bool _isMessageConflict(Message message) {
    if (conflictOriginFromMetadata(message.requestMetadata) != null) {
      return true;
    }
    return message.content.startsWith(conflictPrefix) &&
        message.syncId == null &&
        message.pendingSync &&
        message.createdAt.toUtc().isBefore(legacyConflictCreatedBefore);
  }

  /// Adds a conflict marker to an existing JSON metadata field without losing
  /// valid metadata. Non-JSON legacy values are preserved inside the marker
  /// and restored when the conflict is promoted.
  static String markConflictMetadata(
    String? metadata, {
    required int sourceLocalId,
    required String? sourceSyncId,
  }) {
    final decoded = _decodeMetadataMap(metadata);
    final markedSourceSyncId = switch (sourceSyncId) {
      final value? when value.isNotEmpty => value,
      _ => null,
    };
    final originalRaw = decoded == null ? metadata : null;
    final marker = <String, dynamic>{
      'version': 1,
      'source_local_id': sourceLocalId,
      'source_sync_id': ?markedSourceSyncId,
      'original_raw': ?originalRaw,
    };
    return jsonEncode({...?decoded, conflictMarkerKey: marker});
  }

  /// Removes the structural conflict marker before a promoted row is synced.
  static String? clearConflictMetadata(String? metadata) {
    final decoded = _decodeMetadataMap(metadata);
    if (decoded == null) return metadata;
    final marker = decoded.remove(conflictMarkerKey);
    if (marker is Map && marker['original_raw'] is String) {
      return marker['original_raw'] as String;
    }
    return decoded.isEmpty ? null : jsonEncode(decoded);
  }

  static SyncConflictOrigin? conflictOriginFromMetadata(String? metadata) {
    final decoded = _decodeMetadataMap(metadata);
    final marker = decoded?[conflictMarkerKey];
    if (marker is! Map) return null;
    final version = marker['version'];
    final sourceLocalId = marker['source_local_id'];
    if (version != 1 || sourceLocalId is! int) return null;
    final sourceSyncId = marker['source_sync_id'];
    return SyncConflictOrigin(
      sourceLocalId: sourceLocalId,
      sourceSyncId: sourceSyncId is String ? sourceSyncId : null,
    );
  }

  static Map<String, dynamic>? _decodeMetadataMap(String? metadata) {
    if (metadata == null || metadata.isEmpty) return <String, dynamic>{};
    try {
      final decoded = jsonDecode(metadata);
      return decoded is Map<String, dynamic> ? decoded : null;
    } on FormatException {
      // Metadata is free-form: rows predating the structural conflict marker
      // legitimately hold non-JSON text. Null means "no decodable marker map",
      // which callers treat as "not a conflict copy" — not a failure.
      return null;
    }
  }

  String _cleanConflictTitle(String title, {bool copy = false}) {
    final clean = title.replaceFirst('$conflictPrefix ', '');
    return copy ? '$clean (Local Copy)' : clean;
  }

  String _cleanConflictContent(String content, {bool labelLocal = false}) {
    final clean = content
        .replaceFirst('$conflictPrefix\n\n', '')
        .replaceFirst('$conflictPrefix ', '');
    return labelLocal ? '[Local Version]\n\n$clean' : clean;
  }

  Never _conflictMissing(String entityType) {
    throw StateError('Sync $entityType conflict no longer exists');
  }

  Never _resolutionChanged({
    required String entityType,
    required int conflictId,
    required SyncConflictRevisionGuard guard,
    required int expectedRevision,
    required int? observedRevision,
  }) {
    throw SyncConflictChangedException(
      entityType: entityType,
      conflictId: conflictId,
      guard: guard,
      expectedRevision: expectedRevision,
      observedRevision: observedRevision,
    );
  }

  Future<void> _promoteConversationConflict(
    int conflictId, {
    required bool keepBoth,
  }) async {
    await _db.transaction(() async {
      final conflict = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
      if (conflict == null) {
        _conflictMissing('conversation');
      }
      final updated =
          await (_db.update(_db.conversations)
                ..where((t) => t.id.equals(conflictId))
                ..where((t) => t.localRevision.equals(conflict.localRevision)))
              .write(
                ConversationsCompanion(
                  title: Value(
                    _cleanConflictTitle(conflict.title, copy: keepBoth),
                  ),
                  agentSettings: Value(
                    clearConflictMetadata(conflict.agentSettings),
                  ),
                  pendingSync: const Value(true),
                  localRevision: Value(conflict.localRevision + 1),
                ),
              );
      if (updated != 1) {
        final current = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
        _resolutionChanged(
          entityType: 'conversation',
          conflictId: conflictId,
          guard: SyncConflictRevisionGuard.promote,
          expectedRevision: conflict.localRevision,
          observedRevision: current?.localRevision,
        );
      }
      final queueManager = _queueManager;
      if (queueManager != null) {
        await queueManager.enqueue(
          entityType: 'conversation',
          entityId: conflictId,
          syncId: conflict.syncId,
          operation: conflict.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
          skipIfExists: true,
        );
      }
    });
  }

  Future<void> _promoteMessageConflict(
    int conflictId, {
    required bool keepBoth,
  }) async {
    await _db.transaction(() async {
      final conflict = await (_db.select(
        _db.messages,
      )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
      if (conflict == null) {
        _conflictMissing('message');
      }
      final updated =
          await (_db.update(_db.messages)
                ..where((t) => t.id.equals(conflictId))
                ..where((t) => t.localRevision.equals(conflict.localRevision)))
              .write(
                MessagesCompanion(
                  content: Value(
                    _cleanConflictContent(
                      conflict.content,
                      labelLocal: keepBoth,
                    ),
                  ),
                  requestMetadata: Value(
                    clearConflictMetadata(conflict.requestMetadata),
                  ),
                  pendingSync: const Value(true),
                  localRevision: Value(conflict.localRevision + 1),
                ),
              );
      if (updated != 1) {
        final current = await (_db.select(
          _db.messages,
        )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
        _resolutionChanged(
          entityType: 'message',
          conflictId: conflictId,
          guard: SyncConflictRevisionGuard.promote,
          expectedRevision: conflict.localRevision,
          observedRevision: current?.localRevision,
        );
      }
      final queueManager = _queueManager;
      if (queueManager != null) {
        await queueManager.enqueue(
          entityType: 'message',
          entityId: conflictId,
          syncId: conflict.syncId,
          operation: conflict.syncId == null
              ? SyncOperation.create
              : SyncOperation.update,
          skipIfExists: true,
        );
      }
    });
  }

  Future<void> _deleteMessageChildren(Iterable<int> messageIds) async {
    final ids = messageIds.toList(growable: false);
    if (ids.isEmpty) return;
    await (_db.delete(
      _db.attachments,
    )..where((t) => t.messageId.isIn(ids))).go();
    await (_db.delete(_db.citations)..where((t) => t.messageId.isIn(ids))).go();
    await (_db.delete(
      _db.searchImages,
    )..where((t) => t.messageId.isIn(ids))).go();
  }

  Future<void> _discardConversationConflict(int conflictId) async {
    final conflict = await (_db.select(
      _db.conversations,
    )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
    if (conflict == null) {
      _conflictMissing('conversation');
    }

    await _beforeDiscardConversationTransaction?.call();
    await _db.transaction(() async {
      final currentConflict = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
      if (currentConflict == null ||
          currentConflict.localRevision != conflict.localRevision) {
        _resolutionChanged(
          entityType: 'conversation',
          conflictId: conflictId,
          guard: SyncConflictRevisionGuard.discardPrecondition,
          expectedRevision: conflict.localRevision,
          observedRevision: currentConflict?.localRevision,
        );
      }

      final messages = await (_db.select(
        _db.messages,
      )..where((t) => t.conversationId.equals(conflictId))).get();
      final toolData = await (_db.select(
        _db.toolData,
      )..where((t) => t.conversationId.equals(conflictId))).get();
      final agentMemories = await (_db.select(
        _db.agentMemories,
      )..where((t) => t.conversationId.equals(conflictId))).get();
      final agentRuns = await (_db.select(
        _db.agentRuns,
      )..where((t) => t.conversationId.equals(conflictId))).get();
      final queueManager = _queueManager;

      if (queueManager != null &&
          currentConflict.syncId != null &&
          currentConflict.syncId!.isNotEmpty) {
        final updated =
            await (_db.update(_db.conversations)
                  ..where((t) => t.id.equals(conflictId))
                  ..where(
                    (t) =>
                        t.localRevision.equals(currentConflict.localRevision),
                  ))
                .write(
                  ConversationsCompanion(
                    isDeleted: const Value(true),
                    pendingSync: const Value(true),
                    localRevision: Value(currentConflict.localRevision + 1),
                  ),
                );
        if (updated == 0) {
          final observed = await (_db.select(
            _db.conversations,
          )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
          _resolutionChanged(
            entityType: 'conversation',
            conflictId: conflictId,
            guard: SyncConflictRevisionGuard.discardTombstone,
            expectedRevision: currentConflict.localRevision,
            observedRevision: observed?.localRevision,
          );
        }

        for (final message in messages) {
          await queueManager.removeForEntity(
            entityType: 'message',
            entityId: message.id,
          );
        }
        for (final record in toolData) {
          await queueManager.removeForEntity(
            entityType: 'tool_data',
            entityId: record.id,
          );
        }
        for (final memory in agentMemories) {
          await queueManager.removeForEntity(
            entityType: 'agent_memory',
            entityId: memory.id,
          );
        }
        for (final run in agentRuns.where((run) => !run.pendingSync)) {
          await queueManager.removeForEntity(
            entityType: 'agent_run',
            entityId: run.id,
          );
        }
        await (_db.update(
          _db.messages,
        )..where((t) => t.conversationId.equals(conflictId))).write(
          const MessagesCompanion(
            isDeleted: Value(true),
            uiBlockState: Value(null),
            pendingSync: Value(false),
          ),
        );
        await (_db.update(
          _db.toolData,
        )..where((t) => t.conversationId.equals(conflictId))).write(
          const ToolDataCompanion(
            isDeleted: Value(true),
            pendingSync: Value(false),
          ),
        );
        await (_db.update(
          _db.agentMemories,
        )..where((t) => t.conversationId.equals(conflictId))).write(
          const AgentMemoriesCompanion(
            isDeleted: Value(true),
            pendingSync: Value(false),
          ),
        );
        await queueManager.enqueueConversation(
          conversationId: conflictId,
          syncId: currentConflict.syncId,
          operation: SyncOperation.delete,
        );
        return;
      }

      if (queueManager != null) {
        for (final message in messages) {
          await queueManager.removeForEntity(
            entityType: 'message',
            entityId: message.id,
          );
        }
        for (final record in toolData) {
          await queueManager.removeForEntity(
            entityType: 'tool_data',
            entityId: record.id,
          );
        }
        for (final memory in agentMemories) {
          await queueManager.removeForEntity(
            entityType: 'agent_memory',
            entityId: memory.id,
          );
        }
        for (final run in agentRuns.where((run) => !run.pendingSync)) {
          await queueManager.removeForEntity(
            entityType: 'agent_run',
            entityId: run.id,
          );
        }
        await queueManager.removeForEntity(
          entityType: 'conversation',
          entityId: conflictId,
        );
      }
      await _db.deleteConversationChildrenCascade(conflictId);
      await (_db.delete(
        _db.agentMemories,
      )..where((t) => t.conversationId.equals(conflictId))).go();
      final deleted =
          await (_db.delete(_db.conversations)
                ..where((t) => t.id.equals(conflictId))
                ..where(
                  (t) => t.localRevision.equals(currentConflict.localRevision),
                ))
              .go();
      if (deleted != 1) {
        final observed = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
        _resolutionChanged(
          entityType: 'conversation',
          conflictId: conflictId,
          guard: SyncConflictRevisionGuard.discardDelete,
          expectedRevision: currentConflict.localRevision,
          observedRevision: observed?.localRevision,
        );
      }
    });
  }

  Future<void> _discardMessageConflict(int conflictId) async {
    final conflict = await (_db.select(
      _db.messages,
    )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
    if (conflict == null) {
      _conflictMissing('message');
    }

    await _db.transaction(() async {
      final currentConflict = await (_db.select(
        _db.messages,
      )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
      if (currentConflict == null ||
          currentConflict.localRevision != conflict.localRevision) {
        _resolutionChanged(
          entityType: 'message',
          conflictId: conflictId,
          guard: SyncConflictRevisionGuard.discardPrecondition,
          expectedRevision: conflict.localRevision,
          observedRevision: currentConflict?.localRevision,
        );
      }
      final queueManager = _queueManager;
      if (queueManager != null &&
          currentConflict.syncId != null &&
          currentConflict.syncId!.isNotEmpty) {
        final updated =
            await (_db.update(_db.messages)
                  ..where((t) => t.id.equals(conflictId))
                  ..where(
                    (t) =>
                        t.localRevision.equals(currentConflict.localRevision),
                  ))
                .write(
                  MessagesCompanion(
                    isDeleted: const Value(true),
                    uiBlockState: const Value(null),
                    pendingSync: const Value(true),
                    localRevision: Value(currentConflict.localRevision + 1),
                  ),
                );
        if (updated == 0) {
          final observed = await (_db.select(
            _db.messages,
          )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
          _resolutionChanged(
            entityType: 'message',
            conflictId: conflictId,
            guard: SyncConflictRevisionGuard.discardTombstone,
            expectedRevision: currentConflict.localRevision,
            observedRevision: observed?.localRevision,
          );
        }

        await _deleteMessageChildren([conflictId]);
        await queueManager.enqueueMessage(
          messageId: conflictId,
          syncId: currentConflict.syncId,
          operation: SyncOperation.delete,
        );
        return;
      }

      if (queueManager != null) {
        await queueManager.removeForEntity(
          entityType: 'message',
          entityId: conflictId,
        );
      }
      // Retire owned bytes and detach retained runs in the same transaction
      // as the revision-guarded parent delete, so a refusal rolls back all debt.
      await _db.retireMessageAttachments([conflictId]);
      await (_db.delete(
        _db.citations,
      )..where((t) => t.messageId.equals(conflictId))).go();
      await (_db.delete(
        _db.searchImages,
      )..where((t) => t.messageId.equals(conflictId))).go();
      await (_db.update(_db.agentRuns)
            ..where((t) => t.assistantMessageId.equals(conflictId)))
          .write(const AgentRunsCompanion(assistantMessageId: Value(null)));
      final deleted =
          await (_db.delete(_db.messages)
                ..where((t) => t.id.equals(conflictId))
                ..where(
                  (t) => t.localRevision.equals(currentConflict.localRevision),
                ))
              .go();
      if (deleted != 1) {
        final observed = await (_db.select(
          _db.messages,
        )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
        _resolutionChanged(
          entityType: 'message',
          conflictId: conflictId,
          guard: SyncConflictRevisionGuard.discardDelete,
          expectedRevision: currentConflict.localRevision,
          observedRevision: observed?.localRevision,
        );
      }
    });
  }

  /// Resolve a conversation conflict
  Future<void> resolveConversationConflict(
    int conflictId,
    ConflictResolution resolution,
  ) async {
    var outcomeFields = <String, LogValue>{};
    try {
      switch (resolution) {
        case ConflictResolution.keepLocal:
          outcomeFields = (await _keepLocalConversationConflict(
            conflictId,
          )).logFields;
          break;
        case ConflictResolution.keepRemote:
          await _discardConversationConflict(conflictId);
          break;
        case ConflictResolution.keepBoth:
        case ConflictResolution.merge:
          await _promoteConversationConflict(conflictId, keepBoth: true);
          break;
      }

      AppLogger.instance.event(
        LogEvents.syncConflictResolveOk,
        fields: {
          'entity': LogValue.token('conversation'),
          'conflictRef': LogValue.ref(LogRef.rowId(conflictId)),
          'resolution': LogValue.name(resolution),
          ...outcomeFields,
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncConflictResolveFailed,
        fields: {
          'entity': LogValue.token('conversation'),
          'conflictRef': LogValue.ref(LogRef.rowId(conflictId)),
          'resolution': LogValue.name(resolution),
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.syncPreparationStateInvalid,
          ),
          ..._resolutionFailureFields(e),
        },
        error: e,
      );
      rethrow;
    }
  }

  /// Resolve a message conflict
  Future<void> resolveMessageConflict(
    int conflictId,
    ConflictResolution resolution,
  ) async {
    var outcomeFields = <String, LogValue>{};
    try {
      switch (resolution) {
        case ConflictResolution.keepLocal:
          outcomeFields = (await _keepLocalMessageConflict(
            conflictId,
          )).logFields;
          break;
        case ConflictResolution.keepRemote:
          await _discardMessageConflict(conflictId);
          break;
        case ConflictResolution.keepBoth:
        case ConflictResolution.merge:
          await _promoteMessageConflict(conflictId, keepBoth: true);
          break;
      }

      AppLogger.instance.event(
        LogEvents.syncConflictResolveOk,
        fields: {
          'entity': LogValue.token('message'),
          'conflictRef': LogValue.ref(LogRef.rowId(conflictId)),
          'resolution': LogValue.name(resolution),
          ...outcomeFields,
        },
      );
    } catch (e) {
      AppLogger.instance.event(
        LogEvents.syncConflictResolveFailed,
        fields: {
          'entity': LogValue.token('message'),
          'conflictRef': LogValue.ref(LogRef.rowId(conflictId)),
          'resolution': LogValue.name(resolution),
          ...failureReasonFields(
            e,
            fallbackCode: AppErrorCode.syncPreparationStateInvalid,
          ),
          ..._resolutionFailureFields(e),
        },
        error: e,
      );
      rethrow;
    }
  }

  Map<String, LogValue> _resolutionFailureFields(Object error) {
    if (error case final SyncConflictChangedException changed) {
      return {
        'guard': LogValue.name(changed.guard),
        'expectedRevision': LogValue.number(changed.expectedRevision),
        'observedRevision': LogValue.number(changed.observedRevision ?? -1),
        'observedPresent': LogValue.flag(changed.observedRevision != null),
      };
    }
    return {'guard': LogValue.token('resolution_operation')};
  }

  /// Resolve all conflicts with a single strategy
  Future<ConflictResolutionBatchResult> resolveAllConflicts(
    ConflictResolution resolution,
  ) async {
    int resolved = 0;
    int failed = 0;

    final conflicts = await getAllConflicts();
    for (final conflict in conflicts) {
      var resolutionAttempted = false;
      try {
        final stillPresent = await _conflictStillPresent(conflict);
        if (!stillPresent) {
          resolved++;
          continue;
        }

        resolutionAttempted = true;
        if (conflict.entityType == 'conversation') {
          await resolveConversationConflict(conflict.id, resolution);
        } else {
          await resolveMessageConflict(conflict.id, resolution);
        }
        resolved++;
      } catch (error, stackTrace) {
        if (!resolutionAttempted) {
          AppLogger.instance.event(
            LogEvents.syncConflictResolveFailed,
            fields: {
              'entity': LogValue.token(conflict.entityType),
              'conflictRef': LogValue.ref(LogRef.rowId(conflict.id)),
              'resolution': LogValue.name(resolution),
              'guard': LogValue.token('batch_presence_check'),
            },
            error: error,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
        }
        try {
          if (!await _conflictStillPresent(conflict)) {
            resolved++;
            continue;
          }
        } catch (reloadError, stackTrace) {
          AppLogger.instance.event(
            LogEvents.syncConflictLoadFailed,
            fields: {
              'entity': LogValue.token(conflict.entityType),
              'conflictRef': LogValue.ref(LogRef.rowId(conflict.id)),
              'step': LogValue.token('batch_failure_recheck'),
            },
            error: reloadError,
            stackTrace: stackTrace,
            localErrorDetail: true,
          );
        }
        failed++;
      }
    }

    return ConflictResolutionBatchResult(resolved: resolved, failed: failed);
  }

  Future<bool> _conflictStillPresent(SyncConflict conflict) async {
    if (conflict.entityType == 'conversation') {
      final row = await (_db.select(
        _db.conversations,
      )..where((t) => t.id.equals(conflict.id))).getSingleOrNull();
      return row != null && !row.isDeleted && _isConversationConflict(row);
    }
    final row = await (_db.select(
      _db.messages,
    )..where((t) => t.id.equals(conflict.id))).getSingleOrNull();
    return row != null && !row.isDeleted && _isMessageConflict(row);
  }

  /// Delete all local conflict copies and keep the authoritative remote rows.
  Future<ConflictResolutionBatchResult> discardAllConflicts() async {
    return resolveAllConflicts(ConflictResolution.keepRemote);
  }

  Future<_KeepLocalOutcome> _keepLocalConversationConflict(int conflictId) =>
      _db.transaction(() async {
        final conflict = await (_db.select(
          _db.conversations,
        )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
        if (conflict == null) {
          _conflictMissing('conversation');
        }
        final origin = conflictOriginFromMetadata(conflict.agentSettings);
        if (origin == null) {
          await _promoteConversationConflict(conflictId, keepBoth: false);
          return const _KeepLocalOutcome(
            lookup: _ConflictSourceLookup.markerAbsent,
            sourceDiscarded: false,
            sourceLocalId: null,
            sourceSyncId: null,
          );
        }
        final (source: source, lookup: lookup) =
            await _findConversationConflictSource(conflictId, origin);
        if (source != null) {
          await _discardConversationConflict(source.id);
        }

        await _promoteConversationConflict(conflictId, keepBoth: false);
        return _KeepLocalOutcome(
          lookup: lookup,
          sourceDiscarded: source != null,
          sourceLocalId: origin.sourceLocalId,
          sourceSyncId: origin.sourceSyncId,
        );
      });

  Future<_KeepLocalOutcome> _keepLocalMessageConflict(int conflictId) =>
      _db.transaction(() async {
        final conflict = await (_db.select(
          _db.messages,
        )..where((t) => t.id.equals(conflictId))).getSingleOrNull();
        if (conflict == null) {
          _conflictMissing('message');
        }
        final origin = conflictOriginFromMetadata(conflict.requestMetadata);
        if (origin == null) {
          await _promoteMessageConflict(conflictId, keepBoth: false);
          return const _KeepLocalOutcome(
            lookup: _ConflictSourceLookup.markerAbsent,
            sourceDiscarded: false,
            sourceLocalId: null,
            sourceSyncId: null,
          );
        }
        final (source: source, lookup: lookup) =
            await _findMessageConflictSource(conflictId, origin);
        if (source != null) {
          await _discardMessageConflict(source.id);
        }

        await _promoteMessageConflict(conflictId, keepBoth: false);
        return _KeepLocalOutcome(
          lookup: lookup,
          sourceDiscarded: source != null,
          sourceLocalId: origin.sourceLocalId,
          sourceSyncId: origin.sourceSyncId,
        );
      });

  Future<({Conversation? source, _ConflictSourceLookup lookup})>
  _findConversationConflictSource(
    int conflictId,
    SyncConflictOrigin origin,
  ) async {
    final sourceSyncId = origin.sourceSyncId;
    if (sourceSyncId != null) {
      final matching = await (_db.select(
        _db.conversations,
      )..where((t) => t.syncId.equals(sourceSyncId))).get();
      final candidates = matching
          .where((row) => row.id != conflictId && !_isConversationConflict(row))
          .toList(growable: false);
      if (candidates.length == 1) {
        return (
          source: candidates.single,
          lookup: _ConflictSourceLookup.syncId,
        );
      }
    }

    final local = await (_db.select(
      _db.conversations,
    )..where((t) => t.id.equals(origin.sourceLocalId))).getSingleOrNull();
    if (local != null &&
        local.id != conflictId &&
        (sourceSyncId == null || local.syncId == sourceSyncId)) {
      return (source: local, lookup: _ConflictSourceLookup.localId);
    }
    return (source: null, lookup: _ConflictSourceLookup.unresolved);
  }

  Future<({Message? source, _ConflictSourceLookup lookup})>
  _findMessageConflictSource(int conflictId, SyncConflictOrigin origin) async {
    final sourceSyncId = origin.sourceSyncId;
    if (sourceSyncId != null) {
      final matching = await (_db.select(
        _db.messages,
      )..where((t) => t.syncId.equals(sourceSyncId))).get();
      final candidates = matching
          .where((row) => row.id != conflictId && !_isMessageConflict(row))
          .toList(growable: false);
      if (candidates.length == 1) {
        return (
          source: candidates.single,
          lookup: _ConflictSourceLookup.syncId,
        );
      }
    }

    final local = await (_db.select(
      _db.messages,
    )..where((t) => t.id.equals(origin.sourceLocalId))).getSingleOrNull();
    if (local != null &&
        local.id != conflictId &&
        (sourceSyncId == null || local.syncId == sourceSyncId)) {
      return (source: local, lookup: _ConflictSourceLookup.localId);
    }
    return (source: null, lookup: _ConflictSourceLookup.unresolved);
  }
}
