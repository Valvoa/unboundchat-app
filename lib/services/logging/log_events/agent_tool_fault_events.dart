// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

/// Counted content-free tool failures, emitted through telemetry admission.
/// Optional `producerCode` and `failureReason` use the fixed vocabularies in
/// AgentToolFaultDiagnostics; `retryExhausted` is emitted only when true.
const agentToolFaultFailed = LogEvent(
  LogSubsystem.agent,
  'tool_fault',
  LogOutcome.failed,
  category: LogCategory.agent,
);

/// All tool-fault report events.
const agentToolFaultEvents = <LogEvent>[agentToolFaultFailed];
