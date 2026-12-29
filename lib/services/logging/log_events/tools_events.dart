// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const toolsHarnessOk = LogEvent(
  LogSubsystem.tools,
  'debug_harness',
  LogOutcome.ok,
  category: LogCategory.agent,
);
const toolsHarnessTrace = LogEvent(
  LogSubsystem.tools,
  'debug_harness',
  LogOutcome.trace,
  category: LogCategory.agent,
);
const toolsHarnessDegraded = LogEvent(
  LogSubsystem.tools,
  'debug_harness',
  LogOutcome.degraded,
  category: LogCategory.agent,
);
const toolsHarnessFailed = LogEvent(
  LogSubsystem.tools,
  'debug_harness',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const toolsHarnessBlocked = LogEvent(
  LogSubsystem.tools,
  'debug_harness',
  LogOutcome.blocked,
  category: LogCategory.agent,
);
const toolsSearchPreprocessTrace = LogEvent(
  LogSubsystem.tools,
  'search_preprocess',
  LogOutcome.trace,
  category: LogCategory.tools,
);
const toolsSearchPreprocessOk = LogEvent(
  LogSubsystem.tools,
  'search_preprocess',
  LogOutcome.ok,
  category: LogCategory.tools,
);
const toolsSearchPreprocessDegraded = LogEvent(
  LogSubsystem.tools,
  'search_preprocess',
  LogOutcome.degraded,
  category: LogCategory.tools,
);
const toolsWebSearchStarted = LogEvent(
  LogSubsystem.tools,
  'web_search',
  LogOutcome.started,
  category: LogCategory.tools,
);
const toolsWebSearchFailed = LogEvent(
  LogSubsystem.tools,
  'web_search',
  LogOutcome.failed,
  category: LogCategory.tools,
);
const toolsUrlFetchStarted = LogEvent(
  LogSubsystem.tools,
  'url_fetch',
  LogOutcome.started,
  category: LogCategory.tools,
);
const toolsUrlFetchOk = LogEvent(
  LogSubsystem.tools,
  'url_fetch',
  LogOutcome.ok,
  category: LogCategory.tools,
);
const toolsUrlFetchDegraded = LogEvent(
  LogSubsystem.tools,
  'url_fetch',
  LogOutcome.degraded,
  category: LogCategory.tools,
);
const toolsUrlFetchTimedOut = LogEvent(
  LogSubsystem.tools,
  'url_fetch',
  LogOutcome.timedOut,
  category: LogCategory.tools,
);
const toolsHarnessObserved = LogEvent(
  LogSubsystem.tools,
  'debug_harness',
  LogOutcome.observed,
  category: LogCategory.general,
);

/// A widget's geometry could not be captured for the debug inspector payload.
const toolsWidgetGeometryTrace = LogEvent(
  LogSubsystem.tools,
  'widget_geometry',
  LogOutcome.trace,
  category: LogCategory.tools,
);

/// Every event declared in this library, in declaration order.
const toolsEvents = <LogEvent>[
  toolsHarnessOk,
  toolsHarnessTrace,
  toolsHarnessDegraded,
  toolsHarnessFailed,
  toolsHarnessBlocked,
  toolsSearchPreprocessTrace,
  toolsSearchPreprocessOk,
  toolsSearchPreprocessDegraded,
  toolsWebSearchStarted,
  toolsWebSearchFailed,
  toolsUrlFetchStarted,
  toolsUrlFetchOk,
  toolsUrlFetchDegraded,
  toolsUrlFetchTimedOut,
  toolsHarnessObserved,
  toolsWidgetGeometryTrace,
];
