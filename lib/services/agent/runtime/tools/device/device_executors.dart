// SPDX-License-Identifier: MIT
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/tasks/data/tasks_providers.dart';
import '../runtime_v2_executors.dart';
import 'device_tool_family.dart';
import 'task_read_executor.dart';

/// Supplies separate read and write authority for the saved task list.
List<AgentCapabilityExecutor> buildDeviceRuntimeV2Executors(
  RuntimeV2ExecutorDeps deps,
) => [
  RuntimeTasksExecutor(deps.ref.watch(tasksRepositoryProvider), deps.contexts),
  RuntimeTasksExecutor.withNotifications(
    deps.ref.watch(tasksRepositoryProvider),
    deps.contexts,
  ),
  RuntimeTasksReadExecutor(
    deps.ref.watch(tasksRepositoryProvider),
    deps.contexts,
  ),
];
