// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeComposerSendOk = LogEvent(
  LogSubsystem.agent,
  'runtime_composer_send',
  LogOutcome.ok,
  category: LogCategory.agent,
);

const agentRuntimeComposerSendBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_composer_send',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeComposerSendFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_composer_send',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeComposerResendBlocked = LogEvent(
  LogSubsystem.agent,
  'runtime_composer_resend',
  LogOutcome.blocked,
  category: LogCategory.agent,
);

const agentRuntimeComposerStopFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_composer_stop',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeComposerPrivateChatFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_composer_private_chat',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeR9aEvents = <LogEvent>[
  agentRuntimeComposerSendOk,
  agentRuntimeComposerSendBlocked,
  agentRuntimeComposerSendFailed,
  agentRuntimeComposerResendBlocked,
  agentRuntimeComposerStopFailed,
  agentRuntimeComposerPrivateChatFailed,
];
