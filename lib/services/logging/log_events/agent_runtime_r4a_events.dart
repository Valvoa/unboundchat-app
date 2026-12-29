// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeMemorySettingsLoadDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_memory_settings_load',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR4aEvents = <LogEvent>[
  agentRuntimeMemorySettingsLoadDegraded,
];
