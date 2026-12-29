// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiAddCodeStarted = LogEvent(
  LogSubsystem.api,
  'add_code',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiAddCodeOk = LogEvent(
  LogSubsystem.api,
  'add_code',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiAddCodeObserved = LogEvent(
  LogSubsystem.api,
  'add_code',
  LogOutcome.observed,
  category: LogCategory.api,
);
const apiAddCodeBlocked = LogEvent(
  LogSubsystem.api,
  'add_code',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const apiAddCodeDegraded = LogEvent(
  LogSubsystem.api,
  'add_code',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const apiAddCodeTimedOut = LogEvent(
  LogSubsystem.api,
  'add_code',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiAddCodeReopenObserved = LogEvent(
  LogSubsystem.api,
  'add_code_reopen',
  LogOutcome.observed,
  category: LogCategory.api,
);

const addCodeEvents = <LogEvent>[
  apiAddCodeReopenObserved,
  apiAddCodeStarted,
  apiAddCodeOk,
  apiAddCodeObserved,
  apiAddCodeBlocked,
  apiAddCodeDegraded,
  apiAddCodeTimedOut,
];
