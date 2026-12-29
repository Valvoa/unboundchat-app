// SPDX-License-Identifier: MIT
import '../app_logger.dart' show LogCategory;
import '../log_event.dart';

const agentRuntimeStorageMetadataDegraded = LogEvent(
  LogSubsystem.agent,
  'runtime_storage_metadata',
  LogOutcome.degraded,
  category: LogCategory.agent,
);

const agentRuntimeR8Events = <LogEvent>[agentRuntimeStorageMetadataDegraded];
