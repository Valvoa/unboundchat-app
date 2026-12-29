-- SPDX-License-Identifier: MIT
-- UnboundChat production schema v34.
-- Generated from release commit 54dbf81a by opening
-- AppDatabase schemaVersion 34 and reading sqlite_master.
-- Do not edit by hand.

CREATE TABLE "agent_artifact_revisions" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "workspace_file_id" INTEGER NOT NULL REFERENCES agent_workspace_files (id), "run_id" INTEGER NOT NULL REFERENCES agent_runs (id), "revision_number" INTEGER NOT NULL, "file_path" TEXT NOT NULL, "file_size" INTEGER NOT NULL, "content_hash" TEXT NULL, "mime_type" TEXT NULL, "metadata" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "created_by" TEXT NOT NULL DEFAULT 'agent')
;
-- production-v34-statement
CREATE TABLE "agent_memories" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "memory_uuid" TEXT NOT NULL, "type" TEXT NOT NULL, "title" TEXT NOT NULL, "summary" TEXT NOT NULL, "details_json" TEXT NULL, "scope" TEXT NOT NULL, "project_id" INTEGER NULL REFERENCES projects (id) ON DELETE SET NULL, "conversation_id" INTEGER NULL REFERENCES conversations (id) ON DELETE SET NULL, "source_kind" TEXT NOT NULL DEFAULT 'user', "source_label" TEXT NULL, "source_agent_run_id" INTEGER NULL REFERENCES agent_runs (id) ON DELETE SET NULL, "source_project_file_id" INTEGER NULL REFERENCES project_files (id) ON DELETE SET NULL, "source_workspace_file_id" INTEGER NULL REFERENCES agent_workspace_files (id) ON DELETE SET NULL, "provenance_json" TEXT NULL, "confidence" REAL NOT NULL DEFAULT 1.0, "confidence_reason" TEXT NULL, "is_user_visible" INTEGER NOT NULL DEFAULT 1 CHECK ("is_user_visible" IN (0, 1)), "include_in_hydration" INTEGER NOT NULL DEFAULT 1 CHECK ("include_in_hydration" IN (0, 1)), "status" TEXT NOT NULL DEFAULT 'active', "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "deleted_at" INTEGER NULL, "created_by" TEXT NOT NULL DEFAULT 'user', "updated_by" TEXT NOT NULL DEFAULT 'user', "deleted_by" TEXT NULL, "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)), "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "agent_run_sources" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "run_id" INTEGER NOT NULL REFERENCES agent_runs (id), "url" TEXT NULL, "title" TEXT NULL, "snippet" TEXT NULL, "source_kind" TEXT NOT NULL, "metadata" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)))
;
-- production-v34-statement
CREATE TABLE "agent_run_steps" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "run_id" INTEGER NOT NULL REFERENCES agent_runs (id), "step_index" INTEGER NOT NULL, "title" TEXT NOT NULL, "detail" TEXT NULL, "capability" TEXT NULL, "status" TEXT NOT NULL, "input_json" TEXT NULL, "output_json" TEXT NULL, "error_message" TEXT NULL, "started_at" INTEGER NULL, "completed_at" INTEGER NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)))
;
-- production-v34-statement
CREATE TABLE "agent_runs" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "conversation_id" INTEGER NULL REFERENCES conversations (id), "assistant_message_id" INTEGER NULL REFERENCES messages (id), "title" TEXT NOT NULL, "query" TEXT NOT NULL, "run_type" TEXT NOT NULL DEFAULT 'research', "status" TEXT NOT NULL, "progress_label" TEXT NULL, "result_markdown" TEXT NULL, "error_message" TEXT NULL, "metadata" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "completed_at" INTEGER NULL, "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "agent_skill_recipes" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, "description" TEXT NULL, "body_markdown" TEXT NOT NULL, "metadata" TEXT NULL, "is_built_in" INTEGER NOT NULL DEFAULT 0 CHECK ("is_built_in" IN (0, 1)), "origin" TEXT NOT NULL DEFAULT 'user', "learned_disabled" INTEGER NOT NULL DEFAULT 0 CHECK ("learned_disabled" IN (0, 1)), "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "agent_workspace_files" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "run_id" INTEGER NOT NULL REFERENCES agent_runs (id), "file_path" TEXT NOT NULL, "file_name" TEXT NOT NULL, "kind" TEXT NOT NULL, "mime_type" TEXT NULL, "file_size" INTEGER NOT NULL, "extracted_text" TEXT NULL, "metadata" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "attachments" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "message_id" INTEGER NOT NULL REFERENCES messages (id), "file_path" TEXT NOT NULL, "file_name" TEXT NOT NULL, "type" TEXT NOT NULL, "file_size" INTEGER NOT NULL, "mime_type" TEXT NULL, "thumbnail_path" TEXT NULL, "sync_id" TEXT NULL)
;
-- production-v34-statement
CREATE TABLE "citations" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "message_id" INTEGER NOT NULL REFERENCES messages (id), "url" TEXT NOT NULL, "title" TEXT NULL, "snippet" TEXT NULL, "start_index" INTEGER NULL, "end_index" INTEGER NULL, "citation_index" INTEGER NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)))
;
-- production-v34-statement
CREATE TABLE "connector_accounts" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "account_uuid" TEXT NOT NULL, "provider" TEXT NOT NULL, "provider_account_id_hash" TEXT NOT NULL, "display_email" TEXT NULL, "display_name" TEXT NULL, "status" TEXT NOT NULL DEFAULT 'connected', "granted_scopes_json" TEXT NOT NULL DEFAULT '[]', "metadata" TEXT NULL, "last_error_type" TEXT NULL, "last_auth_at" INTEGER NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "disconnected_at" INTEGER NULL)
;
-- production-v34-statement
CREATE TABLE "connector_items" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "item_uuid" TEXT NOT NULL, "account_id" INTEGER NOT NULL REFERENCES connector_accounts (id) ON DELETE CASCADE, "provider" TEXT NOT NULL, "item_type" TEXT NOT NULL, "provider_item_id" TEXT NULL, "provider_item_id_hash" TEXT NOT NULL, "parent_provider_item_id" TEXT NULL, "parent_provider_item_id_hash" TEXT NULL, "thread_provider_item_id" TEXT NULL, "thread_provider_item_id_hash" TEXT NULL, "title" TEXT NULL, "mime_type" TEXT NULL, "provider_created_at" INTEGER NULL, "provider_updated_at" INTEGER NULL, "first_seen_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "last_seen_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "snippet" TEXT NULL, "stable_hash" TEXT NULL, "version_token" TEXT NULL, "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)), "deleted_at" INTEGER NULL, "metadata" TEXT NULL)
;
-- production-v34-statement
CREATE TABLE "connector_sync_cursors" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "account_id" INTEGER NOT NULL REFERENCES connector_accounts (id) ON DELETE CASCADE, "provider" TEXT NOT NULL, "item_type" TEXT NOT NULL, "cursor_kind" TEXT NOT NULL, "cursor_token" TEXT NULL, "cursor_updated_at" INTEGER NULL, "status" TEXT NOT NULL DEFAULT 'idle', "last_started_at" INTEGER NULL, "last_completed_at" INTEGER NULL, "error_type" TEXT NULL, "metadata" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)))
;
-- production-v34-statement
CREATE TABLE "conversations" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "title" TEXT NOT NULL, "emoji" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "last_read_at" INTEGER NULL, "is_bookmarked" INTEGER NOT NULL DEFAULT 0 CHECK ("is_bookmarked" IN (0, 1)), "model_id" TEXT NULL, "provider_id" TEXT NULL, "system_prompt_id" INTEGER NULL REFERENCES system_prompts (id), "folder_id" INTEGER NULL REFERENCES folders (id), "project_id" INTEGER NULL REFERENCES projects (id), "agent_settings" TEXT NULL, "is_agentic" INTEGER NOT NULL DEFAULT 0 CHECK ("is_agentic" IN (0, 1)), "sync_id" TEXT NULL, "synced_at" INTEGER NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "cost_events" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "conversation_sync_id" TEXT NULL, "message_sync_id" TEXT NULL, "api_key_hash" TEXT NOT NULL, "model_id" TEXT NOT NULL, "cost" REAL NOT NULL, "search_cost" REAL NULL, "prompt_tokens" INTEGER NULL, "completion_tokens" INTEGER NULL, "generation_id" TEXT NULL, "sync_id" TEXT NULL, "pending_sync" INTEGER NOT NULL DEFAULT 1 CHECK ("pending_sync" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "folders" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, "icon" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "sync_id" TEXT NULL, "synced_at" INTEGER NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "messages" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "conversation_id" INTEGER NOT NULL REFERENCES conversations (id), "content" TEXT NOT NULL, "thinking_content" TEXT NULL, "role" TEXT NOT NULL, "status" TEXT NOT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "model_id" TEXT NULL, "token_count" INTEGER NULL, "prompt_tokens" INTEGER NULL, "completion_tokens" INTEGER NULL, "generation_id" TEXT NULL, "cost" REAL NULL, "web_search_used" INTEGER NOT NULL DEFAULT 0 CHECK ("web_search_used" IN (0, 1)), "search_cost" REAL NULL, "request_metadata" TEXT NULL, "tool_calls" TEXT NULL, "tool_call_id" TEXT NULL, "sync_id" TEXT NULL, "synced_at" INTEGER NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE VIRTUAL TABLE messages_fts USING fts5(
        content,
        content=messages,
        content_rowid=id
      )
;
-- production-v34-statement
CREATE TABLE "project_file_revisions" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "project_file_id" INTEGER NOT NULL REFERENCES project_files (id), "revision_number" INTEGER NOT NULL, "file_path" TEXT NOT NULL, "file_size" INTEGER NOT NULL, "content_hash" TEXT NULL, "mime_type" TEXT NULL, "metadata" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "created_by" TEXT NOT NULL DEFAULT 'user', "agent_run_id" INTEGER NULL REFERENCES agent_runs (id))
;
-- production-v34-statement
CREATE TABLE "project_files" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "project_id" INTEGER NOT NULL REFERENCES projects (id), "file_path" TEXT NOT NULL, "file_name" TEXT NOT NULL, "kind" TEXT NOT NULL, "mime_type" TEXT NULL, "file_size" INTEGER NOT NULL, "content_hash" TEXT NULL, "extracted_text" TEXT NULL, "metadata" TEXT NULL, "current_revision" INTEGER NOT NULL DEFAULT 1, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "deleted_at" INTEGER NULL, "deleted_by" TEXT NULL, "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "projects" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, "description" TEXT NULL, "icon" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "last_opened_at" INTEGER NULL, "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "search_images" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "message_id" INTEGER NOT NULL REFERENCES messages (id), "url" TEXT NOT NULL, "thumbnail_url" TEXT NULL, "title" TEXT NULL, "source_url" TEXT NULL, "source_name" TEXT NULL, "width" INTEGER NULL, "height" INTEGER NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)))
;
-- production-v34-statement
CREATE TABLE "subscription_cache" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "user_id" TEXT NOT NULL, "is_pro" INTEGER NOT NULL DEFAULT 0 CHECK ("is_pro" IN (0, 1)), "plan_id" TEXT NOT NULL DEFAULT 'free', "status" TEXT NOT NULL, "expires_at" INTEGER NULL, "cached_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "last_verified_at" INTEGER NULL, "revenue_cat_id" TEXT NULL, "trial_started_at" INTEGER NULL, "trial_expires_at" INTEGER NULL)
;
-- production-v34-statement
CREATE TABLE "sync_queue" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "entity_type" TEXT NOT NULL, "entity_id" INTEGER NOT NULL, "sync_id" TEXT NULL, "operation" TEXT NOT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "retry_count" INTEGER NOT NULL DEFAULT 0, "last_attempt" INTEGER NULL, "error_message" TEXT NULL)
;
-- production-v34-statement
CREATE TABLE "sync_state" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "entity_type" TEXT NOT NULL UNIQUE, "last_sync_at" INTEGER NULL, "last_sync_cursor" TEXT NULL, "sync_enabled" INTEGER NOT NULL DEFAULT 1 CHECK ("sync_enabled" IN (0, 1)))
;
-- production-v34-statement
CREATE TABLE "system_prompts" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "name" TEXT NOT NULL, "content" TEXT NOT NULL, "icon" TEXT NULL, "is_default" INTEGER NOT NULL DEFAULT 0 CHECK ("is_default" IN (0, 1)), "is_built_in" INTEGER NOT NULL DEFAULT 0 CHECK ("is_built_in" IN (0, 1)), "tools_enabled" INTEGER NOT NULL DEFAULT 0 CHECK ("tools_enabled" IN (0, 1)), "web_search_tool_enabled" INTEGER NOT NULL DEFAULT 0 CHECK ("web_search_tool_enabled" IN (0, 1)), "task_manager_enabled" INTEGER NOT NULL DEFAULT 0 CHECK ("task_manager_enabled" IN (0, 1)), "calculator_enabled" INTEGER NOT NULL DEFAULT 0 CHECK ("calculator_enabled" IN (0, 1)), "built_in_key" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)))
;
-- production-v34-statement
CREATE TABLE "tool_data" ("id" INTEGER NOT NULL PRIMARY KEY AUTOINCREMENT, "conversation_id" INTEGER NOT NULL REFERENCES conversations (id), "category" TEXT NOT NULL, "data" TEXT NOT NULL, "tags" TEXT NULL, "created_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "updated_at" INTEGER NOT NULL DEFAULT (CAST(strftime('%s', CURRENT_TIMESTAMP) AS INTEGER)), "sync_id" TEXT NULL, "local_revision" INTEGER NOT NULL DEFAULT 0, "pending_sync" INTEGER NOT NULL DEFAULT 0 CHECK ("pending_sync" IN (0, 1)), "is_deleted" INTEGER NOT NULL DEFAULT 0 CHECK ("is_deleted" IN (0, 1)))
;
-- production-v34-statement
CREATE UNIQUE INDEX agent_artifact_revisions_file_revision_unique
      ON agent_artifact_revisions (workspace_file_id, revision_number)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX agent_memories_memory_uuid_unique
      ON agent_memories (memory_uuid)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX agent_runs_sync_id_unique
      ON agent_runs (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX agent_skill_recipes_sync_id_unique
      ON agent_skill_recipes (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX agent_workspace_files_sync_id_unique
      ON agent_workspace_files (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX attachments_sync_id_unique
      ON attachments (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX connector_accounts_account_uuid_unique
      ON connector_accounts (account_uuid)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX connector_accounts_provider_account_hash_unique
      ON connector_accounts (provider, provider_account_id_hash)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX connector_items_item_uuid_unique
      ON connector_items (item_uuid)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX connector_items_provider_identity_unique
      ON connector_items (account_id, item_type, provider_item_id_hash)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX connector_sync_cursors_account_type_kind_unique
      ON connector_sync_cursors (account_id, item_type, cursor_kind)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX conversations_sync_id_unique
      ON conversations (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX folders_sync_id_unique
      ON folders (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE INDEX idx_agent_artifact_revisions_file
      ON agent_artifact_revisions (workspace_file_id, revision_number)
    
;
-- production-v34-statement
CREATE INDEX idx_agent_artifact_revisions_run
      ON agent_artifact_revisions (run_id, created_at)
    
;
-- production-v34-statement
CREATE INDEX idx_agent_memories_hydration
      ON agent_memories (include_in_hydration, status, updated_at)
      WHERE is_user_visible = 1 AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_memories_scope
      ON agent_memories (scope, project_id, conversation_id, updated_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_memories_source_agent_run
      ON agent_memories (source_agent_run_id)
      WHERE source_agent_run_id IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_memories_source_project_file
      ON agent_memories (source_project_file_id)
      WHERE source_project_file_id IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_memories_source_workspace_file
      ON agent_memories (source_workspace_file_id)
      WHERE source_workspace_file_id IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_memories_type_status
      ON agent_memories (type, status, updated_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_run_sources_run
      ON agent_run_sources (run_id, created_at)
    
;
-- production-v34-statement
CREATE INDEX idx_agent_run_steps_run
      ON agent_run_steps (run_id, step_index)
    
;
-- production-v34-statement
CREATE INDEX idx_agent_runs_conversation
      ON agent_runs (conversation_id, created_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_runs_status
      ON agent_runs (status, updated_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_skill_recipes_name
      ON agent_skill_recipes (name)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_agent_workspace_files_run
      ON agent_workspace_files (run_id, created_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_attachments_message
      ON attachments (message_id)
    
;
-- production-v34-statement
CREATE INDEX idx_citations_message
      ON citations (message_id)
    
;
-- production-v34-statement
CREATE INDEX idx_connector_accounts_provider_status
      ON connector_accounts (provider, status, updated_at)
    
;
-- production-v34-statement
CREATE INDEX idx_connector_items_account_type_seen
      ON connector_items (account_id, item_type, last_seen_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_connector_items_account_type_updated
      ON connector_items (account_id, item_type, provider_updated_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_connector_items_deleted
      ON connector_items (account_id, is_deleted, deleted_at)
    
;
-- production-v34-statement
CREATE INDEX idx_connector_items_parent_hash
      ON connector_items (account_id, parent_provider_item_id_hash)
      WHERE parent_provider_item_id_hash IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_connector_items_thread_hash
      ON connector_items (account_id, thread_provider_item_id_hash)
      WHERE thread_provider_item_id_hash IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_connector_sync_cursors_account_status
      ON connector_sync_cursors (account_id, status, last_started_at)
    
;
-- production-v34-statement
CREATE INDEX idx_connector_sync_cursors_status
      ON connector_sync_cursors (status, updated_at)
    
;
-- production-v34-statement
CREATE INDEX idx_conversations_folder
      ON conversations (folder_id)
      WHERE folder_id IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_conversations_pending_sync
      ON conversations (pending_sync)
      WHERE pending_sync = 1 AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_conversations_project
      ON conversations (project_id)
      WHERE project_id IS NOT NULL AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_cost_events_api_key
      ON cost_events (api_key_hash, created_at)
    
;
-- production-v34-statement
CREATE INDEX idx_cost_events_conversation
      ON cost_events (conversation_sync_id)
      WHERE conversation_sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE INDEX idx_cost_events_created
      ON cost_events (created_at)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX idx_cost_events_sync_id
      ON cost_events (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE INDEX idx_messages_conversation
      ON messages (conversation_id, created_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_messages_pending_sync
      ON messages (pending_sync)
      WHERE pending_sync = 1 AND is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_project_file_revisions_file
      ON project_file_revisions (project_file_id, revision_number)
    
;
-- production-v34-statement
CREATE INDEX idx_project_files_project
      ON project_files (project_id, updated_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_project_files_project_name
      ON project_files (project_id, file_name)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_projects_updated
      ON projects (updated_at)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE INDEX idx_search_images_message
      ON search_images (message_id)
    
;
-- production-v34-statement
CREATE INDEX idx_sync_queue_processing
      ON sync_queue (entity_type, created_at)
    
;
-- production-v34-statement
CREATE UNIQUE INDEX messages_sync_id_unique
      ON messages (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX project_files_sync_id_unique
      ON project_files (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX projects_sync_id_unique
      ON projects (sync_id) WHERE sync_id IS NOT NULL
    
;
-- production-v34-statement
CREATE UNIQUE INDEX sync_state_entity_type_unique
      ON sync_state (entity_type)
    
;
-- production-v34-statement
CREATE INDEX tool_data_conversation_idx
      ON tool_data (conversation_id, category)
      WHERE is_deleted = 0
    
;
-- production-v34-statement
CREATE TRIGGER messages_ad AFTER DELETE ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, content)
          VALUES('delete', old.id, old.content);
      END
;
-- production-v34-statement
CREATE TRIGGER messages_ai AFTER INSERT ON messages BEGIN
        INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
      END
;
-- production-v34-statement
CREATE TRIGGER messages_au AFTER UPDATE OF content ON messages BEGIN
        INSERT INTO messages_fts(messages_fts, rowid, content)
          VALUES('delete', old.id, old.content);
        INSERT INTO messages_fts(rowid, content) VALUES (new.id, new.content);
      END
;
-- production-v34-statement
PRAGMA user_version = 34;
-- production-v34-statement
