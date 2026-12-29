// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const uiStartupFailureObserved = LogEvent(
  LogSubsystem.ui,
  'startup_failure',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiStartupSlowObserved = LogEvent(
  LogSubsystem.ui,
  'startup_slow',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiStartupSlowDegraded = LogEvent(
  LogSubsystem.ui,
  'startup_slow',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiStartupRetryStarted = LogEvent(
  LogSubsystem.ui,
  'startup_retry',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiStartupRetryOk = LogEvent(
  LogSubsystem.ui,
  'startup_retry',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiStartupRetryFailed = LogEvent(
  LogSubsystem.ui,
  'startup_retry',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiStartupRetryTimedOut = LogEvent(
  LogSubsystem.ui,
  'startup_retry',
  LogOutcome.timedOut,
  category: LogCategory.ui,
);

const uiStartupRetryBlocked = LogEvent(
  LogSubsystem.ui,
  'startup_retry',
  LogOutcome.blocked,
  category: LogCategory.ui,
);

const uiStartupFreshObserved = LogEvent(
  LogSubsystem.ui,
  'startup_fresh',
  LogOutcome.observed,
  category: LogCategory.ui,
);

const uiStartupFreshCancelled = LogEvent(
  LogSubsystem.ui,
  'startup_fresh',
  LogOutcome.cancelled,
  category: LogCategory.ui,
);

const uiStartupFreshStarted = LogEvent(
  LogSubsystem.ui,
  'startup_fresh',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiStartupFreshFailed = LogEvent(
  LogSubsystem.ui,
  'startup_fresh',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiStartupCodeCopyStarted = LogEvent(
  LogSubsystem.ui,
  'startup_code_copy',
  LogOutcome.started,
  category: LogCategory.ui,
);

const uiStartupCodeCopyOk = LogEvent(
  LogSubsystem.ui,
  'startup_code_copy',
  LogOutcome.ok,
  category: LogCategory.ui,
);

const uiStartupCodeCopyFailed = LogEvent(
  LogSubsystem.ui,
  'startup_code_copy',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const uiStartupVersionDegraded = LogEvent(
  LogSubsystem.ui,
  'startup_version',
  LogOutcome.degraded,
  category: LogCategory.ui,
);

const uiStartupDatabaseFailed = LogEvent(
  LogSubsystem.ui,
  'startup_database',
  LogOutcome.failed,
  category: LogCategory.ui,
);

const startupEvents = <LogEvent>[
  uiStartupFailureObserved,
  uiStartupSlowObserved,
  uiStartupSlowDegraded,
  uiStartupRetryStarted,
  uiStartupRetryOk,
  uiStartupRetryFailed,
  uiStartupRetryTimedOut,
  uiStartupRetryBlocked,
  uiStartupFreshObserved,
  uiStartupFreshCancelled,
  uiStartupFreshStarted,
  uiStartupFreshFailed,
  uiStartupCodeCopyStarted,
  uiStartupCodeCopyOk,
  uiStartupCodeCopyFailed,
  uiStartupVersionDegraded,
  uiStartupDatabaseFailed,
];
