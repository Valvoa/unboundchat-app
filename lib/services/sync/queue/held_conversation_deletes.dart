// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/conversation_child_cleanup.dart';
import '../../../core/database/database.dart';
import '../../../core/database/tables.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';

/// A conversation delete held until pull recovers the remote id that an older
/// client may have committed without recording it locally.
///
/// Pull binds the held tombstone only to a server copy with the same payload,
/// so local writers that would change that payload skip held conversations.
Expression<bool> isHeldConversationDelete($SyncQueueTable queue) =>
    queue.entityType.equals('conversation') &
    queue.operation.equals(SyncOperation.delete.name) &
    queue.hasAttemptedWrite.equals(true) &
    queue.syncId.isNull();

/// [isHeldConversationDelete] for a queue row already read.
bool isHeldDeleteRow(SyncQueueData row) =>
    row.entityType == 'conversation' &&
    row.operation == SyncOperation.delete &&
    row.hasAttemptedWrite &&
    row.syncId == null;

/// Local ids of the conversations that carry a held delete.
JoinedSelectStatement<$SyncQueueTable, SyncQueueData> heldConversationDeleteIds(
  AppDatabase db,
) => db.selectOnly(db.syncQueue)
  ..addColumns([db.syncQueue.entityId])
  ..where(isHeldConversationDelete(db.syncQueue));

/// How a held conversation delete ended.
enum HeldDeleteOutcome {
  /// Pull bound the server copy's id; push then deletes that copy.
  bound('bound'),

  /// A complete recovery pull found no server copy, so none exists.
  retiredNoMatch('retired_no_match');

  const HeldDeleteOutcome(this.token);

  /// Content-free value of the logged `outcome` field.
  final String token;
}

/// Records how [count] held deletes ended. No entity id or text is logged.
void logHeldDeleteOutcome(HeldDeleteOutcome outcome, int count) {
  AppLogger.instance.event(
    LogEvents.syncQueueMaintenanceObserved,
    fields: {
      'action': LogValue.token('held_delete'),
      'outcome': LogValue.token(outcome.token),
      'count': LogValue.count(count),
    },
  );
}

/// Reads and ends held conversation deletes.
class HeldConversationDeletes {
  /// Works on [_db], the same database as the sync queue.
  HeldConversationDeletes(this._db);

  final AppDatabase _db;

  /// Queue ids of every held delete, for a recovery pull to snapshot before
  /// it starts.
  Future<Set<int>> queueIds() async {
    final rows = await (_db.select(
      _db.syncQueue,
    )..where(isHeldConversationDelete)).get();
    return {for (final row in rows) row.id};
  }

  /// The persona that pull compares with a server copy of [local].
  ///
  /// Push sends a tombstoned persona as no link, but a held delete's copy was
  /// pushed before its persona could be deleted.
  Future<SystemPrompt?> matchedPersona(Conversation local) async {
    final personaId = local.systemPromptId;
    if (personaId == null) return null;
    final held = local.isDeleted && local.syncId == null && await _holds(local);
    return (_db.select(_db.systemPrompts)
          ..where((t) => t.id.equals(personaId))
          ..where((t) => t.isDeleted.equals(false) | Constant(held)))
        .getSingleOrNull();
  }

  Future<bool> _holds(Conversation local) async {
    final held =
        await (_db.select(_db.syncQueue)
              ..where(isHeldConversationDelete)
              ..where((t) => t.entityId.equals(local.id))
              ..limit(1))
            .getSingleOrNull();
    return held != null;
  }

  /// Ends the held deletes in [queueIds] that a complete recovery pull found
  /// no server copy for.
  ///
  /// A copy that pull bound is no longer held and stays queued for push. Each
  /// retirement removes the queue row and the local tombstone, so no title is
  /// left on disk, and purges a deleted folder whose purge the tombstone held.
  Future<int> retire(
    Set<int> queueIds, {
    required void Function() requireOwner,
  }) async {
    if (queueIds.isEmpty) return 0;
    final retired = await _db.transaction(() async {
      final held =
          await (_db.select(_db.syncQueue)
                ..where((t) => t.id.isIn(queueIds))
                ..where(isHeldConversationDelete))
              .get();
      for (final item in held) {
        requireOwner();
        await (_db.delete(
          _db.syncQueue,
        )..where((t) => t.id.equals(item.id))).go();
        final tombstone =
            await (_db.select(_db.conversations)
                  ..where((t) => t.id.equals(item.entityId))
                  ..where((t) => t.isDeleted.equals(true)))
                .getSingleOrNull();
        if (tombstone == null) continue;
        await _db.deleteConversationChildrenCascade(tombstone.id);
        await (_db.delete(
          _db.agentMemories,
        )..where((t) => t.conversationId.equals(tombstone.id))).go();
        await (_db.delete(
          _db.conversations,
        )..where((t) => t.id.equals(tombstone.id))).go();
        if (tombstone.folderId case final folderId?) {
          await _purgeReleasedFolder(folderId);
        }
      }
      return held.length;
    });
    if (retired > 0) {
      logHeldDeleteOutcome(HeldDeleteOutcome.retiredNoMatch, retired);
    }
    return retired;
  }

  // Mirrors the push pipeline's folder purge, which skipped this folder while
  // a held tombstone still named it.
  Future<void> _purgeReleasedFolder(int folderId) async {
    final purgeable =
        await (_db.select(_db.folders)
              ..where((t) => t.id.equals(folderId))
              ..where((t) => t.isDeleted.equals(true))
              ..where((t) => t.pendingSync.equals(false)))
            .getSingleOrNull();
    if (purgeable == null) return;
    final stillHeld =
        await (_db.select(_db.conversations)
              ..where((t) => t.folderId.equals(folderId))
              ..where((t) => t.id.isInQuery(heldConversationDeleteIds(_db)))
              ..limit(1))
            .getSingleOrNull();
    if (stillHeld != null) return;
    await (_db.update(_db.conversations)
          ..where((t) => t.folderId.equals(folderId)))
        .write(const ConversationsCompanion(folderId: Value(null)));
    await (_db.delete(_db.folders)..where((t) => t.id.equals(folderId))).go();
  }
}

/// Whether a change that was never tried waits in the queue. One that failed
/// waits for its retry time instead.
Future<bool> hasUntriedChanges(AppDatabase db) async {
  final untried = db.select(db.syncQueue)
    ..where((t) => t.lastAttempt.isNull() & isHeldConversationDelete(t).not())
    ..limit(1);
  return await untried.getSingleOrNull() != null;
}
