// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';
import 'package:uuid/uuid.dart';

import '../../../services/logging/app_logger.dart';
import '../../../services/logging/log_events.dart';
import '../../../services/logging/log_fields.dart';
import '../database.dart';
import '../system_prompt_sync_identity.dart';
import '../tables.dart';

extension DatabaseBackfills on AppDatabase {
  Future<void> backfillAgenticConversations() async {
    if (!await tableExists('conversations')) return;

    if (await tableExists('agent_runs')) {
      await customStatement('''
        UPDATE conversations
        SET is_agentic = 1
        WHERE is_deleted = 0
          AND EXISTS (
            SELECT 1
            FROM agent_runs ar
            WHERE ar.conversation_id = conversations.id
              AND ar.is_deleted = 0
          )
      ''');
    }

    if (await tableExists('messages')) {
      await customStatement('''
        UPDATE conversations
        SET is_agentic = 1
        WHERE is_deleted = 0
          AND EXISTS (
            SELECT 1
            FROM messages m
            WHERE m.conversation_id = conversations.id
              AND m.is_deleted = 0
              AND m.request_metadata IS NOT NULL
              AND (
                m.request_metadata LIKE '%"agentModeVersion"%'
                OR m.request_metadata LIKE '%"agentRunType":"agent_orchestrator"%'
              )
          )
      ''');
    }
  }

  // Version the key so a future change to the repair can run once again.
  static const _agentRunSyncBackfillStashKey = 'repair.agent_run_sync_state.v1';

  /// Assigns stable built-in identities and queues legacy custom personas.
  Future<void> backfillSystemPromptSyncIds() async {
    if (!await tableExists('system_prompts') ||
        !await columnExists('system_prompts', 'sync_id')) {
      return;
    }
    await transaction(() async {
      final rows = await customSelect(
        'SELECT id, built_in_key, sync_id FROM system_prompts ORDER BY id',
      ).get();
      final canonical = <int, String>{};
      final keys = <String>{};
      for (final row in rows) {
        final key = row.readNullable<String>('built_in_key');
        if (key != null && key.isNotEmpty && keys.add(key)) {
          canonical[row.read<int>('id')] = builtInSystemPromptSyncId(key);
        }
      }
      // Reserve every existing and derived ID before minting replacements.
      final reserved = {
        ...canonical.values,
        ...rows.map((row) => row.readNullable<String>('sync_id')),
      };
      final claimed = canonical.values.toSet();
      final changes = <({int id, String syncId, int pendingSync})>[];
      const uuid = Uuid();
      for (final row in rows) {
        final id = row.read<int>('id');
        final previous = row.readNullable<String>('sync_id');
        var syncId = canonical[id];
        if (syncId == null) {
          if (previous != null &&
              previous.isNotEmpty &&
              claimed.add(previous)) {
            continue;
          }
          do {
            syncId = uuid.v4();
          } while (!reserved.add(syncId));
          claimed.add(syncId);
        }
        if (syncId != previous) {
          changes.add((
            id: id,
            syncId: syncId,
            pendingSync: canonical.containsKey(id) ? 0 : 1,
          ));
        }
      }
      // Clear all displaced IDs first: a replay may already have the unique
      // index, with a derived ID held by the wrong row.
      for (final change in changes) {
        await customStatement(
          'UPDATE system_prompts SET sync_id = NULL WHERE id = ?',
          [change.id],
        );
      }
      for (final change in changes) {
        await customStatement(
          'UPDATE system_prompts SET sync_id = ?, pending_sync = ? WHERE id = ?',
          [change.syncId, change.pendingSync, change.id],
        );
      }
    });
  }

  /// Repairs legacy agent-run sync identities and message links.
  ///
  /// This intentionally sets only `pending_sync`; the end-of-cycle sync audit
  /// creates any missing queue rows on the next sync cycle.
  Future<void> backfillAgentRunSyncState() async {
    if (!await tableExists('agent_runs') || !await tableExists('messages')) {
      return;
    }
    // Pinned old-schema databases (migration tests, interrupted upgrades) can
    // have agent_runs/messages without the sync columns this repair touches.
    if (!await columnExists('agent_runs', 'sync_id') ||
        !await columnExists('agent_runs', 'pending_sync') ||
        !await columnExists('messages', 'request_metadata') ||
        !await columnExists('messages', 'pending_sync')) {
      return;
    }

    final hasStash = await tableExists('legacy_migration_stash');
    if (hasStash) {
      final marker = await customSelect(
        'SELECT 1 FROM legacy_migration_stash WHERE stash_key = ? LIMIT 1',
        variables: [Variable.withString(_agentRunSyncBackfillStashKey)],
      ).getSingleOrNull();
      if (marker != null) return;
    }

    final counts = await transaction(() async {
      final missingSyncIdRows = await customSelect(
        'SELECT id FROM agent_runs WHERE sync_id IS NULL',
      ).get();
      var syncIds = 0;
      const uuid = Uuid();
      for (final row in missingSyncIdRows) {
        syncIds += await customUpdate(
          'UPDATE agent_runs SET sync_id = ? '
          'WHERE id = ? AND sync_id IS NULL',
          variables: [
            Variable.withString(uuid.v4()),
            Variable.withInt(row.read<int>('id')),
          ],
          updates: {agentRuns},
        );
      }

      final flagged = await customUpdate(
        '''
        UPDATE agent_runs
        SET pending_sync = 1, local_revision = local_revision + 1
        WHERE status IN ('completed', 'failed', 'cancelled')
          AND is_deleted = 0
          AND pending_sync = 0
          AND local_revision = 0
          AND sync_id IS NOT NULL
        ''',
        updates: {agentRuns},
      );

      final relinked = await customUpdate(
        '''
        UPDATE messages
        SET request_metadata = json_set(
              CASE
                WHEN request_metadata IS NULL
                  OR NOT json_valid(request_metadata)
                THEN '{}'
                ELSE request_metadata
              END,
              '\$.agentRunSyncId',
              (
                SELECT ar.sync_id
                FROM agent_runs ar
                WHERE ar.assistant_message_id = messages.id
                  AND ar.is_deleted = 0
                ORDER BY ar.id DESC
                LIMIT 1
              )
            ),
            pending_sync = 1,
            local_revision = local_revision + 1
        WHERE role = 'assistant'
          AND is_deleted = 0
          AND (
            request_metadata IS NULL
            OR NOT json_valid(request_metadata)
            OR json_extract(request_metadata, '\$.agentRunSyncId') IS NULL
          )
          AND EXISTS (
            SELECT 1
            FROM agent_runs ar
            WHERE ar.assistant_message_id = messages.id
              AND ar.is_deleted = 0
              AND ar.sync_id IS NOT NULL
          )
        ''',
        updates: {messages},
      );
      if (hasStash) {
        await customStatement(
          'INSERT OR REPLACE INTO legacy_migration_stash '
          '(stash_key, stash_value) VALUES (?, ?)',
          [_agentRunSyncBackfillStashKey, '1'],
        );
      }
      return (syncIds: syncIds, flagged: flagged, relinked: relinked);
    });

    AppLogger.instance.event(
      LogEvents.storageAgentRunBackfillOk,
      fields: {
        'syncIdCount': LogValue.count(counts.syncIds),
        'flaggedCount': LogValue.count(counts.flagged),
        'relinkedCount': LogValue.count(counts.relinked),
      },
    );
  }

  Future<void> backfillAgentArtifactRevisions() async {
    if (!await tableExists('agent_workspace_files') ||
        !await tableExists('agent_artifact_revisions')) {
      return;
    }
    await customStatement('''
      INSERT OR IGNORE INTO agent_artifact_revisions (
        workspace_file_id,
        run_id,
        revision_number,
        file_path,
        file_size,
        content_hash,
        mime_type,
        metadata,
        created_at,
        created_by
      )
      SELECT
        awf.id,
        awf.run_id,
        1,
        awf.file_path,
        awf.file_size,
        NULL,
        awf.mime_type,
        awf.metadata,
        awf.created_at,
        'agent'
      FROM agent_workspace_files awf
      WHERE awf.kind = 'artifact'
        AND NOT EXISTS (
          SELECT 1
          FROM agent_artifact_revisions aar
          WHERE aar.workspace_file_id = awf.id
            AND aar.revision_number = 1
        )
    ''');
  }

  /// One-time backfill of the retired ToolData "persistent memory" store into
  /// the unified [AgentMemories] table (v33). Each ToolData row becomes an
  /// [AgentMemoryType.record] (or [AgentMemoryType.task] when its category is
  /// "task"), conversation-scoped, imported source, excluded from auto
  /// hydration (queryable, matching ToolData's original pull model) and marked
  /// `pendingSync` so the next sync uploads it to `sync_agent_memories`.
  ///
  /// Non-destructive: the original ToolData rows are left in place as a safety
  /// net. Idempotent: the target `memory_uuid` is derived from the source row
  /// (`td_<sync_id | local_id>`) and a `NOT EXISTS` guard skips already-migrated
  /// rows, so a partial/re-run never duplicates. Malformed (non-JSON) ToolData
  /// rows are skipped rather than aborting the whole migration.
  Future<void> migrateToolDataToAgentMemories() async {
    if (!await tableExists('tool_data')) return;
    if (!await tableExists('agent_memories')) return;
    await customStatement('''
      INSERT INTO agent_memories (
        memory_uuid, type, title, summary, details_json, scope,
        conversation_id, source_kind, source_label, provenance_json,
        include_in_hydration, status, created_at, updated_at,
        created_by, updated_by, is_deleted, local_revision, pending_sync
      )
      SELECT
        'td_' || COALESCE(td.sync_id, 'local_' || td.id),
        CASE WHEN td.category = 'task' THEN 'task' ELSE 'record' END,
        substr(COALESCE(td.category, 'record'), 1, 160),
        substr(td.data, 1, 2000),
        json_object(
          'category', td.category,
          'source', 'tool_data',
          'data', json(td.data),
          'tags', CASE WHEN td.tags IS NOT NULL AND json_valid(td.tags)
                       THEN json(td.tags) ELSE NULL END
        ),
        'conversation',
        td.conversation_id,
        'import',
        substr(COALESCE(td.category, 'record'), 1, 120),
        json_object(
          'migrated_from', 'tool_data',
          'tool_data_id', td.id,
          'tool_data_sync_id', td.sync_id
        ),
        0,
        'active',
        td.created_at,
        td.updated_at,
        'import',
        'import',
        0,
        0,
        1
      FROM tool_data td
      WHERE COALESCE(td.is_deleted, 0) = 0
        AND td.data IS NOT NULL
        AND json_valid(td.data)
        AND NOT EXISTS (
          SELECT 1 FROM agent_memories am
          WHERE am.memory_uuid = 'td_' || COALESCE(td.sync_id, 'local_' || td.id)
        )
    ''');
  }
}
