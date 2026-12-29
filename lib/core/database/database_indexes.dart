// SPDX-License-Identifier: MIT
enum _CustomIndexGroup {
  core,
  hermes,
  // Created with the complete schema, after the v74 column exists.
  hermesDesktop,
  conversationList,
  agentRuntime,
  agentRuntimeV2,
  agentScheduledDeliveries,
  agentTrace,
  deviceV71,
  // Separate: very old databases can reach v57 without a projects table.
  agentRuntimeV2Projects,
  // Separate: v58 creates them before its reconciliation on a v57 upgrade.
  workspaceRevisionLegacy,
  agentArtifactRevision,
  project,
  connector,
  agentMemory,
}

final class _CustomIndexDefinition {
  const _CustomIndexDefinition({
    required this.group,
    required this.name,
    required this.sql,
  });

  final _CustomIndexGroup group;
  final String name;
  final String sql;
}

/// Canonical custom indexes, with private catalog types projected as records.
Iterable<({String group, String name, String sql})>
get customIndexDefinitions => _customIndexDefinitions.map(
  (definition) => (
    group: definition.group.name,
    name: definition.name,
    sql: definition.sql,
  ),
);

const List<_CustomIndexDefinition> _customIndexDefinitions = [
  _CustomIndexDefinition(
    group: _CustomIndexGroup.deviceV71,
    name: 'idx_messages_hermes_unread',
    sql:
        'CREATE INDEX IF NOT EXISTS idx_messages_hermes_unread '
        'ON messages(conversation_id,created_at,id) WHERE hermes_unread_eligible=1',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentTrace,
    name: 'idx_agent_trace_conversation',
    sql:
        'CREATE INDEX IF NOT EXISTS idx_agent_trace_conversation '
        'ON agent_trace_records (conversation_id, run_id, seq)',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentTrace,
    name: 'idx_agent_trace_at',
    sql:
        'CREATE INDEX IF NOT EXISTS idx_agent_trace_at '
        'ON agent_trace_records (at)',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'agent_sessions_chat_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_sessions_chat_unique ON agent_sessions (conversation_id) WHERE kind = 'chat';
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_sessions_parent',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_sessions_parent ON agent_sessions (parent_session_id) WHERE parent_session_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_session_messages_active',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_session_messages_active ON agent_session_messages (session_id, active, seq);
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_session_messages_copy_of',
    sql:
        'CREATE INDEX IF NOT EXISTS idx_agent_session_messages_copy_of ON agent_session_messages(copy_of_id);',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentScheduledDeliveries,
    name: 'idx_agent_scheduled_deliveries_pending',
    sql:
        'CREATE INDEX IF NOT EXISTS idx_agent_scheduled_deliveries_pending ON agent_scheduled_deliveries(session_id, attached_at, id);',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentScheduledDeliveries,
    name: 'idx_agent_scheduled_deliveries_occurrence',
    sql:
        'CREATE INDEX IF NOT EXISTS idx_agent_scheduled_deliveries_occurrence ON agent_scheduled_deliveries(occurrence_id);',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_session_messages_run',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_session_messages_run ON agent_session_messages (turn_run_id, seq) WHERE turn_run_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_session_messages_tool_call',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_session_messages_tool_call ON agent_session_messages (session_id, tool_call_id) WHERE tool_call_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_session_messages_chat',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_session_messages_chat ON agent_session_messages (chat_message_id) WHERE chat_message_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'agent_skills_name_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_skills_name_unique ON agent_skills (name) WHERE is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'agent_skills_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_skills_sync_id_unique ON agent_skills (sync_id) WHERE sync_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_skills_state',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_skills_state ON agent_skills (state, last_used_at) WHERE is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'agent_skill_files_path_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_skill_files_path_unique ON agent_skill_files (skill_id, path) WHERE is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'agent_skill_files_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_skill_files_sync_id_unique ON agent_skill_files (sync_id) WHERE sync_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_learning_jobs_conversation',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_learning_jobs_conversation ON agent_learning_jobs (conversation_id, created_at);
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_learning_jobs_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_learning_jobs_status ON agent_learning_jobs (status, created_at);
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'tasks_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS tasks_sync_id_unique ON tasks (sync_id) WHERE sync_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'tasks_legacy_memory_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS tasks_legacy_memory_unique ON tasks (legacy_memory_uuid) WHERE legacy_memory_uuid IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_tasks_status_due',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_tasks_status_due ON tasks (status, due_at) WHERE is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'workspace_files_path_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS workspace_files_path_unique ON workspace_files (scope, COALESCE(project_id, 0), COALESCE(conversation_id, 0), path) WHERE is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'workspace_files_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS workspace_files_sync_id_unique ON workspace_files (sync_id) WHERE sync_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'workspace_files_legacy_project_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS workspace_files_legacy_project_unique ON workspace_files (legacy_project_file_id) WHERE legacy_project_file_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'workspace_files_legacy_workspace_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS workspace_files_legacy_workspace_unique ON workspace_files (legacy_agent_workspace_file_id) WHERE legacy_agent_workspace_file_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_workspace_files_chat',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_workspace_files_chat ON workspace_files (conversation_id, path) WHERE scope = 'chat' AND is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_workspace_files_project',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_workspace_files_project ON workspace_files (project_id, path) WHERE scope = 'project' AND is_deleted = 0;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_workspace_file_revisions_file',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_workspace_file_revisions_file ON workspace_file_revisions (file_id, revision_number);
    ''',
  ),
  // Legacy reconciliation probes these once per old revision. Not unique:
  // creation must never fail on an existing database.
  _CustomIndexDefinition(
    group: _CustomIndexGroup.workspaceRevisionLegacy,
    name: 'idx_workspace_file_revisions_legacy_project',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_workspace_file_revisions_legacy_project ON workspace_file_revisions (legacy_project_file_revision_id) WHERE legacy_project_file_revision_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.workspaceRevisionLegacy,
    name: 'idx_workspace_file_revisions_legacy_artifact',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_workspace_file_revisions_legacy_artifact ON workspace_file_revisions (legacy_artifact_revision_id) WHERE legacy_artifact_revision_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'agent_schedule_jobs_legacy_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_schedule_jobs_legacy_unique ON agent_schedule_jobs (legacy_schedule_id) WHERE legacy_schedule_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_schedule_jobs_due',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_schedule_jobs_due ON agent_schedule_jobs (paused, next_due_at);
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2,
    name: 'idx_agent_schedule_occurrences_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_schedule_occurrences_status ON agent_schedule_occurrences (status, due_at);
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntimeV2Projects,
    name: 'projects_legacy_folder_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS projects_legacy_folder_unique ON projects (legacy_folder_id) WHERE legacy_folder_id IS NOT NULL;
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.conversationList,
    name: 'idx_conversation_mutation_pending',
    sql:
        "CREATE INDEX IF NOT EXISTS idx_conversation_mutation_pending ON hermes_conversation_mutations (conversation_id, last_outcome, created_at)",
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.conversationList,
    name: 'idx_conversation_list_archived',
    sql:
        "CREATE INDEX IF NOT EXISTS idx_conversation_list_archived ON conversation_list_states (archived_at, conversation_id)",
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_gateway_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_gateway_id_unique
      ON hermes_gateway_accounts (gateway_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_gateway_channel_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_gateway_channel_unique
      ON hermes_channel_bindings (gateway_account_id, channel_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_channel_conversation_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_channel_conversation_unique
      ON hermes_channel_bindings (conversation_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_local_message_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_local_message_unique
      ON hermes_message_bindings (local_message_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_event_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_event_id_unique
      ON hermes_message_bindings (channel_binding_id, event_id)
      WHERE event_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_channel_relay_message_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_channel_relay_message_unique
      ON hermes_message_bindings (channel_binding_id, relay_message_id)
      WHERE relay_message_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_client_message_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_client_message_id_unique
      ON hermes_message_bindings (channel_binding_id, client_message_id)
      WHERE client_message_id IS NOT NULL
    ''',
  ),
  // Partial, so they cannot serve the channel FK cascade; that lookup scans
  // the tombstone table, which stays small (ids of user-deleted messages).
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_tombstone_relay_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_tombstone_relay_unique
      ON hermes_message_tombstones (channel_binding_id, relay_message_id)
      WHERE relay_message_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_tombstone_client_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_tombstone_client_unique
      ON hermes_message_tombstones (channel_binding_id, client_message_id)
      WHERE client_message_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'hermes_outbox_binding_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS hermes_outbox_binding_unique
      ON hermes_outbox_items (message_binding_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'idx_hermes_outbox_delivery',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_hermes_outbox_delivery
      ON hermes_outbox_items (state, next_attempt_at, id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'idx_hermes_channel_sequence',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_hermes_channel_sequence
      ON hermes_message_bindings (channel_binding_id, sequence)
      WHERE sequence IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermesDesktop,
    name: 'idx_hermes_desktop_notification_sequence',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_hermes_desktop_notification_sequence
      ON hermes_message_bindings (channel_binding_id, desktop_notification_sequence)
      WHERE desktop_notification_sequence > 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.hermes,
    name: 'idx_hermes_history_gap_epoch',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_hermes_history_gap_epoch
      ON hermes_history_gaps (
        gateway_account_id,
        recipient_id,
        device_generation,
        from_exclusive,
        through_cursor
      )
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'sync_state_entity_type_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS sync_state_entity_type_unique
      ON sync_state (entity_type)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'system_prompts_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS system_prompts_sync_id_unique
      ON system_prompts (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'folders_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS folders_sync_id_unique
      ON folders (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'conversations_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS conversations_sync_id_unique
      ON conversations (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'messages_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS messages_sync_id_unique
      ON messages (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'attachments_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS attachments_sync_id_unique
      ON attachments (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'agent_runs_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_runs_sync_id_unique
      ON agent_runs (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'idx_agent_runs_conversation',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_runs_conversation
      ON agent_runs (conversation_id, created_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'idx_agent_runs_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_runs_status
      ON agent_runs (status, updated_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'idx_agent_run_steps_run',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_run_steps_run
      ON agent_run_steps (run_id, step_index)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'agent_workspace_files_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_workspace_files_sync_id_unique
      ON agent_workspace_files (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'idx_agent_workspace_files_run',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_workspace_files_run
      ON agent_workspace_files (run_id, created_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentArtifactRevision,
    name: 'agent_artifact_revisions_file_revision_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS
        agent_artifact_revisions_file_revision_unique
      ON agent_artifact_revisions (workspace_file_id, revision_number)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentArtifactRevision,
    name: 'idx_agent_artifact_revisions_file',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_artifact_revisions_file
      ON agent_artifact_revisions (workspace_file_id, revision_number)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentArtifactRevision,
    name: 'idx_agent_artifact_revisions_run',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_artifact_revisions_run
      ON agent_artifact_revisions (run_id, created_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'idx_agent_run_sources_run',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_run_sources_run
      ON agent_run_sources (run_id, created_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'agent_skill_recipes_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_skill_recipes_sync_id_unique
      ON agent_skill_recipes (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentRuntime,
    name: 'idx_agent_skill_recipes_name',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_skill_recipes_name
      ON agent_skill_recipes (name)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'tool_data_conversation_idx',
    sql: '''
      CREATE INDEX IF NOT EXISTS tool_data_conversation_idx
      ON tool_data (conversation_id, category)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_messages_conversation',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_messages_conversation
      ON messages (conversation_id, created_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_attachments_message',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_attachments_message
      ON attachments (message_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_citations_message',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_citations_message
      ON citations (message_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_search_images_message',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_search_images_message
      ON search_images (message_id)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_conversations_folder',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_conversations_folder
      ON conversations (folder_id)
      WHERE folder_id IS NOT NULL AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_messages_pending_sync',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_messages_pending_sync
      ON messages (pending_sync)
      WHERE pending_sync = 1 AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_conversations_pending_sync',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_conversations_pending_sync
      ON conversations (pending_sync)
      WHERE pending_sync = 1 AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_sync_queue_processing',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_sync_queue_processing
      ON sync_queue (entity_type, created_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_cost_events_created',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_cost_events_created
      ON cost_events (created_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_cost_events_conversation',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_cost_events_conversation
      ON cost_events (conversation_sync_id)
      WHERE conversation_sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_cost_events_api_key',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_cost_events_api_key
      ON cost_events (api_key_hash, created_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.core,
    name: 'idx_cost_events_sync_id',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS idx_cost_events_sync_id
      ON cost_events (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'projects_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS projects_sync_id_unique
      ON projects (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'project_files_sync_id_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS project_files_sync_id_unique
      ON project_files (sync_id) WHERE sync_id IS NOT NULL
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'idx_projects_updated',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_projects_updated
      ON projects (updated_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'idx_project_files_project',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_project_files_project
      ON project_files (project_id, updated_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'idx_project_files_project_name',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_project_files_project_name
      ON project_files (project_id, file_name)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'idx_project_file_revisions_file',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_project_file_revisions_file
      ON project_file_revisions (project_file_id, revision_number)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.project,
    name: 'idx_conversations_project',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_conversations_project
      ON conversations (project_id)
      WHERE project_id IS NOT NULL AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'connector_accounts_account_uuid_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS connector_accounts_account_uuid_unique
      ON connector_accounts (account_uuid)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'connector_accounts_provider_account_hash_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS
        connector_accounts_provider_account_hash_unique
      ON connector_accounts (provider, provider_account_id_hash)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_accounts_provider_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_accounts_provider_status
      ON connector_accounts (provider, status, updated_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'connector_items_item_uuid_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS connector_items_item_uuid_unique
      ON connector_items (item_uuid)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'connector_items_provider_identity_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS connector_items_provider_identity_unique
      ON connector_items (account_id, item_type, provider_item_id_hash)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_items_account_type_seen',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_items_account_type_seen
      ON connector_items (account_id, item_type, last_seen_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_items_account_type_updated',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_items_account_type_updated
      ON connector_items (account_id, item_type, provider_updated_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_items_parent_hash',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_items_parent_hash
      ON connector_items (account_id, parent_provider_item_id_hash)
      WHERE parent_provider_item_id_hash IS NOT NULL AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_items_thread_hash',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_items_thread_hash
      ON connector_items (account_id, thread_provider_item_id_hash)
      WHERE thread_provider_item_id_hash IS NOT NULL AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_items_deleted',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_items_deleted
      ON connector_items (account_id, is_deleted, deleted_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'connector_sync_cursors_account_type_kind_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS
        connector_sync_cursors_account_type_kind_unique
      ON connector_sync_cursors (account_id, item_type, cursor_kind)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_sync_cursors_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_sync_cursors_status
      ON connector_sync_cursors (status, updated_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.connector,
    name: 'idx_connector_sync_cursors_account_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_connector_sync_cursors_account_status
      ON connector_sync_cursors (account_id, status, last_started_at)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'agent_memories_memory_uuid_unique',
    sql: '''
      CREATE UNIQUE INDEX IF NOT EXISTS agent_memories_memory_uuid_unique
      ON agent_memories (memory_uuid)
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'idx_agent_memories_scope',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_memories_scope
      ON agent_memories (scope, project_id, conversation_id, updated_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'idx_agent_memories_hydration',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_memories_hydration
      ON agent_memories (include_in_hydration, status, updated_at)
      WHERE is_user_visible = 1 AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'idx_agent_memories_type_status',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_memories_type_status
      ON agent_memories (type, status, updated_at)
      WHERE is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'idx_agent_memories_source_agent_run',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_memories_source_agent_run
      ON agent_memories (source_agent_run_id)
      WHERE source_agent_run_id IS NOT NULL AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'idx_agent_memories_source_project_file',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_memories_source_project_file
      ON agent_memories (source_project_file_id)
      WHERE source_project_file_id IS NOT NULL AND is_deleted = 0
    ''',
  ),
  _CustomIndexDefinition(
    group: _CustomIndexGroup.agentMemory,
    name: 'idx_agent_memories_source_workspace_file',
    sql: '''
      CREATE INDEX IF NOT EXISTS idx_agent_memories_source_workspace_file
      ON agent_memories (source_workspace_file_id)
      WHERE source_workspace_file_id IS NOT NULL AND is_deleted = 0
    ''',
  ),
];
