// SPDX-License-Identifier: MIT
import '../../../../core/errors/exceptions.dart';
import '../../../../features/agent/domain/agent_capability.dart';
import '../../../../features/agent/domain/agent_permission.dart';
import '../../../logging/app_logger.dart';
import '../../../logging/log_events.dart';
import '../../../logging/log_fields.dart';
import '../contracts/run_context_registry.dart';
import '../contracts/tool_surface.dart';
import 'schedule_engine.dart';

/// Advertises the shipped Hermes `cronjob` schema through the kernel gate.
class CronToolFamily implements RuntimeToolFamily {
  const CronToolFamily();

  @override
  String get familyId => 'cron';

  @override
  Map<String, ToolAdapter> get adapters => const {};

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    RuntimeToolSpec(
      name: 'cronjob',
      functionSchema: schemas.functionSchema('cronjob'),
      binding: const KernelDirectBinding('v2_cronjob_manage'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.localWrite,
      kernelNames: const {'v2_cronjob_manage'},
      familyId: familyId,
    ),
  ];
}

/// Runs one cronjob command only for a currently bound runtime turn.
class CronJobCapability implements AgentCapabilityExecutor {
  const CronJobCapability(this.engine, this.contexts);
  final ScheduleEngine engine;
  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => capabilityDefinition;

  /// Kernel metadata is available before the asynchronous scheduler starts.
  static const capabilityDefinition = AgentCapabilityDefinition(
    name: 'v2_cronjob_manage',
    description: 'Manage scheduled agent jobs on this device.',
    parameters: {
      'type': 'object',
      'properties': {
        'action': {'type': 'string'},
        'job_id': {'type': 'string'},
        'prompt': {'type': 'string'},
        'schedule': {'type': 'string'},
        'name': {'type': 'string'},
        'repeat': {'type': 'integer'},
        'skills': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'script': {'type': 'string'},
        'no_agent': {'type': 'boolean'},
        'pinned': {'type': 'boolean'},
        'paused': {'type': 'boolean'},
        'paused_reason': {'type': 'string'},
        'attach_to_session': {'type': 'boolean'},
        'continuity': {'type': 'boolean'},
        'context_from': {
          'type': 'array',
          'items': {'type': 'string'},
        },
        'enabled_toolsets': {
          'type': 'array',
          'items': {'type': 'string'},
        },
      },
      'required': ['action'],
    },
    requiredPermissionCategory: AgentPermissionCategory.deviceNotification,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    tier: AgentCapabilityTier.agent,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final turn = contexts.lookup(call.run.id);
    if (turn == null) {
      return const AgentCapabilityResult(
        data: {
          'error': 'Runtime context missing.',
          'error_type': 'runtime_context_missing',
        },
        error: 'Runtime context missing.',
      );
    }
    final action = call.arguments['action'];
    if (action is! String) {
      return AgentCapabilityResult.failure('action is required');
    }
    try {
      final result = await engine.manage(
        CronJobCommand(action, call.arguments.cast<String, Object?>()),
        origin: turn,
      );
      return AgentCapabilityResult.ok(result);
    } on FormatException catch (error) {
      AppLogger.instance.event(
        LogEvents.agentRuntimeCronCommandBlocked,
        fields: {
          'phase': LogValue.token('validate'),
          'errorCode': LogValue.errorCode(AppErrorCode.agentCronInvalidCommand),
        },
      );
      return AgentCapabilityResult.failure(error.message);
    }
  }
}
