// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Saving a change on the Tasks screen (add, edit, complete, delete) failed.
const agentRuntimeTasksSaveFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_tasks_save',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// The Tasks screen could not read the saved tasks.
const agentRuntimeTasksListDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_tasks_list',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A Projects screen action (create, rename, delete, move a chat) failed.
const agentRuntimeProjectsActionFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_projects_action',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// The Projects screen could not read a project, its chats or its counts.
const agentRuntimeProjectsListDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_projects_list',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Reading a project's instructions (`/project/AGENTS.md`) failed.
const agentRuntimeProjectInstructionsLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_project_instructions_load',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Saving or removing a project's instructions failed.
const agentRuntimeProjectInstructionsSaveFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_project_instructions_save',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Reading a project's skills under `/project/.skills` failed.
const agentRuntimeProjectSkillsLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_project_skills_load',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A workspace folder listing (project files or Home) could not be read.
const agentRuntimeWorkspaceBrowseDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_workspace_browse',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A file action in a workspace browser (upload, rename, move, delete,
/// restore, share) failed.
const agentRuntimeWorkspaceFileActionFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_workspace_file_action',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// A workspace file or revision could not be read for its preview.
const agentRuntimeWorkspacePreviewDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_workspace_preview',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// The task tool rejected invalid input before repository access.
const agentRuntimeTaskInputBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_task_input',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeR9dEvents = <LogEvent>[
  agentRuntimeTaskInputBlocked,
  agentRuntimeTasksSaveFailed,
  agentRuntimeTasksListDegraded,
  agentRuntimeProjectsActionFailed,
  agentRuntimeProjectsListDegraded,
  agentRuntimeProjectInstructionsLoadDegraded,
  agentRuntimeProjectInstructionsSaveFailed,
  agentRuntimeProjectSkillsLoadDegraded,
  agentRuntimeWorkspaceBrowseDegraded,
  agentRuntimeWorkspaceFileActionFailed,
  agentRuntimeWorkspacePreviewDegraded,
];
