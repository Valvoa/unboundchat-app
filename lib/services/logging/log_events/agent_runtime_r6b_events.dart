// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeDelegationChildFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_delegation_child',
  LogOutcome.failed,
  category: LogCategory.agent,
);
const agentRuntimeDelegationSchemaDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_delegation_schema',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR6bEvents = <LogEvent>[
  agentRuntimeDelegationChildFailed,
  agentRuntimeDelegationSchemaDegraded,
];
