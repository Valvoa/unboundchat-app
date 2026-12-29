// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiAgentProfileStarted = LogEvent(
  LogSubsystem.api,
  'agent_profile',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiAgentProfileOk = LogEvent(
  LogSubsystem.api,
  'agent_profile',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiAgentProfileDegraded = LogEvent(
  LogSubsystem.api,
  'agent_profile',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const apiAgentProfileFailed = LogEvent(
  LogSubsystem.api,
  'agent_profile',
  LogOutcome.failed,
  category: LogCategory.api,
);
const agentProfileEvents = <LogEvent>[
  apiAgentProfileStarted,
  apiAgentProfileOk,
  apiAgentProfileDegraded,
  apiAgentProfileFailed,
];
