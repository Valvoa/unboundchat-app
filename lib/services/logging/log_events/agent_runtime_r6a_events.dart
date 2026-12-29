// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeCodeRpcDecodeDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_code_rpc_decode',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR6aEvents = <LogEvent>[agentRuntimeCodeRpcDecodeDegraded];
