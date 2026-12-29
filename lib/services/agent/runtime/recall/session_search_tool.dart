// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/tool_surface.dart';
import 'session_search_service.dart';

/// Kernel executor for the model-visible `session_search` tool.
class RuntimeSessionSearchCapability implements AgentCapabilityExecutor {
  const RuntimeSessionSearchCapability(this.service, this.contexts);

  final SessionSearchService service;
  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_session_search',
    description: 'Find or read earlier conversations.',
    parameters: {'type': 'object'},
    requiredPermissionCategory: AgentPermissionCategory.historyRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final scope = contexts.lookup(call.run.id);
    if (scope == null || scope.session.conversationId == null) {
      return AgentCapabilityResult.failure(
        AppErrorCode.agentRuntimeContextMissing,
      );
    }
    if (scope.privateChat) {
      return AgentCapabilityResult.ok({
        'success': false,
        'error': 'session_search is disabled in this private chat.',
      });
    }
    call.throwIfCancelled();
    final result = await service.run(
      SessionSearchArgs.fromJson(call.arguments),
      currentConversationId: scope.session.conversationId!,
    );
    return AgentCapabilityResult.ok(result);
  }
}

/// Advertises recall only in chats that allow memory access.
class RuntimeSessionSearchToolFamily implements RuntimeToolFamily {
  const RuntimeSessionSearchToolFamily();

  @override
  String get familyId => 'recall';

  @override
  Map<String, ToolAdapter> get adapters => const {};

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => request.privateChat
      ? const []
      : [
          RuntimeToolSpec(
            name: 'session_search',
            functionSchema: schemas.functionSchema('session_search'),
            binding: const KernelDirectBinding('v2_session_search'),
            parallelClass: ToolParallelClass.parallelSafe,
            effectClass: ToolEffectClass.readOnly,
            kernelNames: const {'v2_session_search'},
            familyId: familyId,
          ),
        ];
}
