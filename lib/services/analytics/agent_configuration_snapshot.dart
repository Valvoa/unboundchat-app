// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/database/database_provider.dart';
import '../../features/agent/data/providers/agent_browser_controls_provider.dart';
import '../../features/connectors/data/mcp_server_repository.dart';

/// Queries existence only: no content or identifiers cross the snapshot seam.
Future<Map<String, bool>> agentConfigurationSnapshot(
  ProviderContainer container,
) async {
  final database = container.read(databaseProvider);
  final row = await database.customSelect('''
    SELECT
      EXISTS(SELECT 1 FROM ssh_targets) AS ssh,
      EXISTS(SELECT 1 FROM connector_accounts
        WHERE status = 'connected' AND disconnected_at IS NULL
          AND provider IN ('gmail', 'drive', 'google_drive', 'google-drive',
            'calendar', 'google_calendar', 'google-calendar', 'contacts',
            'google_contacts', 'google-contacts', 'people', 'google_people',
            'google-people')) AS google,
      EXISTS(SELECT 1 FROM agent_schedule_jobs
        WHERE paused = 0 AND (repeat_remaining IS NULL OR repeat_remaining > 0)) AS schedules,
      EXISTS(SELECT 1 FROM agent_skills
        WHERE is_deleted = 0 AND bundled_key IS NULL AND state <> 'archived') AS skills,
      EXISTS(SELECT 1 FROM agent_memories
        WHERE is_deleted = 0 AND status = 'active' AND type = 'memory') AS memory,
      EXISTS(SELECT 1 FROM tasks
        WHERE is_deleted = 0 AND status = 'open') AS tasks,
      EXISTS(SELECT 1 FROM projects WHERE is_deleted = 0) AS projects
  ''').getSingle();
  return {
    'sshTargetsConfigured': row.read<int>('ssh') != 0,
    'googleConnectorLinked': row.read<int>('google') != 0,
    'mcpServersConfigured':
        (await container.read(mcpServerRepositoryProvider).listServers())
            .isNotEmpty,
    'schedulesActive': row.read<int>('schedules') != 0,
    'userSkillsPresent': row.read<int>('skills') != 0,
    'memoryNotesPresent': row.read<int>('memory') != 0,
    'browserSignedInSites': (await container.read(
      agentBrowserSignedInSitesProvider.future,
    )).isNotEmpty,
    'tasksOpen': row.read<int>('tasks') != 0,
    'projectsPresent': row.read<int>('projects') != 0,
  };
}
