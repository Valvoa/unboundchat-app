// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeSessionPairingDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_session_pairing',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeSerializationDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_serialization',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeSessionWriteFailed = LogEvent(
  LogSubsystem.agent,
  'runtime_session_write',
  LogOutcome.failed,
  category: LogCategory.agent,
);

const agentRuntimeBookkeepingDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_bookkeeping',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR2aEvents = <LogEvent>[
  agentRuntimeSessionWriteFailed,
  agentRuntimeBookkeepingDegraded,
  agentRuntimeSessionPairingDegraded,
  agentRuntimeSerializationDegraded,
];
