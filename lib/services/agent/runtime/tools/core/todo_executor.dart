// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:drift/drift.dart';

import '../../../../../../core/database/database.dart';
import '../../../../../../features/agent/domain/agent_capability.dart';
import '../../../../../../features/agent/domain/agent_permission.dart';
import '../../../../../../features/agent/domain/runtime/todo_item.dart';
import '../../contracts/run_context_registry.dart';
import 'todo_store.dart';

/// Persists one session's Hermes task list through the capability kernel.
class RuntimeTodoListExecutor implements AgentCapabilityExecutor {
  const RuntimeTodoListExecutor(this.database, this.contexts);
  final AppDatabase database;
  final RuntimeRunContextRegistry contexts;

  @override
  AgentCapabilityDefinition get definition => const AgentCapabilityDefinition(
    name: 'v2_todo_list',
    description: 'Track the current session task list.',
    parameters: {
      'type': 'object',
      'properties': {
        'todos': {
          'type': 'array',
          'items': {'type': 'object'},
        },
        'merge': {'type': 'boolean'},
      },
    },
    requiredPermissionCategory: AgentPermissionCategory.workspaceMetadataList,
    purity: AgentCapabilityPurity.sideEffecting,
    costClass: AgentCapabilityCostClass.cheap,
    tier: AgentCapabilityTier.agent,
  );

  @override
  Future<AgentCapabilityResult> execute(AgentCapabilityCall call) async {
    final scope = contexts.lookup(call.run.id);
    if (scope == null) {
      return const AgentCapabilityResult(
        data: {
          'error': 'Runtime context missing.',
          'error_type': 'runtime_context_missing',
        },
        error: 'Runtime context missing.',
      );
    }
    return database.transaction(() async {
      final row = await (database.select(
        database.agentSessions,
      )..where((table) => table.id.equals(scope.session.id))).getSingleOrNull();
      if (row == null) {
        return const AgentCapabilityResult(
          data: {
            'error': 'Runtime context missing.',
            'error_type': 'runtime_context_missing',
          },
          error: 'Runtime context missing.',
        );
      }
      final current = row.todoJson == null
          ? const <Object?>[]
          : jsonDecode(row.todoJson!);
      final items = current is List
          ? current
                .map(
                  (value) =>
                      TodoItem.fromJson((value as Map).cast<String, Object?>()),
                )
                .toList()
          : <TodoItem>[];
      final state = row.stateJson == null
          ? <String, Object?>{}
          : (jsonDecode(row.stateJson!) as Map).cast<String, Object?>();
      final store = RuntimeTodoStore(
        items: items,
        revision: state['todoRevision'] is int
            ? state['todoRevision'] as int
            : 0,
      );
      if (call.arguments.containsKey('todos')) {
        final raw = call.arguments['todos'];
        if (raw is! List) {
          return AgentCapabilityResult.failure('todos must be a list');
        }
        final todos = <Map<String, Object?>>[];
        for (final item in raw) {
          if (item is! Map) {
            return AgentCapabilityResult.failure(
              'todos must be a list of objects',
            );
          }
          todos.add(item.cast<String, Object?>());
        }
        store.write(todos, merge: call.arguments['merge'] == true);
        state['todoRevision'] = store.revision;
        await (database.update(
          database.agentSessions,
        )..where((table) => table.id.equals(scope.session.id))).write(
          AgentSessionsCompanion(
            todoJson: Value(
              jsonEncode(store.items.map((item) => item.toJson()).toList()),
            ),
            stateJson: Value(jsonEncode(state)),
          ),
        );
      }
      return AgentCapabilityResult.ok(store.snapshot());
    });
  }
}
