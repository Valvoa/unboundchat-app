// SPDX-License-Identifier: MIT
import 'dart:convert';

import '../../../../../../features/agent/domain/runtime/session_message.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';

/// The always-available planning and question tools.
class CoreRuntimeToolFamily implements RuntimeToolFamily {
  const CoreRuntimeToolFamily();
  @override
  String get familyId => 'core';
  @override
  Map<String, ToolAdapter> get adapters => const {
    'clarify': ClarifyToolAdapter(),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    RuntimeToolSpec(
      name: 'todo_list',
      functionSchema: schemas.functionSchema('todo_list'),
      binding: const KernelDirectBinding('v2_todo_list'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.localWrite,
      kernelNames: const {'v2_todo_list'},
      familyId: familyId,
    ),
    RuntimeToolSpec(
      name: 'clarify',
      functionSchema: schemas.functionSchema('clarify'),
      binding: const KernelAdapterBinding('clarify'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.external,
      kernelNames: const {'agent_ask_user'},
      familyId: familyId,
    ),
  ];
}

/// Keeps Hermes' batch and legacy question shapes through the kernel gate.
class ClarifyToolAdapter implements ToolAdapter {
  const ClarifyToolAdapter();
  @override
  String get adapterId => 'clarify';

  Map<String, Object?> _arguments(ToolInvocationContext ctx) {
    final raw = ctx.arguments;
    final questions = raw['questions'];
    if (questions is List && questions.isNotEmpty) {
      return {'questions': questions};
    }
    return {
      'question': raw['question'],
      if (raw['choices'] != null) 'choices': raw['choices'],
      if (raw['multi_select'] != null) 'multi_select': raw['multi_select'],
    };
  }

  @override
  List<PlannedKernelInvocation> preview(ToolInvocationContext ctx) => [
    PlannedKernelInvocation('agent_ask_user', _arguments(ctx)),
  ];

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async =>
      _format(await ctx.kernel.call('agent_ask_user', _arguments(ctx)));

  ToolExecutionOutcome _format(KernelInvocationResult result) {
    final data = result.result.data;
    if (data['responses'] is List) {
      return ToolExecutionOutcome(
        content: jsonEncode({'responses': data['responses']}),
        outcome: SessionToolOutcome.ok,
        effect: SessionEffect.executed,
      );
    }
    return ToolExecutionOutcome.fromKernel(result);
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => _format(pausedResult);
}
