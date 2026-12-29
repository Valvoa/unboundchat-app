// SPDX-License-Identifier: MIT
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/tasks/data/tasks_repository.dart';
import '../../../../../features/tasks/domain/task_item.dart';
import '../../contracts/run_context_registry.dart';
import '../../contracts/capability_gateway.dart';
import '../../contracts/tool_surface.dart';
import 'task_read_executor.dart';
import 'task_list_codec.dart';

/// Personal tasks and notifications that already use device kernel gates.
class DeviceRuntimeToolFamily implements RuntimeToolFamily {
  const DeviceRuntimeToolFamily();

  @override
  String get familyId => 'device';

  @override
  Map<String, ToolAdapter> get adapters => const {
    'tasks': TasksToolAdapter(),
    'reminder': ReminderToolAdapter(),
    'send_notification': NotificationToolAdapter(),
  };

  @override
  Future<List<RuntimeToolSpec>> tools(
    ToolSurfaceRequest request,
    ToolSchemaCatalog schemas,
  ) async => [
    RuntimeToolSpec(
      name: 'tasks',
      functionSchema: schemas.functionSchema('tasks'),
      binding: const KernelAdapterBinding('tasks'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.localWrite,
      kernelNames: const {
        'v2_tasks',
        'v2_tasks_read',
        'v2_tasks_with_notifications',
      },
      familyId: familyId,
    ),
    RuntimeToolSpec(
      name: 'send_notification',
      functionSchema: schemas.functionSchema('send_notification'),
      binding: const KernelAdapterBinding('send_notification'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.external,
      kernelNames: const {'agent_notify'},
      familyId: familyId,
    ),
    RuntimeToolSpec(
      name: 'reminder',
      functionSchema: schemas.functionSchema('reminder'),
      binding: const KernelAdapterBinding('reminder'),
      parallelClass: ToolParallelClass.barrier,
      effectClass: ToolEffectClass.external,
      kernelNames: const {
        'agent_schedule_reminder',
        'agent_list_reminders',
        'agent_cancel_reminder',
      },
      familyId: familyId,
    ),
  ];
}

/// Routes strict list intent to read authority; mixed batches remain writes.
class TasksToolAdapter implements ToolAdapter {
  const TasksToolAdapter();
  @override
  String get adapterId => 'tasks';

  PlannedKernelInvocation _call(ToolInvocationContext ctx) {
    final operations = ctx.arguments['operations'];
    final listOnly =
        operations is List &&
        operations.isNotEmpty &&
        operations.every((item) => item is Map && item['action'] == 'list');
    final explicitReminder =
        operations is List &&
        operations.any((item) => item is Map && item['remind'] == true);
    return PlannedKernelInvocation(
      listOnly
          ? 'v2_tasks_read'
          : explicitReminder
          ? 'v2_tasks_with_notifications'
          : 'v2_tasks',
      ctx.arguments,
    );
  }

  @override
  List<PlannedKernelInvocation> preview(ToolInvocationContext ctx) => [
    _call(ctx),
  ];

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final call = _call(ctx);
    return _finish(ctx, await ctx.kernel.call(call.kernelName, call.arguments));
  }

  Future<ToolExecutionOutcome> _finish(
    ToolInvocationContext ctx,
    KernelInvocationResult result,
  ) async {
    // This condition comes only from the executed native repository boundary;
    // arbitrary model arguments/error strings cannot authorize escalation.
    if (result.kernelName == 'v2_tasks' &&
        result.dispatched &&
        result.result.hasError &&
        result.result.error == taskNotificationAuthorityRequired &&
        result.result.data['error_type'] == taskNotificationAuthorityRequired) {
      return ToolExecutionOutcome.fromKernel(
        await ctx.kernel.call('v2_tasks_with_notifications', ctx.arguments),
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
  }) async => _finish(ctx, pausedResult);
}

/// Maps the short Hermes-style reminder action to the existing executors.
class ReminderToolAdapter implements ToolAdapter {
  const ReminderToolAdapter();

  @override
  String get adapterId => 'reminder';

  PlannedKernelInvocation? _call(ToolInvocationContext ctx) =>
      switch (ctx.arguments['action']) {
        'create' => PlannedKernelInvocation(
          'agent_schedule_reminder',
          {...ctx.arguments, 'body': ctx.arguments['body'] ?? ''}
            ..remove('action'),
        ),
        'list' => const PlannedKernelInvocation('agent_list_reminders', {}),
        'cancel' => PlannedKernelInvocation('agent_cancel_reminder', {
          'reminder_id': ctx.arguments['reminder_id'],
        }),
        _ => null,
      };

  @override
  List<PlannedKernelInvocation>? preview(ToolInvocationContext ctx) {
    final call = _call(ctx);
    return call == null ? null : [call];
  }

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async {
    final call = _call(ctx);
    if (call == null) {
      return ToolExecutionOutcome.error('Invalid reminder action.');
    }
    return ToolExecutionOutcome.fromKernel(
      await ctx.kernel.call(call.kernelName, call.arguments),
    );
  }

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => ToolExecutionOutcome.fromKernel(pausedResult);
}

/// Supplies the body required by the existing notification executor.
class NotificationToolAdapter implements ToolAdapter {
  const NotificationToolAdapter();
  @override
  String get adapterId => 'send_notification';

  Map<String, Object?> _args(ToolInvocationContext ctx) => {
    ...ctx.arguments,
    'body': ctx.arguments['body'] ?? '',
  };

  @override
  List<PlannedKernelInvocation> preview(ToolInvocationContext ctx) => [
    PlannedKernelInvocation('agent_notify', _args(ctx)),
  ];

  @override
  Future<ToolExecutionOutcome> execute(ToolInvocationContext ctx) async =>
      ToolExecutionOutcome.fromKernel(
        await ctx.kernel.call('agent_notify', _args(ctx)),
      );

  @override
  Future<ToolExecutionOutcome> completeAfterRestart(
    ToolInvocationContext ctx, {
    required int pausedInvocationIndex,
    required KernelInvocationResult pausedResult,
    required List<Map<String, Object?>> earlierInvocationResults,
  }) async => ToolExecutionOutcome.fromKernel(pausedResult);
}

/// Applies an agent task batch only after every operation validates.
class RuntimeTasksExecutor implements AgentCapabilityExecutor {
  const RuntimeTasksExecutor(this.repository, this.contexts)
    : _allowNotificationEffects = false;

  /// Uses compound task-write and device-notification permission admission.
  const RuntimeTasksExecutor.withNotifications(this.repository, this.contexts)
    : _allowNotificationEffects = true;

  final bool _allowNotificationEffects;
  final TasksRepository repository;
  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => AgentCapabilityDefinition(
    name: _allowNotificationEffects
        ? 'v2_tasks_with_notifications'
        : 'v2_tasks',
    description: 'Manage the saved personal task list.',
    requiredPermissionCategory: AgentPermissionCategory.memoryWrite,
    requiredPermissionCategories: _allowNotificationEffects
        ? const [
            AgentPermissionCategory.memoryWrite,
            AgentPermissionCategory.deviceNotification,
          ]
        : null,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'properties': {
        'operations': {
          'type': 'array',
          'items': {'type': 'object'},
        },
      },
      'required': ['operations'],
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    if (contexts.lookup(call.run.id) == null) {
      return AgentCapabilityResult.failure('Runtime context missing.');
    }
    final raw = call.arguments['operations'];
    if (raw is! List || raw.isEmpty) {
      return AgentCapabilityResult.failure('Provide task operations.');
    }
    final operations = <TaskOperation>[];

    try {
      for (final value in raw) {
        if (value is! Map) throw const FormatException('task_action_invalid');
        final item = value.cast<String, Object?>();
        if (item['action'] == 'list') {
          operations.add(TaskList(filter: decodeRuntimeTaskList(item)));
          continue;
        }
        final dateOnly = isDateOnlyTaskDue(item['due_at'] as String?);
        final allDay = dateOnly
            ? true
            : item['all_day'] as bool? ??
                  (item['due_at'] == null ? null : false);
        final due = item['due_at'] is String
            ? DateTime.parse(item['due_at'] as String)
            : null;
        if (item['remind'] == true && due == null) {
          throw const FormatException('due_at_required_for_reminder');
        }
        final priority = item['priority'] is String
            ? TaskPriority.values.byName(item['priority'] as String)
            : TaskPriority.medium;
        final id = item['id'] as String?;
        if (item['action'] == 'update' &&
            !{
              'title',
              'notes',
              'due_at',
              'all_day',
              'priority',
              'remind',
            }.any(item.containsKey)) {
          throw const FormatException('task_update_fields_required');
        }
        operations.add(switch (item['action']) {
          'create' => TaskCreate(
            title: item['title'] as String,
            notes: item['notes'] as String?,
            dueAt: due,
            allDay: allDay ?? false,
            priority: priority,
            remindAt: item['remind'] == true ? due : null,
          ),
          'update' => TaskUpdate(
            uuid: id ?? (throw const FormatException('task_id_required')),
            title: item['title'] as String?,
            notes: item['notes'] as String?,
            dueAt: due,
            allDay: allDay,
            priority: item['priority'] == null ? null : priority,
            remindAt: item['remind'] == true ? due : null,
            clearRemind: item['remind'] == false,
          ),
          'complete' => TaskComplete(
            id ?? (throw const FormatException('task_id_required')),
          ),
          'delete' => TaskDelete(
            id ?? (throw const FormatException('task_id_required')),
          ),
          _ => throw const FormatException('task_action_invalid'),
        });
      }
      // log-hygiene: ignore reportRuntimeTaskInputRejected emits agent.runtime_task_input.blocked.
    } on FormatException catch (error) {
      reportRuntimeTaskInputRejected(error);
      return AgentCapabilityResult.failure(error.message);
      // log-hygiene: ignore reportRuntimeTaskInputRejected emits agent.runtime_task_input.blocked.
    } on TypeError catch (error) {
      reportRuntimeTaskInputRejected(error);
      return AgentCapabilityResult.failure('Invalid task fields.');
    }
    final result = await repository.apply(
      operations,
      actor: TaskActor.agent,
      sourceConversationId: call.run.conversationId,
      allowNotificationEffects: _allowNotificationEffects,
    );
    if (!result.success && result.error == taskNotificationAuthorityRequired) {
      return const AgentCapabilityResult(
        error: taskNotificationAuthorityRequired,
        data: {'error_type': taskNotificationAuthorityRequired},
      );
    }
    return AgentCapabilityResult.ok({
      'success': result.success,
      'tasks': [
        for (final list in result.lists)
          ...list.page.items.map(runtimeTaskToolJson),
        ...result.changed.map(runtimeTaskToolJson),
      ],
      'list_results': [
        for (final list in result.lists)
          runtimeTaskListResultJson(
            list.operationIndex,
            list.page,
            (operations[list.operationIndex] as TaskList).filter.status,
            runtimeTaskToolJson,
          ),
      ],
      if (result.error != null) 'error': result.error,
      if (result.failedIndex != null) 'failed_index': result.failedIndex,
    });
  }
}
