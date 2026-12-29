// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Migrator, Value;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/migrations/migration_v17.dart';
import 'package:unboundchat/core/database/migrations/migration_v60.dart';
import 'package:unboundchat/core/database/tables.dart';

import '../helpers/test_database.dart';

void main() {
  test('v64 upgrade preserves gaps and adds local count storage', () async {
    final root = await Directory('build').createTemp('hermes-gap-migration-');
    final file = File('${root.path}/old.sqlite');
    final original = AppDatabase.forTesting(NativeDatabase(file));
    try {
      await original.customSelect('SELECT 1 FROM hermes_history_gaps').get();
      await original.customStatement(
        'ALTER TABLE hermes_history_gaps DROP COLUMN missed_messages_json',
      );
      await original.customStatement(
        "INSERT INTO hermes_gateway_accounts "
        "(id,gateway_id,local_device_id) VALUES (1,'gateway','recipient')",
      );
      await original.customStatement(
        "INSERT INTO hermes_history_gaps "
        "(gateway_account_id,recipient_id,device_generation,from_exclusive,through_cursor) "
        "VALUES (1,'recipient','generation',4,9)",
      );
      await original.customStatement('PRAGMA user_version = 64');
    } finally {
      await original.close();
    }
    final upgraded = AppDatabase.forTesting(NativeDatabase(file));
    try {
      final gap = await upgraded.select(upgraded.hermesHistoryGaps).getSingle();
      expect((gap.fromExclusive, gap.throughCursor), (4, 9));
      expect(gap.missedMessagesJson, '[]');
      expect(
        (await upgraded.customSelect('PRAGMA user_version').getSingle())
            .read<int>('user_version'),
        AppDatabase.currentSchemaVersion,
      );
      final triggers = await upgraded
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type='trigger' "
            "AND tbl_name='hermes_history_gaps'",
          )
          .get();
      expect(triggers, isEmpty, reason: 'Gap receipts must stay device-local');
    } finally {
      await upgraded.close();
      await root.delete(recursive: true);
    }
  });

  group('Database migration', () {
    late AppDatabase db;

    setUp(() {
      db = createTestDatabase();
    });

    tearDown(() async {
      await db.close();
    });

    test('fresh database has valid schema version', () async {
      // Trigger migration by performing any query
      await db.select(db.conversations).get();
      await db.select(db.sshTargets).get();
      await db.select(db.sshChatGrants).get();
      // Assert >= 32 so this test doesn't break on future migrations.
      // The actual version correctness is validated by the table and
      // index tests below.
      expect(db.schemaVersion, greaterThanOrEqualTo(32));
    });

    test('fresh database creates all tables', () async {
      // Verify each table is accessible by running a query
      await db.select(db.folders).get();
      await db.select(db.systemPrompts).get();
      await db.select(db.conversations).get();
      await db.select(db.messages).get();
      await db.select(db.attachments).get();
      await db.select(db.citations).get();
      await db.select(db.searchImages).get();
      await db.select(db.syncQueue).get();
      await db.select(db.syncState).get();
      await db.select(db.subscriptionCache).get();
      await db.select(db.workspaceOwners).get();
      await db.select(db.toolData).get();
      await db.select(db.costEvents).get();
      await db.select(db.projects).get();
      await db.select(db.agentRuns).get();
      await db.select(db.agentPermissionPauses).get();
      await db.select(db.agentRunSteps).get();
      await db.select(db.agentWorkspaceFiles).get();
      await db.select(db.agentArtifactRevisions).get();
      await db.select(db.agentRunSources).get();
      await db.select(db.agentSkillRecipes).get();
      await db.select(db.agentMemories).get();
      await db.select(db.projectFiles).get();
      await db.select(db.projectFileRevisions).get();
      await db.select(db.connectorAccounts).get();
      await db.select(db.connectorItems).get();
      await db.select(db.connectorSyncCursors).get();
      await db.select(db.hermesGatewayAccounts).get();
      await db.select(db.hermesChannelBindings).get();
      await db.select(db.hermesMessageBindings).get();
      await db.select(db.hermesOutboxItems).get();
      await db.select(db.legacyMigrationStash).get();
      await db.select(db.workspacePublicationStages).get();
    });

    test('built-in system prompts are inserted', () async {
      final prompts = await db.select(db.systemPrompts).get();
      expect(prompts.length, greaterThanOrEqualTo(14));

      final names = prompts.map((p) => p.name).toList();
      expect(
        names,
        containsAll([
          'Assistant',
          'Coder',
          'Writer',
          'Translator',
          'Roleplay',
          'Tutor',
          'Analyst',
          'Brainstorm',
          'Summarizer',
          'Tracker',
          'Concise',
          'Researcher',
          'Coach',
          'Professional',
        ]),
      );

      // All should be marked as built-in
      for (final prompt in prompts) {
        expect(prompt.isBuiltIn, isTrue);
      }

      // All should have builtInKey set
      for (final prompt in prompts) {
        expect(prompt.builtInKey, isNotNull);
      }
    });

    test('v21 performance indexes exist', () async {
      // Query sqlite_master to verify indexes were created
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'idx_messages_conversation',
          'idx_attachments_message',
          'idx_citations_message',
          'idx_search_images_message',
          'idx_conversations_folder',
          'idx_messages_pending_sync',
          'idx_conversations_pending_sync',
          'idx_sync_queue_processing',
        ]),
      );
    });

    test('unique sync indexes exist', () async {
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'sync_state_entity_type_unique',
          'folders_sync_id_unique',
          'conversations_sync_id_unique',
          'messages_sync_id_unique',
          'attachments_sync_id_unique',
          'agent_runs_sync_id_unique',
          'agent_workspace_files_sync_id_unique',
          'agent_skill_recipes_sync_id_unique',
          'projects_sync_id_unique',
          'project_files_sync_id_unique',
        ]),
      );
    });

    test('v26 agent runtime indexes exist', () async {
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'idx_agent_runs_conversation',
          'idx_agent_runs_status',
          'idx_agent_run_steps_run',
          'idx_agent_workspace_files_run',
          'idx_agent_run_sources_run',
          'idx_agent_skill_recipes_name',
        ]),
      );
    });

    test('v26 agent runtime columns match schema docs', () async {
      final expected = <String, List<String>>{
        'agent_runs': [
          'id',
          'parent_run_id',
          'conversation_id',
          'assistant_message_id',
          'title',
          'query',
          'run_type',
          'status',
          'progress_label',
          'result_markdown',
          'error_message',
          'metadata',
          'created_at',
          'updated_at',
          'completed_at',
          'sync_id',
          'local_revision',
          'pending_sync',
          'is_deleted',
        ],
        'agent_run_steps': [
          'id',
          'run_id',
          'step_index',
          'title',
          'detail',
          'capability',
          'status',
          'input_json',
          'output_json',
          'error_message',
          'started_at',
          'completed_at',
          'created_at',
          'updated_at',
        ],
        'agent_workspace_files': [
          'id',
          'run_id',
          'file_path',
          'file_name',
          'kind',
          'mime_type',
          'file_size',
          'extracted_text',
          'metadata',
          'created_at',
          'updated_at',
          'sync_id',
          'local_revision',
          'pending_sync',
          'is_deleted',
        ],
        'agent_run_sources': [
          'id',
          'run_id',
          'url',
          'title',
          'snippet',
          'source_kind',
          'metadata',
          'created_at',
        ],
        'agent_skill_recipes': [
          'id',
          'name',
          'description',
          'body_markdown',
          'metadata',
          'is_built_in',
          'origin',
          'learned_disabled',
          'success_count',
          'failure_count',
          'last_outcome_at',
          'promotion_state',
          'created_at',
          'updated_at',
          'sync_id',
          'local_revision',
          'pending_sync',
          'is_deleted',
        ],
      };

      for (final entry in expected.entries) {
        expect(
          await _columnNames(db, entry.key),
          entry.value,
          reason:
              '${entry.key} changed without updating this migration test '
              'and the architecture page.',
        );
      }
    });

    test('v31 artifact revision columns match schema docs', () async {
      expect(
        await _columnNames(db, 'agent_artifact_revisions'),
        [
          'id',
          'workspace_file_id',
          'run_id',
          'revision_number',
          'file_path',
          'file_size',
          'content_hash',
          'mime_type',
          'metadata',
          'created_at',
          'created_by',
        ],
        reason:
            'agent_artifact_revisions changed without updating this migration '
            'test and the architecture page.',
      );
    });

    test('v29 conversation agent mode columns match schema docs', () async {
      final expected = <String, List<String>>{
        'conversations': [
          'id',
          'title',
          'emoji',
          'created_at',
          'updated_at',
          'last_read_at',
          'is_bookmarked',
          'model_id',
          'provider_id',
          'system_prompt_id',
          'folder_id',
          'project_id',
          'agent_settings',
          'is_agentic',
          'kind',
          'sync_id',
          'synced_at',
          'local_revision',
          'pending_sync',
          'is_deleted',
        ],
        'projects': [
          'id',
          'name',
          'description',
          'icon',
          'created_at',
          'updated_at',
          'last_opened_at',
          'legacy_folder_id',
          'sync_id',
          'local_revision',
          'pending_sync',
          'is_deleted',
        ],
        'project_files': [
          'id',
          'project_id',
          'file_path',
          'file_name',
          'kind',
          'mime_type',
          'file_size',
          'content_hash',
          'extracted_text',
          'metadata',
          'current_revision',
          'created_at',
          'updated_at',
          'deleted_at',
          'deleted_by',
          'sync_id',
          'local_revision',
          'pending_sync',
          'is_deleted',
        ],
        'project_file_revisions': [
          'id',
          'project_file_id',
          'revision_number',
          'file_path',
          'file_size',
          'content_hash',
          'mime_type',
          'metadata',
          'created_at',
          'created_by',
          'agent_run_id',
        ],
      };

      for (final entry in expected.entries) {
        expect(
          await _columnNames(db, entry.key),
          entry.value,
          reason:
              '${entry.key} changed without updating this migration test '
              'and the architecture page.',
        );
      }
    });

    test('v26 agent runtime defaults are applied by SQLite', () async {
      await db.customStatement(
        "INSERT INTO agent_runs (title, query, status) "
        "VALUES ('Agent run', 'Agent request (12 bytes)', 'queued')",
      );
      final run = await db.select(db.agentRuns).getSingle();
      expect(run.runType, 'research');
      expect(run.createdAt, isNotNull);
      expect(run.updatedAt, isNotNull);
      expect(run.localRevision, 0);
      expect(run.pendingSync, isFalse);
      expect(run.isDeleted, isFalse);

      await db.customStatement(
        "INSERT INTO agent_workspace_files "
        "(run_id, file_path, file_name, kind, file_size) "
        "VALUES (${run.id}, 'agent_workspaces/run/file.txt', "
        "'file.txt', 'document', 12)",
      );
      final file = await db.select(db.agentWorkspaceFiles).getSingle();
      expect(file.createdAt, isNotNull);
      expect(file.updatedAt, isNotNull);
      expect(file.localRevision, 0);
      expect(file.pendingSync, isFalse);
      expect(file.isDeleted, isFalse);

      await db.customStatement(
        "INSERT INTO agent_skill_recipes (name, body_markdown) "
        "VALUES ('Recipe', 'Step 1')",
      );
      final recipe = await db.select(db.agentSkillRecipes).getSingle();
      expect(recipe.isBuiltIn, isFalse);
      expect(recipe.createdAt, isNotNull);
      expect(recipe.updatedAt, isNotNull);
      expect(recipe.localRevision, 0);
      expect(recipe.pendingSync, isFalse);
      expect(recipe.isDeleted, isFalse);
    });

    test('FTS5 virtual table exists', () async {
      // FTS5 content tables show up as 'table' in sqlite_master,
      // but content-sync tables use internal shadow tables.
      // Query the FTS table directly to verify it exists.
      final result = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE name = 'messages_fts'",
          )
          .get();
      expect(result, hasLength(1));
    });

    test('fresh conversations default to non-agentic', () async {
      final conv = await db
          .into(db.conversations)
          .insertReturning(ConversationsCompanion.insert(title: 'Plain chat'));

      expect(conv.isAgentic, isFalse);
    });

    test('v29 marks legacy agent chats and repairs localized titles', () async {
      await db.close();
      final directory = await Directory.systemTemp.createTemp('v29-migration-');
      addTearDown(() async {
        await db.close();
        await directory.delete(recursive: true);
      });
      final databaseFile = File('${directory.path}/database.sqlite');
      db = AppDatabase.forTesting(NativeDatabase(databaseFile));

      const ts = 1735689600000;
      await db.customStatement(
        "INSERT INTO conversations "
        "(id, title, created_at, updated_at) VALUES "
        "(1, 'Новый чат', $ts, $ts), "
        "(2, 'Новый чат', $ts, $ts), "
        "(3, 'Новый чат', $ts, $ts)",
      );
      await db.customStatement(
        "INSERT INTO messages "
        "(id, conversation_id, content, role, status, created_at, "
        "request_metadata) VALUES "
        "(1, 1, 'Research durable agent mode', 'user', 'sent', "
        "$ts, NULL), "
        "(2, 2, 'Summarize project vault files', 'user', 'sent', "
        "$ts, '{\"agentModeVersion\":1}'), "
        "(3, 3, 'Plain conversation', 'user', 'sent', $ts, NULL)",
      );
      await db.customStatement(
        "INSERT INTO agent_runs "
        "(conversation_id, title, query, status, created_at, updated_at) "
        "VALUES (1, 'Agent run', 'Agent request (12 bytes)', "
        "'completed', $ts, $ts)",
      );
      await db.customStatement(
        'ALTER TABLE conversations DROP COLUMN is_agentic',
      );
      await db.customStatement('PRAGMA user_version = 28');
      await db.close();

      db = AppDatabase.forTesting(NativeDatabase(databaseFile));

      final rows = await db.select(db.conversations).get();
      final byId = {for (final row in rows) row.id: row};

      expect(byId[1]!.isAgentic, isTrue);
      expect(byId[1]!.title, 'Research durable agent mode');
      expect(byId[2]!.isAgentic, isTrue);
      expect(byId[2]!.title, 'Summarize project vault files');
      expect(byId[3]!.isAgentic, isFalse);
      expect(byId[3]!.title, 'Новый чат');
    });

    test('schemaVersion matches the current migration ceiling (v74)', () async {
      // Update both this assertion and the Database Schema Version section
      // in the architecture notes when bumping.
      expect(db.schemaVersion, 74);
    });

    test(
      'v55 adds SSH tables to a v54 database without losing pauses',
      () async {
        await db.close();
        final directory = await Directory.systemTemp.createTemp(
          'v55-migration-',
        );
        addTearDown(() async {
          await db.close();
          await directory.delete(recursive: true);
        });
        final databaseFile = File('${directory.path}/database.sqlite');
        db = AppDatabase.forTesting(NativeDatabase(databaseFile));
        await db.customStatement(
          "INSERT INTO agent_runs (id, title, query, status) "
          "VALUES (1, 'Run', 'Request', 'running')",
        );
        await db.customStatement(
          "INSERT INTO agent_permission_pauses "
          "(run_id, account_namespace, capability, arguments_json, "
          "arguments_digest, payload_digest, permission_category, "
          "deadline_micros, step_id, tool_call_id) "
          "VALUES (1, 'guest', 'read', '{}', 'digest', 'digest', 'read', "
          "1, 1, 'call')",
        );
        await db.customStatement('DROP TABLE ssh_chat_grants');
        await db.customStatement('DROP TABLE ssh_targets');
        await db.customStatement('PRAGMA user_version = 54');
        await db.close();

        db = AppDatabase.forTesting(NativeDatabase(databaseFile));
        expect(await db.select(db.sshTargets).get(), isEmpty);
        expect(await db.select(db.sshChatGrants).get(), isEmpty);
        final pauses = await db
            .customSelect('SELECT run_id FROM agent_permission_pauses')
            .get();
        expect(pauses.single.read<int>('run_id'), 1);
        expect(
          (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
            'user_version',
          ),
          AppDatabase.currentSchemaVersion,
        );
      },
    );

    test(
      'v60 adds exact publication ownership without rewriting files or revisions',
      () async {
        await db.close();
        final directory = await Directory.systemTemp.createTemp(
          'v60-migration-',
        );
        addTearDown(() async {
          await db.close();
          await directory.delete(recursive: true);
        });
        final databaseFile = File('${directory.path}/database.sqlite');
        db = AppDatabase.forTesting(NativeDatabase(databaseFile));
        await db.customStatement(
          "INSERT INTO workspace_files (id,file_uuid,scope,path,name,kind,size_bytes,storage_path,current_revision,origin) "
          "VALUES (1,'11111111-1111-4111-8111-111111111111','home','fixture.txt','fixture.txt','document',3,'workspace/current.txt',2,'user')",
        );
        await db.customStatement(
          "INSERT INTO workspace_file_revisions (file_id,revision_number,storage_path,size_bytes,actor) "
          "VALUES (1,1,'workspace/original.txt',2,'user'),(1,2,'workspace/current.txt',3,'agent')",
        );
        await db.customStatement(
          "INSERT INTO projects (id,name) VALUES (1,'Fixture project')",
        );
        await db.customStatement(
          "INSERT INTO project_files (id,project_id,file_path,file_name,kind,file_size,current_revision) "
          "VALUES (1,1,'project/current.txt','fixture.txt','document',3,2)",
        );
        await db.customStatement(
          "INSERT INTO project_file_revisions (project_file_id,revision_number,file_path,file_size) "
          "VALUES (1,1,'project/original.txt',2),(1,2,'project/current.txt',3)",
        );
        final before = <String, List<Map<String, Object?>>>{};
        for (final table in [
          'workspace_files',
          'workspace_file_revisions',
          'project_files',
          'project_file_revisions',
        ]) {
          before[table] =
              (await db.customSelect('SELECT * FROM $table ORDER BY id').get())
                  .map((row) => row.data)
                  .toList();
        }
        // v60 introduces this one table. Every pre-existing v59 column/row is
        // retained in this on-disk fixture, then the real open dispatcher runs.
        await db.customStatement('DROP TABLE workspace_publication_stages');
        await db.customStatement('PRAGMA user_version = 59');
        await db.close();
        db = AppDatabase.forTesting(NativeDatabase(databaseFile));
        expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
        expect(
          (await db.customSelect('PRAGMA user_version').getSingle()).read<int>(
            'user_version',
          ),
          AppDatabase.currentSchemaVersion,
        );
        for (final entry in before.entries) {
          expect(
            (await db
                    .customSelect('SELECT * FROM ${entry.key} ORDER BY id')
                    .get())
                .map((row) => row.data)
                .toList(),
            entry.value,
            reason: '${entry.key} rows must retain their complete v59 metadata',
          );
        }
        expect(
          (await db.customSelect('PRAGMA foreign_key_check').get()).isEmpty,
          isTrue,
        );
        final columns = await db
            .customSelect('PRAGMA table_info(workspace_publication_stages)')
            .get();
        expect(
          columns.map((row) => row.read<String>('name')),
          containsAll([
            'stage_uuid',
            'partition_key',
            'captured_generation',
            'storage_kind',
            'root_id',
            'file_uuid',
            'locator',
            'temporary_locator',
            'phase',
            'created_at',
          ]),
        );
        // Re-running the concrete step preserves an existing durable owner.
        await db.customStatement(
          "INSERT INTO workspace_publication_stages (stage_uuid,partition_key,captured_generation,storage_kind,root_id,file_uuid,locator,temporary_locator,phase) "
          "VALUES ('22222222-2222-4222-8222-222222222222','guest',0,'workspace','home','11111111-1111-4111-8111-111111111111','workspace/new.txt','workspace/stage.tmp','planned')",
        );
        await migrateToV60(Migrator(db), db);
        expect(
          (await db.select(db.workspacePublicationStages).getSingle()).phase,
          'planned',
        );
      },
    );

    test('all 67 declared tables exist in sqlite_master', () async {
      // Drift creates these as physical tables; FTS shadow tables are
      // separate and not counted here.
      final rows = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name NOT LIKE 'sqlite_%' "
            "AND name NOT LIKE '%_fts_%' "
            "AND name NOT LIKE '%_fts'",
          )
          .get();
      final names = rows.map((r) => r.read<String>('name')).toSet();

      expect(
        names,
        equals(<String>{
          'folders',
          'system_prompts',
          'conversations',
          'conversation_preferences',
          'conversation_read_cursors',
          'ssh_targets',
          'ssh_chat_grants',
          'messages',
          'attachments',
          'citations',
          'search_images',
          'sync_queue',
          'sync_state',
          'subscription_cache',
          'workspace_owners',
          'tool_data',
          'cost_events',
          'projects',
          'agent_runs',
          'agent_permission_pauses',
          'agent_run_steps',
          'agent_workspace_files',
          'agent_artifact_revisions',
          'agent_run_sources',
          'agent_skill_recipes',
          'agent_memories',
          'project_files',
          'project_file_revisions',
          'connector_accounts',
          'connector_items',
          'connector_sync_cursors',
          'hermes_gateway_accounts',
          'hermes_channel_bindings',
          'conversation_list_states',
          'hermes_conversation_mutations',
          'hermes_message_bindings',
          'hermes_message_tombstones',
          'hermes_message_rich_states',
          'hermes_message_prompt_states',
          'hermes_outbox_items',
          'hermes_history_gaps',
          'hermes_media_assets',
          'hermes_message_media',
          'legacy_migration_stash',
          'private_file_objects',
          'private_file_references',
          'private_file_operations',
          'private_file_leases',
          'agent_sessions',
          'agent_session_messages',
          'agent_trace_records',
          'agent_skills',
          'agent_skill_files',
          'agent_skill_versions',
          'agent_learning_jobs',
          'tasks',
          'workspace_files',
          'workspace_file_revisions',
          'workspace_publication_stages',
          'agent_schedule_jobs',
          'agent_schedule_occurrences',
          'agent_scheduled_deliveries',
          'app_data_migrations',
          'runtime_v2_sync_aliases',
          'runtime_v2_file_cleanup_intents',
          'local_file_cleanup_intents',
          'sync_generation_reconciliations',
        }),
        reason:
            'A new table was added without updating this assertion or '
            'the schema inventory expects 67 tables.',
      );
    });

    test('v30 connector metadata columns match schema docs', () async {
      final expected = <String, List<String>>{
        'connector_accounts': [
          'id',
          'account_uuid',
          'provider',
          'provider_account_id_hash',
          'display_email',
          'display_name',
          'status',
          'granted_scopes_json',
          'metadata',
          'last_error_type',
          'last_auth_at',
          'created_at',
          'updated_at',
          'disconnected_at',
        ],
        'connector_items': [
          'id',
          'item_uuid',
          'account_id',
          'provider',
          'item_type',
          'provider_item_id',
          'provider_item_id_hash',
          'parent_provider_item_id',
          'parent_provider_item_id_hash',
          'thread_provider_item_id',
          'thread_provider_item_id_hash',
          'title',
          'mime_type',
          'provider_created_at',
          'provider_updated_at',
          'first_seen_at',
          'last_seen_at',
          'snippet',
          'stable_hash',
          'version_token',
          'is_deleted',
          'deleted_at',
          'metadata',
        ],
        'connector_sync_cursors': [
          'id',
          'account_id',
          'provider',
          'item_type',
          'cursor_kind',
          'cursor_token',
          'cursor_updated_at',
          'status',
          'last_started_at',
          'last_completed_at',
          'error_type',
          'metadata',
          'created_at',
          'updated_at',
        ],
      };

      for (final entry in expected.entries) {
        expect(
          await _columnNames(db, entry.key),
          entry.value,
          reason:
              '${entry.key} changed without updating this migration test '
              'and the architecture page.',
        );
      }
    });

    test('v30 connector metadata indexes exist', () async {
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'connector_accounts_account_uuid_unique',
          'connector_accounts_provider_account_hash_unique',
          'idx_connector_accounts_provider_status',
          'connector_items_item_uuid_unique',
          'connector_items_provider_identity_unique',
          'idx_connector_items_account_type_seen',
          'idx_connector_items_account_type_updated',
          'idx_connector_items_parent_hash',
          'idx_connector_items_thread_hash',
          'idx_connector_items_deleted',
          'connector_sync_cursors_account_type_kind_unique',
          'idx_connector_sync_cursors_status',
          'idx_connector_sync_cursors_account_status',
        ]),
      );
    });

    test('v30 connector metadata defaults are applied by SQLite', () async {
      await db.customStatement(
        "INSERT INTO connector_accounts "
        "(account_uuid, provider, provider_account_id_hash) "
        "VALUES ('account-uuid-1', 'gmail', 'account-hash-1')",
      );
      final account = await db.select(db.connectorAccounts).getSingle();
      expect(account.status, 'connected');
      expect(account.grantedScopesJson, '[]');
      expect(account.createdAt, isNotNull);
      expect(account.updatedAt, isNotNull);
      expect(account.disconnectedAt, isNull);

      await db.customStatement(
        "INSERT INTO connector_items "
        "(item_uuid, account_id, provider, item_type, "
        "provider_item_id_hash) "
        "VALUES ('item-uuid-1', ${account.id}, 'gmail', 'message', "
        "'item-hash-1')",
      );
      final item = await db.select(db.connectorItems).getSingle();
      expect(item.firstSeenAt, isNotNull);
      expect(item.lastSeenAt, isNotNull);
      expect(item.isDeleted, isFalse);
      expect(item.deletedAt, isNull);

      await db.customStatement(
        "INSERT INTO connector_sync_cursors "
        "(account_id, provider, item_type, cursor_kind) "
        "VALUES (${account.id}, 'gmail', 'message', 'history')",
      );
      final cursor = await db.select(db.connectorSyncCursors).getSingle();
      expect(cursor.status, 'idle');
      expect(cursor.createdAt, isNotNull);
      expect(cursor.updatedAt, isNotNull);
    });

    test('v30 connector uniqueness constraints are enforced', () async {
      await db.customStatement(
        "INSERT INTO connector_accounts "
        "(account_uuid, provider, provider_account_id_hash) "
        "VALUES ('account-uuid-1', 'gmail', 'account-hash-1')",
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO connector_accounts "
          "(account_uuid, provider, provider_account_id_hash) "
          "VALUES ('account-uuid-1', 'drive', 'account-hash-2')",
        ),
        throwsA(anything),
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO connector_accounts "
          "(account_uuid, provider, provider_account_id_hash) "
          "VALUES ('account-uuid-2', 'gmail', 'account-hash-1')",
        ),
        throwsA(anything),
      );

      final account = await db.select(db.connectorAccounts).getSingle();
      await db.customStatement(
        "INSERT INTO connector_items "
        "(item_uuid, account_id, provider, item_type, "
        "provider_item_id_hash) "
        "VALUES ('item-uuid-1', ${account.id}, 'gmail', 'message', "
        "'item-hash-1')",
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO connector_items "
          "(item_uuid, account_id, provider, item_type, "
          "provider_item_id_hash) "
          "VALUES ('item-uuid-1', ${account.id}, 'gmail', 'file', "
          "'item-hash-2')",
        ),
        throwsA(anything),
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO connector_items "
          "(item_uuid, account_id, provider, item_type, "
          "provider_item_id_hash) "
          "VALUES ('item-uuid-2', ${account.id}, 'gmail', 'message', "
          "'item-hash-1')",
        ),
        throwsA(anything),
      );

      await db.customStatement(
        "INSERT INTO connector_sync_cursors "
        "(account_id, provider, item_type, cursor_kind) "
        "VALUES (${account.id}, 'gmail', 'message', 'history')",
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO connector_sync_cursors "
          "(account_id, provider, item_type, cursor_kind) "
          "VALUES (${account.id}, 'gmail', 'message', 'history')",
        ),
        throwsA(anything),
      );
    });

    test('v30 connector rows cascade when account is hard-deleted', () async {
      await db.customStatement(
        "INSERT INTO connector_accounts "
        "(account_uuid, provider, provider_account_id_hash) "
        "VALUES ('account-uuid-1', 'gmail', 'account-hash-1')",
      );
      final account = await db.select(db.connectorAccounts).getSingle();
      await db.customStatement(
        "INSERT INTO connector_items "
        "(item_uuid, account_id, provider, item_type, "
        "provider_item_id_hash) "
        "VALUES ('item-uuid-1', ${account.id}, 'gmail', 'message', "
        "'item-hash-1')",
      );
      await db.customStatement(
        "INSERT INTO connector_sync_cursors "
        "(account_id, provider, item_type, cursor_kind) "
        "VALUES (${account.id}, 'gmail', 'message', 'history')",
      );

      await db.customStatement(
        'DELETE FROM connector_accounts WHERE id = ${account.id}',
      );

      expect(await db.select(db.connectorAccounts).get(), isEmpty);
      expect(await db.select(db.connectorItems).get(), isEmpty);
      expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
    });

    test('v30 connector migration opens a v29 database', () async {
      await db.close();
      db = AppDatabase.forTesting(
        NativeDatabase.memory(
          setup: (rawDb) {
            rawDb.execute('PRAGMA user_version = 29');
          },
        ),
      );

      await db.select(db.connectorAccounts).get();
      await db.select(db.connectorItems).get();
      await db.select(db.connectorSyncCursors).get();

      final names = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name IN ('connector_accounts', 'connector_items', "
            "'connector_sync_cursors')",
          )
          .get();
      expect(names, hasLength(3));

      final indexes = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'index' "
            "AND name = 'connector_items_provider_identity_unique'",
          )
          .get();
      expect(indexes, hasLength(1));

      // This sparse v29 fixture gets agent_runs during schema repair, after
      // the v54 step. The cleanup trigger still needs to be installed.
      expect(await db.tableExists('agent_permission_pauses'), isTrue);
      final trigger = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' "
            "AND name = 'agent_pause_delete_on_terminal'",
          )
          .get();
      expect(trigger, hasLength(1));
      // Sparse historical files acquire messages during schema repair.
      // Unread triggers must be installed after those dependencies exist.
      final unreadTriggers = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'trigger' "
            "AND name LIKE 'hermes_unread_%'",
          )
          .get();
      expect(unreadTriggers, hasLength(11));
      await db.customStatement(
        "INSERT INTO agent_runs (id, title, query, status) "
        "VALUES (1, 'Run', 'Request', 'running')",
      );
      await db.customStatement(
        "INSERT INTO agent_permission_pauses "
        "(run_id, account_namespace, capability, arguments_json, "
        "arguments_digest, payload_digest, permission_category, "
        "deadline_micros, step_id, tool_call_id) "
        "VALUES (1, 'guest', 'read', '{}', 'digest', 'digest', 'read', "
        "1, 1, 'call')",
      );
      await db.customStatement(
        "UPDATE agent_runs SET status = 'completed' WHERE id = 1",
      );
      expect(
        await db.customSelect('SELECT * FROM agent_permission_pauses').get(),
        isEmpty,
      );
    });

    test('v31 artifact revision indexes exist', () async {
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'agent_artifact_revisions_file_revision_unique',
          'idx_agent_artifact_revisions_file',
          'idx_agent_artifact_revisions_run',
        ]),
      );
    });

    test('v31 artifact revision defaults are applied by SQLite', () async {
      await db.customStatement(
        "INSERT INTO agent_runs (title, query, status) "
        "VALUES ('Agent run', 'Agent request (12 bytes)', 'queued')",
      );
      final run = await db.select(db.agentRuns).getSingle();

      await db.customStatement(
        "INSERT INTO agent_workspace_files "
        "(run_id, file_path, file_name, kind, file_size) "
        "VALUES (${run.id}, 'agent_workspaces/run/artifact.txt', "
        "'artifact.txt', 'artifact', 12)",
      );
      final file = await db.select(db.agentWorkspaceFiles).getSingle();

      await db.customStatement(
        "INSERT INTO agent_artifact_revisions "
        "(workspace_file_id, run_id, revision_number, file_path, file_size) "
        "VALUES (${file.id}, ${run.id}, 1, "
        "'agent_workspaces/run/artifact.txt', 12)",
      );
      final revision = await db.select(db.agentArtifactRevisions).getSingle();

      expect(revision.createdAt, isNotNull);
      expect(revision.createdBy, 'agent');
    });

    test(
      'v31 artifact revision migration opens a v30 database and backfills',
      () async {
        await db.close();
        final directory = await Directory.systemTemp.createTemp(
          'v31-migration-',
        );
        addTearDown(() async {
          await db.close();
          await directory.delete(recursive: true);
        });
        final databaseFile = File('${directory.path}/database.sqlite');
        db = AppDatabase.forTesting(NativeDatabase(databaseFile));
        await db.customStatement(
          "INSERT INTO agent_runs (id, title, query, status) "
          "VALUES (1, 'Agent run', 'Agent request (12 bytes)', 'completed')",
        );
        await db.customStatement(
          "INSERT INTO agent_workspace_files "
          "(id, run_id, file_path, file_name, kind, mime_type, file_size, "
          "metadata, created_at, updated_at) VALUES (1, 1, "
          "'agent_workspaces/run/artifact.txt', 'artifact.txt', "
          "'artifact', 'text/plain', 12, '{\"generated\":true}', "
          "1700000000000, 1700000000000)",
        );
        await db.customStatement(
          "INSERT INTO agent_workspace_files "
          "(id, run_id, file_path, file_name, kind, mime_type, file_size, "
          "created_at, updated_at) VALUES (2, 1, "
          "'agent_workspaces/run/source.txt', 'source.txt', 'document', "
          "'text/plain', 20, 1700000000000, 1700000000000)",
        );
        await db.customStatement('DROP TABLE agent_artifact_revisions');
        await db.customStatement('PRAGMA user_version = 30');
        await db.close();

        db = AppDatabase.forTesting(NativeDatabase(databaseFile));

        final revisions = await db.select(db.agentArtifactRevisions).get();

        expect(revisions, hasLength(1));
        expect(revisions.single.workspaceFileId, 1);
        expect(revisions.single.runId, 1);
        expect(revisions.single.revisionNumber, 1);
        expect(revisions.single.filePath, 'agent_workspaces/run/artifact.txt');
        expect(revisions.single.createdBy, 'agent');

        final indexes = await db
            .customSelect(
              "SELECT name FROM sqlite_master WHERE type = 'index' "
              "AND name = 'agent_artifact_revisions_file_revision_unique'",
            )
            .get();
        expect(indexes, hasLength(1));
      },
    );

    test('v32 agent memory columns match schema docs', () async {
      expect(await _columnNames(db, 'agent_memories'), [
        'id',
        'memory_uuid',
        'type',
        'title',
        'summary',
        'details_json',
        'scope',
        'project_id',
        'conversation_id',
        'source_kind',
        'source_label',
        'source_agent_run_id',
        'source_project_file_id',
        'source_workspace_file_id',
        'provenance_json',
        'confidence',
        'confidence_reason',
        'is_user_visible',
        'include_in_hydration',
        'status',
        'created_at',
        'updated_at',
        'deleted_at',
        'created_by',
        'updated_by',
        'deleted_by',
        'is_deleted',
        'sync_id',
        'local_revision',
        'pending_sync',
      ]);
    });

    test('v32 agent memory indexes exist', () async {
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'agent_memories_memory_uuid_unique',
          'idx_agent_memories_scope',
          'idx_agent_memories_hydration',
          'idx_agent_memories_type_status',
          'idx_agent_memories_source_agent_run',
          'idx_agent_memories_source_project_file',
          'idx_agent_memories_source_workspace_file',
        ]),
      );
    });

    test('v32 agent memory defaults are applied by SQLite', () async {
      await db.customStatement(
        "INSERT INTO agent_memories "
        "(memory_uuid, type, title, summary, scope) "
        "VALUES ('memory-uuid-1', 'preference', 'Tone', "
        "'Use direct summaries.', 'global')",
      );

      final memory = await db.select(db.agentMemories).getSingle();

      expect(memory.sourceKind, AgentMemorySourceKind.user);
      expect(memory.confidence, 1.0);
      expect(memory.isUserVisible, isTrue);
      expect(memory.includeInHydration, isTrue);
      expect(memory.status, AgentMemoryStatus.active);
      expect(memory.createdBy, 'user');
      expect(memory.updatedBy, 'user');
      expect(memory.isDeleted, isFalse);
      expect(memory.createdAt, isNotNull);
      expect(memory.updatedAt, isNotNull);
    });

    test('v32 agent memory UUID uniqueness is enforced', () async {
      await db.customStatement(
        "INSERT INTO agent_memories "
        "(memory_uuid, type, title, summary, scope) "
        "VALUES ('memory-uuid-1', 'decision', 'Decision', "
        "'Keep memory local only.', 'global')",
      );

      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_memories "
          "(memory_uuid, type, title, summary, scope) "
          "VALUES ('memory-uuid-1', 'task', 'Task', "
          "'Review memory entries.', 'global')",
        ),
        throwsA(anything),
      );
    });

    test('v32 agent memory migration opens a v31 database', () async {
      await db.close();
      db = AppDatabase.forTesting(
        NativeDatabase.memory(
          setup: (rawDb) {
            rawDb.execute('PRAGMA user_version = 31');
          },
        ),
      );

      await db.select(db.agentMemories).get();

      final names = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'table' "
            "AND name = 'agent_memories'",
          )
          .get();
      expect(names, hasLength(1));

      final indexes = await db
          .customSelect(
            "SELECT name FROM sqlite_master WHERE type = 'index' "
            "AND name = 'agent_memories_memory_uuid_unique'",
          )
          .get();
      expect(indexes, hasLength(1));
    });

    test('v34 agent skill recipe origin defaults to user', () async {
      await db.customStatement(
        "INSERT INTO agent_skill_recipes (name, body_markdown) "
        "VALUES ('Recipe', 'Do the thing.')",
      );

      final recipe = await db.select(db.agentSkillRecipes).getSingle();

      expect(recipe.origin, 'user');
      expect(recipe.learnedDisabled, isFalse);
    });

    test(
      'v34 learned skill migration opens a v33 database and backfills origin',
      () async {
        await db.close();
        db = AppDatabase.forTesting(
          NativeDatabase.memory(
            setup: (rawDb) {
              rawDb.execute('PRAGMA user_version = 33');
              // Recreate the v33-shape agent_skill_recipes table (no origin /
              // learned_disabled columns) with an existing user recipe.
              rawDb.execute('''
              CREATE TABLE agent_skill_recipes (
                id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                description TEXT,
                body_markdown TEXT NOT NULL,
                metadata TEXT,
                is_built_in INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0,
                sync_id TEXT,
                local_revision INTEGER NOT NULL DEFAULT 0,
                pending_sync INTEGER NOT NULL DEFAULT 0,
                is_deleted INTEGER NOT NULL DEFAULT 0
              )
            ''');
              rawDb.execute(
                "INSERT INTO agent_skill_recipes "
                "(id, name, body_markdown, is_built_in, created_at, updated_at) "
                "VALUES (1, 'Existing recipe', 'Do the thing.', 0, "
                "1700000000000, 1700000000000)",
              );
            },
          ),
        );

        // Triggers onUpgrade(33 -> 34), which adds the two new columns.
        final recipes = await db.select(db.agentSkillRecipes).get();

        expect(recipes, hasLength(1));
        // The pre-existing non-built-in row backfills to origin='user'.
        expect(recipes.single.origin, 'user');
        expect(recipes.single.learnedDisabled, isFalse);

        final columns = await _columnNames(db, 'agent_skill_recipes');
        expect(columns, contains('origin'));
        expect(columns, contains('learned_disabled'));
      },
    );

    test('v36 agent skill outcome fields use safe defaults', () async {
      await db.customStatement(
        "INSERT INTO agent_skill_recipes (name, body_markdown) "
        "VALUES ('Recipe', 'Do the thing.')",
      );

      final recipe = await db.select(db.agentSkillRecipes).getSingle();

      expect(recipe.successCount, 0);
      expect(recipe.failureCount, 0);
      expect(recipe.lastOutcomeAt, isNull);
      expect(recipe.promotionState, 'active');
    });

    test(
      'v36 outcome migration opens a v35 database and backfills active state',
      () async {
        await db.close();
        db = AppDatabase.forTesting(
          NativeDatabase.memory(
            setup: (rawDb) {
              rawDb.execute('PRAGMA user_version = 35');
              // Recreate the v35 table shape, before outcome tracking.
              rawDb.execute('''
              CREATE TABLE agent_skill_recipes (
                id INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT,
                name TEXT NOT NULL,
                description TEXT,
                body_markdown TEXT NOT NULL,
                metadata TEXT,
                is_built_in INTEGER NOT NULL DEFAULT 0,
                origin TEXT NOT NULL DEFAULT 'user',
                learned_disabled INTEGER NOT NULL DEFAULT 0,
                created_at INTEGER NOT NULL DEFAULT 0,
                updated_at INTEGER NOT NULL DEFAULT 0,
                sync_id TEXT,
                local_revision INTEGER NOT NULL DEFAULT 0,
                pending_sync INTEGER NOT NULL DEFAULT 0,
                is_deleted INTEGER NOT NULL DEFAULT 0
              )
            ''');
              rawDb.execute(
                "INSERT INTO agent_skill_recipes "
                "(id, name, body_markdown, origin, created_at, updated_at) "
                "VALUES (1, 'Existing learned skill', 'Do the thing.', "
                "'learned', 1700000000000, 1700000000000)",
              );
            },
          ),
        );

        final recipes = await db.select(db.agentSkillRecipes).get();

        expect(recipes, hasLength(1));
        expect(recipes.single.successCount, 0);
        expect(recipes.single.failureCount, 0);
        expect(recipes.single.lastOutcomeAt, isNull);
        expect(recipes.single.promotionState, 'active');

        final columns = await _columnNames(db, 'agent_skill_recipes');
        expect(
          columns,
          containsAll([
            'success_count',
            'failure_count',
            'last_outcome_at',
            'promotion_state',
          ]),
        );
      },
    );

    test(
      'v39 sync queue migration preserves pending rows as attempted unknown-base writes',
      () async {
        await db.close();
        final directory = await Directory.systemTemp.createTemp(
          'v39-migration-',
        );
        addTearDown(() async {
          await db.close();
          await directory.delete(recursive: true);
        });
        final databaseFile = File('${directory.path}/database.sqlite');
        db = AppDatabase.forTesting(NativeDatabase(databaseFile));
        await db.customStatement(
          "INSERT INTO folders "
          "(id, name, sync_id, pending_sync, is_deleted) "
          "VALUES (8, 'Local', NULL, 1, 0), "
          "(9, 'Remote', 'folder-9', 1, 0)",
        );
        await db.customStatement(
          "INSERT INTO sync_queue "
          "(entity_type, entity_id, sync_id, operation, created_at) "
          "VALUES ('conversation', 7, 'sync-7', 'update', 1700000000)",
        );
        await db.customStatement(
          'ALTER TABLE sync_queue DROP COLUMN has_attempted_write',
        );
        await db.customStatement(
          'ALTER TABLE sync_queue DROP COLUMN base_revision',
        );
        await db.customStatement('PRAGMA user_version = 38');
        await db.close();

        db = AppDatabase.forTesting(NativeDatabase(databaseFile));

        final pending = await db.select(db.syncQueue).get();
        final legacy = pending.singleWhere((item) => item.entityId == 7);
        final orphanCreate = pending.singleWhere((item) => item.entityId == 8);
        final orphanUpdate = pending.singleWhere((item) => item.entityId == 9);

        expect(legacy.baseRevision, isNull);
        expect(legacy.hasAttemptedWrite, isTrue);
        expect(orphanCreate.operation, SyncOperation.create);
        expect(orphanCreate.hasAttemptedWrite, isFalse);
        expect(orphanUpdate.operation, SyncOperation.update);
        expect(orphanUpdate.hasAttemptedWrite, isTrue);
        expect(
          await _columnNames(db, 'sync_queue'),
          containsAll(['base_revision', 'has_attempted_write']),
        );
      },
    );

    test('v28 project vault indexes exist', () async {
      final indexes = await db
          .customSelect("SELECT name FROM sqlite_master WHERE type = 'index'")
          .get();
      final indexNames = indexes.map((r) => r.read<String>('name')).toSet();

      expect(
        indexNames,
        containsAll([
          'idx_projects_updated',
          'idx_project_files_project',
          'idx_project_files_project_name',
          'idx_project_file_revisions_file',
          'idx_conversations_project',
        ]),
      );
    });

    test('partial unique syncId indexes allow multiple NULL values '
        '(v17 dedup invariant)', () async {
      // The v17 migration converted full UNIQUE constraints on syncId
      // columns into partial unique indexes so unsynced rows (syncId
      // NULL) wouldn't collide with each other. Regression test: insert
      // two folders with NULL syncId — both should succeed.
      await db.customStatement(
        "INSERT INTO folders (name, created_at, updated_at, "
        "local_revision, pending_sync, is_deleted) "
        "VALUES ('folder-a', 0, 0, 0, 0, 0)",
      );
      await db.customStatement(
        "INSERT INTO folders (name, created_at, updated_at, "
        "local_revision, pending_sync, is_deleted) "
        "VALUES ('folder-b', 0, 0, 0, 0, 0)",
      );
      final rows = await db
          .customSelect(
            "SELECT COUNT(*) AS c FROM folders WHERE sync_id IS NULL",
          )
          .getSingle();
      expect(rows.read<int>('c'), greaterThanOrEqualTo(2));
    });

    test('partial unique syncId index still rejects duplicate non-NULL '
        'values', () async {
      await db.customStatement(
        "INSERT INTO folders (name, sync_id, created_at, updated_at, "
        "local_revision, pending_sync, is_deleted) "
        "VALUES ('folder-x', 'shared-uuid', 0, 0, 0, 0, 0)",
      );
      // Second insert with same sync_id must fail.
      await expectLater(
        () => db.customStatement(
          "INSERT INTO folders (name, sync_id, created_at, updated_at, "
          "local_revision, pending_sync, is_deleted) "
          "VALUES ('folder-y', 'shared-uuid', 0, 0, 0, 0, 0)",
        ),
        throwsA(anything),
      );
    });

    test(
      'v17 dedupe remaps dependent rows before deleting duplicates',
      () async {
        for (final index in [
          'folders_sync_id_unique',
          'conversations_sync_id_unique',
          'messages_sync_id_unique',
          'attachments_sync_id_unique',
        ]) {
          await db.customStatement('DROP INDEX IF EXISTS $index');
        }

        final losingFolder = await db
            .into(db.folders)
            .insertReturning(
              FoldersCompanion.insert(
                name: 'losing folder',
                syncId: const Value('folder-duplicate'),
                localRevision: const Value(1),
              ),
            );
        final winningFolder = await db
            .into(db.folders)
            .insertReturning(
              FoldersCompanion.insert(
                name: 'winning folder',
                syncId: const Value('folder-duplicate'),
                localRevision: const Value(2),
              ),
            );
        final losingConversation = await db
            .into(db.conversations)
            .insertReturning(
              ConversationsCompanion.insert(
                title: 'losing conversation',
                folderId: Value(losingFolder.id),
                syncId: const Value('conversation-duplicate'),
                localRevision: const Value(1),
              ),
            );
        final winningConversation = await db
            .into(db.conversations)
            .insertReturning(
              ConversationsCompanion.insert(
                title: 'winning conversation',
                folderId: Value(losingFolder.id),
                syncId: const Value('conversation-duplicate'),
                localRevision: const Value(2),
              ),
            );
        final losingMessage = await db
            .into(db.messages)
            .insertReturning(
              MessagesCompanion.insert(
                conversationId: losingConversation.id,
                content: 'losing message',
                role: MessageRole.user,
                status: MessageStatus.sent,
                syncId: const Value('message-duplicate'),
                localRevision: const Value(1),
              ),
            );
        final winningMessage = await db
            .into(db.messages)
            .insertReturning(
              MessagesCompanion.insert(
                conversationId: losingConversation.id,
                content: 'winning message',
                role: MessageRole.user,
                status: MessageStatus.sent,
                syncId: const Value('message-duplicate'),
                localRevision: const Value(2),
              ),
            );
        final losingAttachment = await db
            .into(db.attachments)
            .insertReturning(
              AttachmentsCompanion.insert(
                messageId: losingMessage.id,
                filePath: '/tmp/losing',
                fileName: 'losing',
                type: AttachmentType.document,
                fileSize: 1,
                syncId: const Value('attachment-duplicate'),
              ),
            );
        final winningAttachment = await db
            .into(db.attachments)
            .insertReturning(
              AttachmentsCompanion.insert(
                messageId: losingMessage.id,
                filePath: '/tmp/winning',
                fileName: 'winning',
                type: AttachmentType.document,
                fileSize: 2,
                syncId: const Value('attachment-duplicate'),
              ),
            );
        await db
            .into(db.citations)
            .insert(
              CitationsCompanion.insert(
                messageId: losingMessage.id,
                url: 'https://example.com',
              ),
            );
        await db
            .into(db.searchImages)
            .insert(
              SearchImagesCompanion.insert(
                messageId: losingMessage.id,
                url: 'https://example.com/image.png',
              ),
            );
        for (final entry in [
          ('folder', losingFolder.id),
          ('conversation', losingConversation.id),
          ('message', losingMessage.id),
          ('attachment', losingAttachment.id),
        ]) {
          await db
              .into(db.syncQueue)
              .insert(
                SyncQueueCompanion.insert(
                  entityType: entry.$1,
                  entityId: entry.$2,
                  operation: SyncOperation.update,
                ),
              );
        }

        await migrateToV17(Migrator(db), db);

        expect((await db.select(db.folders).get()).single.id, winningFolder.id);
        final conversation = (await db.select(db.conversations).get()).single;
        expect(conversation.id, winningConversation.id);
        expect(conversation.folderId, winningFolder.id);
        final message = (await db.select(db.messages).get()).single;
        expect(message.id, winningMessage.id);
        expect(message.conversationId, winningConversation.id);
        final attachment = (await db.select(db.attachments).get()).single;
        expect(attachment.id, winningAttachment.id);
        expect(attachment.messageId, winningMessage.id);
        expect(
          (await db.select(db.citations).get()).single.messageId,
          winningMessage.id,
        );
        expect(
          (await db.select(db.searchImages).get()).single.messageId,
          winningMessage.id,
        );
        final queued = await db.select(db.syncQueue).get();
        expect(
          {for (final op in queued) op.entityType: op.entityId},
          {
            'folder': winningFolder.id,
            'conversation': winningConversation.id,
            'message': winningMessage.id,
            'attachment': winningAttachment.id,
          },
        );
      },
    );

    test('foreign_keys pragma is ON for every connection', () async {
      // Without this pragma, SQLite ignores REFERENCES declarations.
      // It is per-connection; the beforeOpen callback in database.dart
      // must keep enabling it on every reopen. Regression test for the
      // Phase 7 finding that surfaced this was off by default.
      final result = await db.customSelect('PRAGMA foreign_keys').getSingle();
      // SQLite returns 1 for ON, 0 for OFF.
      expect(result.read<int>('foreign_keys'), 1);
    });

    test('FK constraint rejects orphan message inserts', () async {
      // Insert a message whose conversation_id does not exist. With
      // foreign_keys=ON this must fail.
      await expectLater(
        () => db
            .into(db.messages)
            .insert(
              MessagesCompanion.insert(
                conversationId: 99999,
                content: 'orphan',
                role: MessageRole.user,
                status: MessageStatus.sent,
              ),
            ),
        throwsA(anything),
      );
    });

    test('FK constraint rejects orphan attachment inserts', () async {
      await expectLater(
        () => db
            .into(db.attachments)
            .insert(
              AttachmentsCompanion.insert(
                messageId: 99999,
                filePath: '/tmp/x',
                fileName: 'x',
                type: AttachmentType.image,
                fileSize: 0,
              ),
            ),
        throwsA(anything),
      );
    });

    test('FK constraint rejects orphan agent runtime rows', () async {
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_runs (conversation_id, title, query, status) "
          "VALUES (99999, 'run', 'Agent request (12 bytes)', 'queued')",
        ),
        throwsA(anything),
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_runs "
          "(assistant_message_id, title, query, status) "
          "VALUES (99999, 'run', 'Agent request (12 bytes)', 'queued')",
        ),
        throwsA(anything),
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_run_steps (run_id, step_index, title, status) "
          "VALUES (99999, 0, 'step', 'queued')",
        ),
        throwsA(anything),
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_workspace_files "
          "(run_id, file_path, file_name, kind, file_size) "
          "VALUES (99999, 'x', 'x', 'document', 0)",
        ),
        throwsA(anything),
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_run_sources (run_id, source_kind) "
          "VALUES (99999, 'web')",
        ),
        throwsA(anything),
      );
    });

    test('agent partial unique syncId indexes allow NULLs and reject '
        'duplicate values', () async {
      await db.customStatement(
        "INSERT INTO agent_runs (title, query, status) "
        "VALUES ('run-a', 'Agent request (12 bytes)', 'queued')",
      );
      await db.customStatement(
        "INSERT INTO agent_runs (title, query, status) "
        "VALUES ('run-b', 'Agent request (24 bytes)', 'queued')",
      );
      final runId = (await db.select(db.agentRuns).get()).first.id;

      await db.customStatement(
        "INSERT INTO agent_workspace_files "
        "(run_id, file_path, file_name, kind, file_size) "
        "VALUES ($runId, 'a.txt', 'a.txt', 'document', 1)",
      );
      await db.customStatement(
        "INSERT INTO agent_workspace_files "
        "(run_id, file_path, file_name, kind, file_size) "
        "VALUES ($runId, 'b.txt', 'b.txt', 'document', 1)",
      );
      await db.customStatement(
        "INSERT INTO agent_skill_recipes (name, body_markdown) "
        "VALUES ('Recipe A', 'A')",
      );
      await db.customStatement(
        "INSERT INTO agent_skill_recipes (name, body_markdown) "
        "VALUES ('Recipe B', 'B')",
      );

      await db.customStatement(
        "INSERT INTO agent_runs (title, query, status, sync_id) "
        "VALUES ('run-x', 'Agent request (36 bytes)', "
        "'queued', 'agent-run-sync')",
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_runs (title, query, status, sync_id) "
          "VALUES ('run-y', 'Agent request (48 bytes)', "
          "'queued', 'agent-run-sync')",
        ),
        throwsA(anything),
      );

      await db.customStatement(
        "INSERT INTO agent_workspace_files "
        "(run_id, file_path, file_name, kind, file_size, sync_id) "
        "VALUES ($runId, 'x.txt', 'x.txt', 'document', 1, "
        "'agent-file-sync')",
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_workspace_files "
          "(run_id, file_path, file_name, kind, file_size, sync_id) "
          "VALUES ($runId, 'y.txt', 'y.txt', 'document', 1, "
          "'agent-file-sync')",
        ),
        throwsA(anything),
      );

      await db.customStatement(
        "INSERT INTO agent_skill_recipes (name, body_markdown, sync_id) "
        "VALUES ('Recipe X', 'X', 'agent-recipe-sync')",
      );
      await expectLater(
        () => db.customStatement(
          "INSERT INTO agent_skill_recipes (name, body_markdown, sync_id) "
          "VALUES ('Recipe Y', 'Y', 'agent-recipe-sync')",
        ),
        throwsA(anything),
      );
    });

    test('sync_state entity_type uniqueness is enforced', () async {
      // The v12-v14 migrations cleaned up duplicate SyncState rows by
      // making entity_type unique. Regression: a second insert with the
      // same entity_type must fail.
      await db
          .into(db.syncState)
          .insert(SyncStateCompanion.insert(entityType: 'conversation'));
      await expectLater(
        () => db
            .into(db.syncState)
            .insert(SyncStateCompanion.insert(entityType: 'conversation')),
        throwsA(anything),
      );
    });

    test('CRUD round-trip preserves all message fields', () async {
      final conv = await db
          .into(db.conversations)
          .insertReturning(ConversationsCompanion.insert(title: 'Test conv'));

      final msgId = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: conv.id,
              content: 'hello world',
              role: MessageRole.user,
              status: MessageStatus.sent,
              modelId: const Value('openai/gpt-4o'),
              tokenCount: const Value(42),
              promptTokens: const Value(10),
              completionTokens: const Value(32),
              cost: const Value(0.0001),
              syncId: const Value('msg-uuid-1'),
            ),
          );

      final fetched = await (db.select(
        db.messages,
      )..where((m) => m.id.equals(msgId))).getSingle();

      expect(fetched.conversationId, conv.id);
      expect(fetched.content, 'hello world');
      expect(fetched.role, MessageRole.user);
      expect(fetched.status, MessageStatus.sent);
      expect(fetched.modelId, 'openai/gpt-4o');
      expect(fetched.tokenCount, 42);
      expect(fetched.promptTokens, 10);
      expect(fetched.completionTokens, 32);
      expect(fetched.cost, 0.0001);
      expect(fetched.syncId, 'msg-uuid-1');
      expect(fetched.localRevision, 0);
      expect(fetched.pendingSync, isFalse);
      expect(fetched.isDeleted, isFalse);
    });
  });
}

Future<List<String>> _columnNames(AppDatabase db, String tableName) async {
  final rows = await db.customSelect('PRAGMA table_info($tableName)').get();
  return rows.map((row) => row.read<String>('name')).toList(growable: false);
}
