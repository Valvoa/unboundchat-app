// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const syncPreferenceEditStarted = LogEvent(
  LogSubsystem.sync,
  'preference_edit',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncPreferenceEditFailed = LogEvent(
  LogSubsystem.sync,
  'preference_edit',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPreferenceEditOk = LogEvent(
  LogSubsystem.sync,
  'preference_edit',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPreferenceApplyOk = LogEvent(
  LogSubsystem.sync,
  'preference_apply',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPreferencePushStarted = LogEvent(
  LogSubsystem.sync,
  'preference_push',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncPreferencePushOk = LogEvent(
  LogSubsystem.sync,
  'preference_push',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPreferencePushFailed = LogEvent(
  LogSubsystem.sync,
  'preference_push',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPreferencePullStarted = LogEvent(
  LogSubsystem.sync,
  'preference_pull',
  LogOutcome.started,
  category: LogCategory.sync,
);
const syncPreferencePullOk = LogEvent(
  LogSubsystem.sync,
  'preference_pull',
  LogOutcome.ok,
  category: LogCategory.sync,
);
const syncPreferencePullFailed = LogEvent(
  LogSubsystem.sync,
  'preference_pull',
  LogOutcome.failed,
  category: LogCategory.sync,
);
const syncPreferenceConflictObserved = LogEvent(
  LogSubsystem.sync,
  'preference_conflict',
  LogOutcome.observed,
  category: LogCategory.sync,
);
const syncPreferenceEvents = <LogEvent>[
  syncPreferenceEditStarted,
  syncPreferenceEditFailed,
  syncPreferenceEditOk,
  syncPreferenceApplyOk,
  syncPreferencePushStarted,
  syncPreferencePushOk,
  syncPreferencePushFailed,
  syncPreferencePullStarted,
  syncPreferencePullOk,
  syncPreferencePullFailed,
  syncPreferenceConflictObserved,
];
