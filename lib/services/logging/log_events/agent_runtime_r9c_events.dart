// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// A section of the runtime v2 Assistant hub could not load.
const agentRuntimeHubLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_load',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Setting the default, editing, resetting or deleting a personality failed.
const agentRuntimeHubPersonalityFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_personality',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Adding, editing or removing a MEMORY or USER entry from the hub failed.
const agentRuntimeHubMemoryWriteFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_memory_write',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Approving or discarding a staged memory proposal failed.
const agentRuntimeHubProposalFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_proposal',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Pin, adopt, archive, restore, rollback or export of a skill failed.
const agentRuntimeHubSkillActionFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_skill_action',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Importing a skill package from a file, folder or address failed.
const agentRuntimeHubSkillImportFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_skill_import',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// An Undo offered by a hub toast failed.
const agentRuntimeHubUndoFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_undo',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Archived legacy memories were deleted from the hub, one or all of them.
const agentRuntimeHubArchiveDeleteOk = LogEvent(
  LogSubsystem.agent,
  'runtime_hub_archive_delete',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentRuntimeR9cEvents = <LogEvent>[
  agentRuntimeHubLoadDegraded,
  agentRuntimeHubPersonalityFailed,
  agentRuntimeHubMemoryWriteFailed,
  agentRuntimeHubProposalFailed,
  agentRuntimeHubSkillActionFailed,
  agentRuntimeHubSkillImportFailed,
  agentRuntimeHubUndoFailed,
  agentRuntimeHubArchiveDeleteOk,
];
