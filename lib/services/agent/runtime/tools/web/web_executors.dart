// SPDX-License-Identifier: MIT
import '../../../../../features/agent/domain/agent_capability.dart';
import '../runtime_v2_executors.dart';
import '../../../code/agent_code_sandbox.dart';
import 'web_extract_executor.dart';
import 'web_search_executor.dart';

/// Executors for URLs that require one kernel permission check each.
List<AgentCapabilityExecutor> buildWebRuntimeV2Executors(
  RuntimeV2ExecutorDeps deps,
) => [
  RuntimeWebExtractExecutor(
    contexts: deps.contexts,
    files: deps.files,
    sandbox: deps.ref.read(agentCodeSandboxProvider),
  ),
  RuntimeWebSearchExecutor(),
];
