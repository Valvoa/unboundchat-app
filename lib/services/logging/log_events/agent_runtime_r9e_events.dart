// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Saving a Settings → Agent switch (memory, user profile, learning) failed.
const agentRuntimeSettingsPersistFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_persist',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Saving a per-chat runtime setting (private chat, permission mode) failed.
const agentRuntimeSettingsChatPersistFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_chat_persist',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Reading the agent identity document (`/home/SOUL.md`) failed.
const agentRuntimeSettingsSoulLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_soul_load',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Saving or removing the agent identity document failed.
const agentRuntimeSettingsSoulSaveFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_soul_save',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Saving the developer "Agent runtime v2" override failed.
const agentRuntimeSettingsFlagPersistFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_flag_persist',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Per-chat stored-settings load: Started.
const agentRuntimeSettingsChatLoadStarted = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_chat_load',
  LogOutcome.started,
  category: LogCategory.agent,
);

/// Per-chat stored-settings load: Ok.
const agentRuntimeSettingsChatLoadOk = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_chat_load',
  LogOutcome.ok,
  category: LogCategory.agent,
);

/// Per-chat stored-settings load: Degraded.
const agentRuntimeSettingsChatLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_chat_load',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Per-chat stored-settings load: TimedOut.
const agentRuntimeSettingsChatLoadTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_chat_load',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// Identity persistence: Started.
const agentRuntimeSettingsSoulSaveStarted = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_soul_save',
  LogOutcome.started,
  category: LogCategory.agent,
);

/// Identity persistence: Ok.
const agentRuntimeSettingsSoulSaveOk = LogEvent(
  LogSubsystem.agent,
  'runtime_settings_soul_save',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentRuntimeR9eEvents = <LogEvent>[
  agentRuntimeSettingsSoulSaveStarted,
  agentRuntimeSettingsSoulSaveOk,

  agentRuntimeSettingsChatLoadStarted,
  agentRuntimeSettingsChatLoadOk,
  agentRuntimeSettingsChatLoadDegraded,
  agentRuntimeSettingsChatLoadTimedOut,

  agentRuntimeSettingsPersistFailed,
  agentRuntimeSettingsChatPersistFailed,
  agentRuntimeSettingsSoulLoadDegraded,
  agentRuntimeSettingsSoulSaveFailed,
  agentRuntimeSettingsFlagPersistFailed,
];
