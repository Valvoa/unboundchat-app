// SPDX-License-Identifier: MIT
part of 'agent_memory_repository.dart';

/// Deleting the legacy memories the runtime v2 storage migration archived.
///
/// A part of the repository library, so it reuses the database handle and
/// [AgentMemoryRepository.softDeleteMemory] while keeping the repository file
/// under the large-file ratchet.
extension AgentMemoryArchiveDeletion on AgentMemoryRepository {
  /// Legacy memories the runtime v2 storage migration archived, oldest first.
  Future<List<AgentMemory>> listArchivedLegacyMemories() =>
      (_db.select(_db.agentMemories)
            ..where(_archivedLegacy)
            ..orderBy([
              (t) => OrderingTerm.asc(t.createdAt),
              (t) => OrderingTerm.asc(t.id),
            ]))
          .get();

  /// Permanently deletes archived legacy memories: all of them, or only those
  /// of [uuids] that are still archived. Returns how many were deleted.
  ///
  /// Each row goes through [softDeleteMemory], so a synced row leaves the
  /// same tombstone a delete on the retired Memories screen did, and sync
  /// removes it from the server and other devices. Its text is blanked
  /// first: the tombstone is what sync uploads and what this device keeps
  /// until the server acknowledges it, and neither should still hold what
  /// the user deleted. The chat note a memory was copied from goes with it.
  /// The runtime v2 MEMORY and USER entries share this table and are never
  /// archived, so they are never touched.
  Future<int> deleteArchivedLegacyMemories({
    Set<String>? uuids,
    String actor = 'user',
  }) {
    if (uuids != null && uuids.isEmpty) return Future.value(0);
    return _db.transaction(() async {
      final query = _db.select(_db.agentMemories)..where(_archivedLegacy);
      if (uuids != null) query.where((t) => t.memoryUuid.isIn(uuids));
      final rows = await query.get();
      for (final row in rows) {
        await _deleteOriginalNotes(row.id);
        await (_db.update(
          _db.agentMemories,
        )..where((t) => t.id.equals(row.id))).write(
          const AgentMemoriesCompanion(
            title: Value(''),
            summary: Value(''),
            detailsJson: Value(null),
            sourceLabel: Value(null),
            provenanceJson: Value(null),
            confidenceReason: Value(null),
          ),
        );
        if (!await softDeleteMemory(row.memoryUuid, actor: actor)) {
          throw StateError('Archived agent memory vanished during deletion');
        }
      }
      return rows.length;
    });
  }

  /// Deletes the notes the memory [memoryId] was copied from. The v33
  /// migration copied each `tool_data` note into this table and kept the
  /// original, which no screen shows.
  ///
  /// The copy's uuid names the note's sync id. Guest import and a sync reset
  /// clear that id, so a note of the same chat, time and content matches too.
  /// A note that a kept memory names, or may own among equal notes, stays.
  /// A local row id never does: another device may have written it.
  Future<void> _deleteOriginalNotes(int memoryId) async {
    final notes = await _db
        .customSelect(
          """
      WITH named AS (SELECT 'td_' || sync_id FROM tool_data WHERE sync_id <> '')
      SELECT td.*
      FROM agent_memories am
      JOIN tool_data td ON td.is_deleted = 0 AND (
        (td.sync_id <> '' AND am.memory_uuid = 'td_' || td.sync_id)
        OR (
          td.conversation_id = am.conversation_id
          AND td.created_at = am.created_at
          AND am.memory_uuid NOT IN named
          AND ifnull('td_' || nullif(td.sync_id, ''), '') NOT IN
            (SELECT memory_uuid FROM agent_memories WHERE is_deleted = 0)
          AND CASE WHEN json_valid(td.data) AND json_valid(am.details_json)
            THEN td.category = json_extract(am.details_json, '\$.category')
              AND json(td.data) = json_extract(am.details_json, '\$.data')
              AND CASE WHEN json_valid(td.tags) THEN json(td.tags) END
                IS json_extract(am.details_json, '\$.tags')
            ELSE 0 END
        )
      )
      WHERE am.id = ?1 AND substr(am.memory_uuid, 1, 3) = 'td_'
      ORDER BY td.id LIMIT -1 OFFSET (
        SELECT count(*) FROM agent_memories am JOIN agent_memories o
          USING (conversation_id, created_at, details_json, is_deleted)
        WHERE am.id = ?1 AND o.id <> am.id AND o.memory_uuid LIKE 'td~_%' ESCAPE '~'
          AND am.memory_uuid NOT IN named AND o.memory_uuid NOT IN named)
      """,
          variables: [Variable.withInt(memoryId)],
          readsFrom: {_db.agentMemories, _db.toolData},
        )
        .asyncMap(_db.toolData.mapFromRow)
        .get();
    final queue = _syncQueueManager;
    for (final note in notes) {
      final plan = queue == null
          ? (hardDelete: (note.syncId ?? '').isEmpty, syncId: note.syncId)
          : await queue.prepareDeleteForEntity(
              entityType: 'tool_data',
              entityId: note.id,
              localSyncId: note.syncId,
            );
      if (plan.hardDelete) {
        await _db.delete(_db.toolData).delete(note);
        continue;
      }
      // Blank, because the tombstone is what sync uploads.
      await (_db.update(
        _db.toolData,
      )..where((t) => t.id.equals(note.id))).write(
        ToolDataCompanion(
          category: const Value(''),
          data: const Value('{}'),
          tags: const Value(null),
          syncId: Value(plan.syncId),
          isDeleted: const Value(true),
          pendingSync: const Value(true),
          localRevision: Value(note.localRevision + 1),
        ),
      );
      await queue?.enqueueToolData(
        toolDataId: note.id,
        syncId: plan.syncId,
        operation: SyncOperation.delete,
      );
    }
  }

  static Expression<bool> _archivedLegacy($AgentMemoriesTable t) =>
      t.isDeleted.equals(false) &
      t.status.equalsValue(AgentMemoryStatus.archived) &
      t.type.isNotInValues(const [
        AgentMemoryType.memory,
        AgentMemoryType.user,
      ]);
}
