// SPDX-License-Identifier: MIT
import 'package:uuid/uuid.dart';

import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/tool_surface.dart';
import '../contracts/turn_types.dart';
import 'delegation_runner.dart';

/// Advertises Hermes' synchronous delegation through the kernel boundary.
class DelegationRuntimeToolFamily implements RuntimeToolFamily {
  const DelegationRuntimeToolFamily();
  @override
  String get familyId => 'delegation';
  @override
  Map<String, ToolAdapter> get adapters => const {};
  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    RuntimeToolSpec(
      name: 'delegate_task',
      functionSchema: schemas.functionSchema(
        'delegate_task',
        dynamicContext: const {
          'max_concurrent_children': 3,
          'maxConcurrentChildren': 3,
          'max_iterations': 50,
        },
      ),
      binding: const KernelDirectBinding('v2_delegate_task'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.external,
      kernelNames: const {'v2_delegate_task'},
      familyId: familyId,
    ),
  ];
}

/// Resolves the parent scope and returns only child self-reports.
class RuntimeDelegateTaskExecutor implements AgentCapabilityExecutor {
  const RuntimeDelegateTaskExecutor(
    this.contexts,
    this.loadRunner, {
    this.loadRunnerForTurn,
  });
  final RuntimeRunContextRegistry contexts;

  /// Resolves the runtime graph when a call arrives, avoiding a provider cycle.
  final Future<DelegationRunner> Function() loadRunner;
  final Future<DelegationRunner> Function(RuntimeTurnScope)? loadRunnerForTurn;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_delegate_task',
    description: 'Run isolated child tasks and return their summaries.',
    parameters: {
      'type': 'object',
      'properties': {
        'tasks': {
          'type': 'array',
          'items': {'type': 'object'},
        },
        'goal': {'type': 'string'},
        'context': {'type': 'string'},
      },
    },
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.expensive,
    tier: AgentCapabilityTier.agent,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final parent = contexts.lookup(call.run.id);
    if (parent == null) {
      return AgentCapabilityResult.failure('Runtime context missing.');
    }
    final List<DelegationTask> tasks;
    try {
      tasks = DelegationTask.decode(call.arguments);
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeDelegationSchemaDegraded,
        fields: {
          'phase': LogValue.token('task_decode'),
          'errorRuntimeType': LogValue.errorType(error),
        },
      );
      // Decoder messages name schema fields only; never echo child content.
      return AgentCapabilityResult.failure(
        'Invalid delegated tasks: ${error.message}',
      );
    }
    final runner = await (loadRunnerForTurn?.call(parent) ?? loadRunner());
    final results = await runner.run(
      parent: parent,
      delegateCallId: const Uuid().v4(),
      tasks: tasks,
    );
    return AgentCapabilityResult.ok({
      'results': results.map((result) => result.toJson()).toList(),
    });
  }
}
