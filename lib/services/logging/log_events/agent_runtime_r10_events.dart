// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Recording an agent generation cost left its settlement pending.
const agentRuntimeCostRecordDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_cost_record',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A browser action paused for user recovery.
const agentRuntimeBrowserRecoveryObserved = LogEvent(
  LogSubsystem.agent,
  'runtime_browser_recovery',
  LogOutcome.observed,
  category: LogCategory.agent,
);

/// A guarded legacy-data migration step began.
const agentRuntimeLegacyMigrationStarted = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_migration',
  LogOutcome.started,
  category: LogCategory.agent,
);

/// A legacy-data migration step did work (rows moved or a ledger step closed).
const agentRuntimeLegacyMigrationOk = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_migration',
  LogOutcome.ok,
  category: LogCategory.agent,
);

/// A legacy-data migration step waits for an earlier step to complete.
const agentRuntimeLegacyMigrationBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_migration',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

/// A legacy-data migration step failed; it is retried on the next pass.
const agentRuntimeLegacyMigrationFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_migration',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// Legacy data was retained with a terminal, content-free fallback report.
const agentRuntimeLegacyMigrationDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_migration',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Removing the retired runtime-choice preference failed.
const agentRuntimePrefCleanupDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_pref_cleanup',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Old one-shot schedule alerts were cancelled after cron import.
const agentRuntimeLegacyAlertsOk = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_alerts',
  LogOutcome.ok,
  category: LogCategory.agent,
);

/// Old schedule alert cleanup could not finish and will retry next launch.
const agentRuntimeLegacyAlertsDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_legacy_alerts',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// A saved task rule could not be parsed for display.
const agentRuntimeScheduleRuleDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_schedule_rule',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

/// Windows supplied a validated IANA zone without a current-offset guess.
const agentRuntimeScheduleZoneObserved = LogEvent(
  LogSubsystem.agent,
  'runtime_schedule_zone',
  LogOutcome.observed,
  category: LogCategory.agent,
);

/// No Linux host source supplied a usable IANA zone; schedules use UTC.
const agentRuntimeScheduleZoneDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_schedule_zone',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR10Events = <LogEvent>[
  agentRuntimeCostRecordDegraded,
  agentRuntimeBrowserRecoveryObserved,
  agentRuntimeLegacyMigrationStarted,
  agentRuntimeLegacyMigrationOk,
  agentRuntimeLegacyMigrationBlocked,
  agentRuntimeLegacyMigrationFailed,
  agentRuntimeLegacyMigrationDegraded,
  agentRuntimePrefCleanupDegraded,
  agentRuntimeLegacyAlertsOk,
  agentRuntimeLegacyAlertsDegraded,
  agentRuntimeScheduleRuleDegraded,
  agentRuntimeScheduleZoneDegraded,
  agentRuntimeScheduleZoneObserved,
];
