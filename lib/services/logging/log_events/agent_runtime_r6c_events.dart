// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeExecutionOwnerObserved = LogEvent(
  LogSubsystem.agent,
  'runtime_execution_owner',
  LogOutcome.observed,
  category: LogCategory.agent,
);

const agentRuntimeCronFireFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_fire',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeCronFireCancelled = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_fire',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);

const agentRuntimeCronTickFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_tick',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeCronTickCancelled = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_tick',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);

const agentRuntimeCronTickTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_tick',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentRuntimeCronNotificationDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_notification',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeCronPlatformDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_platform',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeCronCommandBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_command',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeCronFireTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_cron_fire',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentLogExportStarted = LogEvent(
  LogSubsystem.agent,
  'log_export',
  LogOutcome.started,
  category: LogCategory.agent,
);

const agentLogExportOk = LogEvent(
  LogSubsystem.agent,
  'log_export',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentLogExportFailed = LogEvent(
  LogSubsystem.agent,
  'log_export',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentLogExportTimedOut = LogEvent(
  LogSubsystem.agent,
  'log_export',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// A bounded spill listing omitted entries; the ZIP also declares the gap.
const agentLogExportDegraded = LogEvent(
  LogSubsystem.agent,
  'log_export',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentScheduleWakeStarted = LogEvent(
  LogSubsystem.agent,
  'schedule_wake',
  LogOutcome.started,
  category: LogCategory.agent,
);

const agentScheduleWakeOk = LogEvent(
  LogSubsystem.agent,
  'schedule_wake',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentScheduleWakeFailed = LogEvent(
  LogSubsystem.agent,
  'schedule_wake',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentScheduleWakeTimedOut = LogEvent(
  LogSubsystem.agent,
  'schedule_wake',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentScheduleDeadlineDegraded = LogEvent(
  LogSubsystem.agent,
  'schedule_deadline',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR6cEvents = <LogEvent>[
  agentLogExportStarted,
  agentLogExportOk,
  agentLogExportFailed,
  agentLogExportTimedOut,
  agentLogExportDegraded,
  agentScheduleWakeStarted,
  agentScheduleWakeOk,
  agentScheduleWakeFailed,
  agentScheduleWakeTimedOut,
  agentScheduleDeadlineDegraded,
  agentRuntimeExecutionOwnerObserved,
  agentRuntimeCronFireFailed,
  agentRuntimeCronFireCancelled,
  agentRuntimeCronTickFailed,
  agentRuntimeCronTickCancelled,
  agentRuntimeCronTickTimedOut,
  agentRuntimeCronNotificationDegraded,
  agentRuntimeCronPlatformDegraded,
  agentRuntimeCronCommandBlocked,
  agentRuntimeCronFireTimedOut,
];
