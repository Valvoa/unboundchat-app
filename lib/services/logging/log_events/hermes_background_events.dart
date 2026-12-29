// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const syncHermesOutboxBackgroundObserved = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_background',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncHermesBackgroundSendScheduled = LogEvent(
  LogSubsystem.sync,
  'hermes_background_schedule',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncHermesBackgroundSendStarted = LogEvent(
  LogSubsystem.sync,
  'hermes_background_send',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncHermesBackgroundSendOk = LogEvent(
  LogSubsystem.sync,
  'hermes_background_send',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncHermesBackgroundSendFailed = LogEvent(
  LogSubsystem.sync,
  'hermes_background_send',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncHermesBackgroundSendTimedOut = LogEvent(
  LogSubsystem.sync,
  'hermes_background_send',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);
const syncHermesOutboxForegroundBlocked = LogEvent(
  LogSubsystem.sync,
  'hermes_outbox_foreground',
  LogOutcome.blocked,
  category: LogCategory.sync,
);

const syncOldEpochReleaseStarted = LogEvent(
  LogSubsystem.sync,
  'old_epoch_release',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncOldEpochReleaseOk = LogEvent(
  LogSubsystem.sync,
  'old_epoch_release',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncOldEpochReleaseFailed = LogEvent(
  LogSubsystem.sync,
  'old_epoch_release',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncOldEpochReleaseTimedOut = LogEvent(
  LogSubsystem.sync,
  'old_epoch_release',
  LogOutcome.timedOut,
  category: LogCategory.sync,
);

const hermesBackgroundEvents = <LogEvent>[
  syncOldEpochReleaseStarted,
  syncOldEpochReleaseOk,
  syncOldEpochReleaseFailed,
  syncOldEpochReleaseTimedOut,

  syncHermesOutboxBackgroundObserved,
  syncHermesBackgroundSendScheduled,
  syncHermesBackgroundSendStarted,
  syncHermesBackgroundSendOk,
  syncHermesBackgroundSendFailed,
  syncHermesBackgroundSendTimedOut,
  syncHermesOutboxForegroundBlocked,
];
