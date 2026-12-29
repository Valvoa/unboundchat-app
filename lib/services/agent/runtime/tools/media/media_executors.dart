// SPDX-License-Identifier: MIT
import '../../../../../features/agent/domain/agent_capability.dart';
import '../runtime_v2_executors.dart';
import 'vision_executor.dart';

/// Separate URL and mount gates for images shown to the main model.
List<AgentCapabilityExecutor> buildMediaRuntimeV2Executors(
  RuntimeV2ExecutorDeps deps,
) => [
  RuntimeVisionFileExecutor(contexts: deps.contexts, files: deps.files),
  RuntimeVisionFileExecutor(
    contexts: deps.contexts,
    files: deps.files,
    project: true,
  ),
  RuntimeVisionUrlExecutor(deps.contexts),
  RuntimeVisionDataExecutor(deps.contexts),
];
