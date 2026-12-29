// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// A turn failed to settle within its active budget and settlement reserve.
const agentRuntimeWatchdogTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_watchdog',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

/// A turn at its time limit got a closing answer the model wrote.
const agentRuntimeClosingAnswer = LogEvent(
  LogSubsystem.agent,
  'runtime_closing_answer',
  LogOutcome.ok,
  category: LogCategory.agent,
);

/// A turn at its time limit got the short line and source links instead of
/// a model answer; `cause` names why.
const agentRuntimeClosingAnswerDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_closing_answer',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentWatchdogEvents = <LogEvent>[
  agentRuntimeWatchdogTimedOut,
  agentRuntimeClosingAnswer,
  agentRuntimeClosingAnswerDegraded,
];
