// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiHermesDesktopNotificationStarted = LogEvent(
  LogSubsystem.api,
  'hermes_desktop_notification',
  LogOutcome.started,
  category: LogCategory.api,
);

const apiHermesDesktopNotificationOk = LogEvent(
  LogSubsystem.api,
  'hermes_desktop_notification',
  LogOutcome.ok,
  category: LogCategory.api,
);

const apiHermesDesktopNotificationDegraded = LogEvent(
  LogSubsystem.api,
  'hermes_desktop_notification',
  LogOutcome.degraded,
  category: LogCategory.api,
);

const apiHermesDesktopNotificationFailed = LogEvent(
  LogSubsystem.api,
  'hermes_desktop_notification',
  LogOutcome.failed,
  category: LogCategory.api,
);

const apiHermesDesktopNotificationTimedOut = LogEvent(
  LogSubsystem.api,
  'hermes_desktop_notification',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiHermesDesktopNotificationObserved = LogEvent(
  LogSubsystem.api,
  'hermes_desktop_notification',
  LogOutcome.observed,
  category: LogCategory.api,
);

const hermesDesktopEvents = <LogEvent>[
  apiHermesDesktopNotificationStarted,
  apiHermesDesktopNotificationOk,
  apiHermesDesktopNotificationDegraded,
  apiHermesDesktopNotificationFailed,
  apiHermesDesktopNotificationTimedOut,
  apiHermesDesktopNotificationObserved,
];
