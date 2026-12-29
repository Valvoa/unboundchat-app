// SPDX-License-Identifier: MIT
import '../../../../features/agent/data/repositories/agent_memory_store_repository.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../../features/agent/domain/memory_store/memory_store.dart';
import '../../../../features/agent/domain/runtime/turn_event.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/tool_surface.dart';
import '../learning/review_receipts.dart';

/// Kernel capability for Hermes' `memory` tool. Its turn scope carries both
/// the per-turn failure counter and the switches frozen for this turn.
class RuntimeMemoryCapability implements AgentCapabilityExecutor {
  const RuntimeMemoryCapability(this.repository, this.contexts);

  final MemoryRepository repository;
  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_memory',
    description: 'Update the bounded memory or user profile store.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.memoryWrite,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final scope = contexts.lookup(call.run.id);
    if (scope == null) {
      return AgentCapabilityResult.ok({
        'success': false,
        'error_code': 'tool_state_invalid',
        'error': 'Memory turn context is unavailable.',
      });
    }
    if (scope.privateChat) {
      return AgentCapabilityResult.ok({
        'success': false,
        'error_code': 'permission_denied',
        'policy_denied': true,
        'error': 'Memory is disabled in this private chat.',
      });
    }
    MemoryToolRequest request;
    try {
      request = MemoryToolRequest.fromJson(call.arguments);
      // log-hygiene: ignore error is returned in the tool response
    } on FormatException catch (error) {
      return AgentCapabilityResult.ok({
        'success': false,
        'error_code': 'arguments_invalid',
        'error': error.message,
      });
    }
    final enabled = request.target == HermesMemoryTarget.memory
        ? scope.settings.memoryEnabled
        : scope.settings.userProfileEnabled;
    if (!enabled) {
      final label = request.target == HermesMemoryTarget.memory
          ? 'MEMORY.md'
          : 'USER.md';
      return AgentCapabilityResult.ok({
        'success': false,
        'error_code': 'permission_denied',
        'policy_denied': true,
        'error': 'Built-in $label writes are disabled in memory config.',
        'target': request.target.name,
      });
    }
    Future<MemoryWriteOutcome> commit() => repository.apply(
      request,
      applier: scope.memoryApplier,
      actor: scope.kind == TurnKind.review
          ? (scope.attended
                ? MemoryWriteActor.explicitReview
                : MemoryWriteActor.backgroundReview)
          : MemoryWriteActor.foregroundAgent,
      runId: call.run.id,
      conversationId: scope.session.conversationId,
    );
    final applier = scope.memoryApplier;
    final result = applier is RecordingMemoryBatchApplier
        ? await applier.recordCommit(commit)
        : await commit();
    return AgentCapabilityResult.ok(result.response);
  }
}

/// Advertises Hermes' memory tool when at least one store is enabled.
class RuntimeMemoryToolFamily implements RuntimeToolFamily {
  const RuntimeMemoryToolFamily();

  @override
  String get familyId => 'memory';

  @override
  Map<String, ToolAdapter> get adapters => const {};

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async {
    if (request.privateChat ||
        (!request.memoryEnabled && !request.userProfileEnabled)) {
      return const [];
    }
    final schema = schemas.functionSchema('memory');
    final enabledTargets = [
      if (request.memoryEnabled) 'memory',
      if (request.userProfileEnabled) 'user',
    ];
    if (enabledTargets.length == 1) {
      final function = Map<String, Object?>.from(schema['function'] as Map);
      final parameters = Map<String, Object?>.from(
        function['parameters'] as Map,
      );
      final properties = Map<String, Object?>.from(
        parameters['properties'] as Map,
      );
      final target = Map<String, Object?>.from(properties['target'] as Map);
      target['enum'] = enabledTargets;
      target['description'] = enabledTargets.single == 'memory'
          ? "The enabled built-in store: 'memory' for personal notes."
          : "The enabled built-in store: 'user' for user profile.";
      properties['target'] = target;
      parameters['properties'] = properties;
      function['parameters'] = parameters;
      function['description'] = (function['description'] as String).replaceFirst(
        "TARGETS: 'user' = who the user is (name, role, preferences, style). 'memory' = your notes (environment, conventions, tool quirks, lessons).",
        enabledTargets.single == 'memory'
            ? "TARGET: only 'memory' is enabled for personal notes (environment, conventions, tool quirks, lessons)."
            : "TARGET: only 'user' is enabled for user profile facts (name, role, preferences, style).",
      );
      schema['function'] = function;
    }
    return [
      RuntimeToolSpec(
        name: 'memory',
        functionSchema: schema,
        binding: const KernelDirectBinding('v2_memory'),
        parallelClass: ToolParallelClass.barrier,
        effectClass: ToolEffectClass.localWrite,
        kernelNames: const {'v2_memory'},
        familyId: familyId,
      ),
    ];
  }
}
