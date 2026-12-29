// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentDesktopOperationStarted = LogEvent(
  LogSubsystem.agent,
  'desktop_operation',
  LogOutcome.started,
  category: LogCategory.agent,
);
const agentDesktopOperationOk = LogEvent(
  LogSubsystem.agent,
  'desktop_operation',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const agentDesktopOperationDegraded = LogEvent(
  LogSubsystem.agent,
  'desktop_operation',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const agentDesktopOperationFailed = LogEvent(
  LogSubsystem.agent,
  'desktop_operation',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentDesktopOperationTimedOut = LogEvent(
  LogSubsystem.agent,
  'desktop_operation',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);
const agentDesktopStateObserved = LogEvent(
  LogSubsystem.agent,
  'desktop_state',
  LogOutcome.observed,
  category: LogCategory.agent,
);
const agentDesktopAdmissionBlocked = LogEvent(
  LogSubsystem.agent,
  'desktop_admission',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const desktopEvents = <LogEvent>[
  agentDesktopOperationDegraded,
  agentDesktopOperationStarted,
  agentDesktopOperationOk,
  agentDesktopOperationFailed,
  agentDesktopOperationTimedOut,
  agentDesktopStateObserved,
  agentDesktopAdmissionBlocked,
];
