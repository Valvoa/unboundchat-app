// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeLearningJobStarted = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_job',
  LogOutcome.started,
  category: LogCategory.agent,
);

const agentRuntimeLearningJobOk = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_job',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentRuntimeLearningJobFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_job',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeLearningJobCancelled = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_job',
  LogOutcome.cancelled,
  category: LogCategory.agent,
);

const agentRuntimeLearningJobBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_job',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeLearningJobTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_job',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentRuntimeLearningCancelTimedOut = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_cancel',
  LogOutcome.timedOut,
  category: LogCategory.agent,
);

const agentRuntimeLearningResumeObserved = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_resume',
  LogOutcome.observed,
  category: LogCategory.agent,
);

const agentRuntimeLearningReceiptDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_receipt',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeLearningUndoOk = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_undo',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentRuntimeLearningUndoBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_learning_undo',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeCuratorRunOk = LogEvent(
  LogSubsystem.agent,
  'runtime_curator_run',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentRuntimeCuratorRunFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_curator_run',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeR5bEvents = <LogEvent>[
  agentRuntimeLearningJobStarted,
  agentRuntimeLearningJobOk,
  agentRuntimeLearningJobFailed,
  agentRuntimeLearningJobCancelled,
  agentRuntimeLearningJobBlocked,
  agentRuntimeLearningJobTimedOut,
  agentRuntimeLearningCancelTimedOut,
  agentRuntimeLearningResumeObserved,
  agentRuntimeLearningReceiptDegraded,
  agentRuntimeLearningUndoOk,
  agentRuntimeLearningUndoBlocked,
  agentRuntimeCuratorRunOk,
  agentRuntimeCuratorRunFailed,
];
