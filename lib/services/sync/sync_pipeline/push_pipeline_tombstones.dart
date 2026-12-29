// SPDX-License-Identifier: MIT
part of 'push_pipeline.dart';

/// Local tombstone purges: hard-delete a local row only after the server has acknowledged its delete.
///
/// Split out of the main pipeline file the same way
/// push_pipeline_agent_runs.dart and pull_pipeline_local_apply.dart are: this
/// is a pure move, and the members stay private to the library.
extension PushPipelineTombstones on PushPipeline {
  // ============================================================
  // Post-push purges (hard-delete local rows after server confirms)
  // ============================================================

  Future<void> _purgeDeletedToolData(int id) async {
    AppLogger.instance.event(
      LogEvents.syncTombstonePurgeTrace,
      fields: {
        'entityType': LogValue.token('tool_data'),
        'rowRef': LogValue.ref(LogRef.rowId(id)),
      },
    );
    await (_db.delete(_db.toolData)
          ..where((t) => t.id.equals(id))
          ..where((t) => t.isDeleted.equals(true))
          ..where((t) => t.pendingSync.equals(false)))
        .go();
  }

  Future<void> _purgeDeletedAgentMemory(int id) async {
    AppLogger.instance.event(
      LogEvents.syncTombstonePurgeTrace,
      fields: {
        'entityType': LogValue.token('agent_memory'),
        'rowRef': LogValue.ref(LogRef.rowId(id)),
      },
    );
    await (_db.delete(_db.agentMemories)
          ..where((t) => t.id.equals(id))
          ..where((t) => t.isDeleted.equals(true))
          ..where((t) => t.pendingSync.equals(false)))
        .go();
  }

  Future<void> _purgeDeletedConversation(int id) {
    return _db.transaction(() async {
      final tombstone =
          await (_db.select(_db.conversations)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.isDeleted.equals(true))
                ..where((t) => t.pendingSync.equals(false)))
              .getSingleOrNull();
      if (tombstone == null) return;

      AppLogger.instance.event(
        LogEvents.syncTombstonePurgeTrace,
        fields: {
          'entityType': LogValue.token('conversation'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
        },
      );
      await _db.deleteConversationChildrenCascade(id);
      await (_db.delete(
        _db.agentMemories,
      )..where((t) => t.conversationId.equals(id))).go();
      await (_db.delete(_db.conversations)..where((t) => t.id.equals(id))).go();
      AppLogger.instance.event(
        LogEvents.syncTombstonePurgeOk,
        fields: {
          'entityType': LogValue.token('conversation'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
        },
      );
      // A held delete may have deferred its deleted folder's purge.
      if (tombstone.folderId case final folderId?) {
        await _purgeDeletedFolder(folderId);
      }
    });
  }

  Future<void> _purgeDeletedMessage(int id) {
    return _db.transaction(() async {
      final tombstone =
          await (_db.select(_db.messages)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.isDeleted.equals(true))
                ..where((t) => t.pendingSync.equals(false)))
              .getSingleOrNull();
      if (tombstone == null) return;

      AppLogger.instance.event(
        LogEvents.syncTombstonePurgeTrace,
        fields: {
          'entityType': LogValue.token('message'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
        },
      );
      await _db.deleteMessageCascade(id);
      AppLogger.instance.event(
        LogEvents.syncTombstonePurgeOk,
        fields: {
          'entityType': LogValue.token('message'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
        },
      );
    });
  }

  Future<void> _purgeDeletedFolder(int id) {
    return _db.transaction(() async {
      final tombstone =
          await (_db.select(_db.folders)
                ..where((t) => t.id.equals(id))
                ..where((t) => t.isDeleted.equals(true))
                ..where((t) => t.pendingSync.equals(false)))
              .getSingleOrNull();
      if (tombstone == null) return;
      // Pull matches a held delete's server copy by this folder's sync id.
      // Binding or retiring the held delete purges the folder later.
      final held =
          await (_db.select(_db.conversations)
                ..where((t) => t.folderId.equals(id))
                ..where((t) => t.id.isInQuery(heldConversationDeleteIds(_db)))
                ..limit(1))
              .getSingleOrNull();
      if (held != null) {
        AppLogger.instance.event(
          LogEvents.syncTombstonePurgeTrace,
          fields: {
            'entityType': LogValue.token('folder'),
            'rowRef': LogValue.ref(LogRef.rowId(id)),
            'step': LogValue.token('deferred_held_delete'),
          },
        );
        return;
      }

      AppLogger.instance.event(
        LogEvents.syncTombstonePurgeTrace,
        fields: {
          'entityType': LogValue.token('folder'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
        },
      );
      await (_db.update(_db.conversations)..where((t) => t.folderId.equals(id)))
          .write(const ConversationsCompanion(folderId: Value(null)));
      await (_db.delete(_db.folders)..where((t) => t.id.equals(id))).go();
      AppLogger.instance.event(
        LogEvents.syncTombstonePurgeOk,
        fields: {
          'entityType': LogValue.token('folder'),
          'rowRef': LogValue.ref(LogRef.rowId(id)),
        },
      );
    });
  }
}
