// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../core/database/database_provider.dart';
import 'agent_tool_fault.dart';
import 'agent_trace.dart';
import 'drift_agent_trace_reader.dart';
import 'drift_agent_trace_store.dart';
import 'model_fault_forwarding.dart';

/// Builds the database-bound writer used by the contract provider.
AgentTraceWriter createDriftAgentTraceWriter(Ref ref) {
  final writer = DriftAgentTraceStore(ref.watch(databaseProvider));
  ref.onDispose(() => unawaited(writer.flush()));
  return ModelFaultForwardingWriter(
    writer,
    () => ref.read(agentToolFaultSinkProvider),
  );
}

/// Builds a reader for the current encrypted account partition.
AgentTraceReader createDriftAgentTraceReader(Ref ref) =>
    DriftAgentTraceReader(ref.watch(databaseProvider));
