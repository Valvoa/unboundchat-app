// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const apiAgentCredentialsStarted = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.started,
  category: LogCategory.api,
);
const apiAgentCredentialsOk = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.ok,
  category: LogCategory.api,
);
const apiAgentCredentialsDegraded = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.degraded,
  category: LogCategory.api,
);
const apiAgentCredentialsFailed = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.failed,
  category: LogCategory.api,
);
const apiAgentCredentialsBlocked = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.blocked,
  category: LogCategory.api,
);
const apiAgentCredentialsTimedOut = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.timedOut,
  category: LogCategory.api,
);

const apiAgentCredentialsCancelled = LogEvent(
  LogSubsystem.api,
  'agent_credentials',
  LogOutcome.cancelled,
  category: LogCategory.api,
);

const agentCredentialsEvents = <LogEvent>[
  apiAgentCredentialsStarted,
  apiAgentCredentialsOk,
  apiAgentCredentialsFailed,
  apiAgentCredentialsBlocked,
  apiAgentCredentialsDegraded,
  apiAgentCredentialsTimedOut,
  apiAgentCredentialsCancelled,
];
