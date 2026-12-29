// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeActivityResumeFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_activity_resume',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeActivityResumeBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_activity_resume',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeActivityReceiptUndoFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_activity_receipt_undo',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeActivityReceiptApproveFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_activity_receipt_approve',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeActivityQuestionSubmitFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_activity_question_submit',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeR9bEvents = <LogEvent>[
  agentRuntimeActivityResumeFailed,
  agentRuntimeActivityResumeBlocked,
  agentRuntimeActivityReceiptUndoFailed,
  agentRuntimeActivityReceiptApproveFailed,
  agentRuntimeActivityQuestionSubmitFailed,
];
