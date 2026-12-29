// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiBootAdmissionStarted = LogEvent(
  LogSubsystem.api,
  'boot_admission',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiBootAdmissionOk = LogEvent(
  LogSubsystem.api,
  'boot_admission',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiBootAdmissionFailed = LogEvent(
  LogSubsystem.api,
  'boot_admission',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiBootMailboxFailed = LogEvent(
  LogSubsystem.api,
  'boot_mailbox',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiBootCleanupFailed = LogEvent(
  LogSubsystem.api,
  'boot_cleanup',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiBootCleanupTimedOut = LogEvent(
  LogSubsystem.api,
  'boot_cleanup',
  LogOutcome.timedOut,
  category: LogCategory.api,
);
const bootAdmissionEvents = <LogEvent>[
  apiBootCleanupFailed,
  apiBootCleanupTimedOut,
  apiBootMailboxFailed,
  apiBootAdmissionStarted,
  apiBootAdmissionOk,
  apiBootAdmissionFailed,
];
