// SPDX-License-Identifier: MIT
import '../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../features/tasks/data/tasks_repository.dart';
import '../../../../../features/tasks/domain/task_item.dart';
import '../../contracts/run_context_registry.dart';
import 'task_list_codec.dart';

/// Exposes strict list-only batches through the existing memory-read authority.
class RuntimeTasksReadExecutor implements AgentCapabilityExecutor {
  const RuntimeTasksReadExecutor(this.repository, this.contexts);
  final TasksRepository repository;
  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_tasks_read',
    description: 'Read the saved personal task list without changing tasks.',
    requiredPermissionCategory: AgentPermissionCategory.memoryRead,
    purity: AgentCapabilityPurity.pureRead,
    costClass: AgentCapabilityCostClass.cheap,
    parameters: {
      'type': 'object',
      'additionalProperties': false,
      'properties': {
        'operations': {'type': 'array', 'minItems': 1},
      },
      'required': ['operations'],
    },
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final context = contexts.lookup(call.run.id);
    if (context == null) {
      return AgentCapabilityResult.failure('Runtime context missing.');
    }
    final raw = call.arguments['operations'];
    if (call.arguments.keys.any((key) => key != 'operations') ||
        raw is! List ||
        raw.isEmpty) {
      return AgentCapabilityResult.failure(
        'Provide list-only task operations.',
      );
    }
    // Validate the entire batch before the first repository read. A caller
    // cannot smuggle writes or extra mutation fields through read authority.
    final filters = <TaskListFilter>[];
    try {
      for (final value in raw) {
        if (value is! Map) throw const FormatException('task_list_invalid');
        filters.add(decodeRuntimeTaskList(value));
      }
      // log-hygiene: ignore reportRuntimeTaskInputRejected emits agent.runtime_task_input.blocked.
    } on FormatException catch (error) {
      reportRuntimeTaskInputRejected(error);
      return AgentCapabilityResult.failure('Invalid list-only task operation.');
    }
    void requireCurrent() {
      call.throwIfCancelled();
      call.requireRequestCurrent?.call();
      context.token.throwIfCancelled();
      if (!identical(contexts.lookup(call.run.id), context)) {
        throw const AgentCapabilityCancelledException();
      }
    }

    final listed = <Map<String, Object?>>[];
    final pages = <Map<String, Object?>>[];
    for (var index = 0; index < filters.length; index++) {
      final filter = filters[index];
      requireCurrent();
      final rows = await repository.list(
        filter: TaskListFilter(
          status: filter.status,
          after: filter.after,
          limit: filter.limit + 1,
        ),
      );
      requireCurrent();
      final page = TaskPage(
        items: rows.take(filter.limit).toList(),
        hasMore: rows.length > filter.limit,
      );
      listed.addAll(page.items.map(runtimeTaskToolJson));
      pages.add(
        runtimeTaskListResultJson(
          index,
          page,
          filter.status,
          runtimeTaskToolJson,
        ),
      );
    }
    return AgentCapabilityResult.ok({
      'success': true,
      'tasks': listed,
      'list_results': pages,
    });
  }
}

/// Keeps read and mutation results on the same public task representation.
Map<String, Object?> runtimeTaskToolJson(TaskItem item) => {
  'id': item.uuid,
  'title': item.title,
  'notes': item.notes,
  'due_at': item.allDay
      ? item.dueAt?.toIso8601String().split('T').first
      : item.dueAt?.toIso8601String(),
  'all_day': item.allDay,
  'status': item.status.name,
  'priority': item.priority.name,
  'remind_at': item.remindAt?.toIso8601String(),
};
