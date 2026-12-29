// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/tools/core/todo_executor.dart';

class _Database extends Mock implements AppDatabase {}

void main() {
  test('missing run context fails closed before any database work', () async {
    final db = _Database();
    final now = DateTime.utc(2026, 9, 27);
    final run = AgentRun(
      id: 17,
      title: 'Test',
      query: 'Test',
      runType: 'agent_v2',
      status: AgentRunStatus.running,
      createdAt: now,
      updatedAt: now,
      localRevision: 0,
      pendingSync: false,
      isDeleted: false,
    );
    final result =
        await RuntimeTodoListExecutor(
          db,
          InMemoryRuntimeRunContextRegistry(),
        ).execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_todo_list',
            arguments: const {},
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: const {'v2_todo_list'},
            ),
          ),
        );
    expect(result.hasError, isTrue);
    expect(result.data['error_type'], 'runtime_context_missing');
    verifyZeroInteractions(db);
  });
}
