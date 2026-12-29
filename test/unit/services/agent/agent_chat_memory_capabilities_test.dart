// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_store_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/memory_store/memory_store.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_settings.dart';
import 'package:unboundchat/features/agent/domain/runtime/turn_event.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/session_store.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/memory/memory_tool.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/device_tool_family.dart';

import '../../../helpers/test_data_builders.dart';
import '../../../helpers/test_database.dart';

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;
}

class _MemorySession extends Fake implements AgentSessionRecord {
  _MemorySession(this.conversationId);
  @override
  final int? conversationId;
}

class _MemoryTurn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _MemoryTurn(this.session);
  @override
  final AgentSessionRecord session;
  @override
  bool get privateChat => false;
  @override
  AgentRuntimeSettings get settings => const AgentRuntimeSettings();
  @override
  final MemoryBatchApplier memoryApplier = MemoryBatchApplier();
  @override
  TurnKind get kind => TurnKind.live;
  @override
  bool get attended => true;
}

void main() {
  test('v2 memory writes round-trip through kernel.execute', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final runs = AgentRunRepository(db);
    final run = await runs.createRun(
      query: 'Remember',
      title: 'Remember',
      runType: 'agent_v2',
      conversationId: conversation.id,
      metadata: {
        agentPermissionsMetadataKey: const AgentPermissionState(
          grants: {AgentPermissionCategory.memoryWrite},
        ).toJson(),
      },
    );
    final repository = DriftMemoryRepository(db);
    final executor = RuntimeMemoryCapability(
      repository,
      InMemoryRuntimeRunContextRegistry()
        ..bind(run.id, _MemoryTurn(_MemorySession(conversation.id))),
    );
    final kernel = AgentCapabilityKernel(
      [executor],
      runRepository: runs,
      permissionService: AgentPermissionService(runs),
    );
    Future<AgentCapabilityResult> invoke(Map<String, dynamic> args) =>
        kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'v2_memory',
            arguments: args,
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
          ),
        );

    final added = await invoke({
      'target': 'memory',
      'action': 'add',
      'content': 'Prefers concise answers',
    });
    expect(added.data['success'], isTrue);
    expect(await runs.getSteps(run.id), isNotEmpty);
    expect((await repository.loadState()).memoryEntries, [
      'Prefers concise answers',
    ]);
    final replaced = await invoke({
      'target': 'memory',
      'action': 'replace',
      'old_text': 'Prefers concise answers',
      'content': 'Prefers short answers',
    });
    expect(replaced.data['success'], isTrue);
    expect((await repository.loadState()).memoryEntries, [
      'Prefers short answers',
    ]);
    final removed = await invoke({
      'target': 'memory',
      'action': 'remove',
      'old_text': 'Prefers short answers',
    });
    expect(removed.data['success'], isTrue);
    expect((await repository.loadState()).memoryEntries, isEmpty);
  });

  test('v2 tasks create, list, complete and delete a saved task', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final conversation = await insertTestConversation(db);
    final run = await AgentRunRepository(db).createRun(
      query: 'Tasks',
      title: 'Tasks',
      runType: 'agent_v2',
      conversationId: conversation.id,
    );
    final contexts = InMemoryRuntimeRunContextRegistry()..bind(run.id, _Turn());
    final repository = DriftTasksRepository(db);
    final executor = RuntimeTasksExecutor(repository, contexts);

    Future<AgentCapabilityResult> invoke(
      List<Map<String, Object?>> operations,
    ) => executor.execute(
      AgentCapabilityCall(
        run: run,
        name: 'v2_tasks',
        arguments: {'operations': operations},
        executionScope: null,
      ),
    );

    final created = await invoke([
      {'action': 'create', 'title': 'Buy milk', 'notes': 'Corner store'},
    ]);
    expect(created.hasError, isFalse);
    expect(created.data['success'], isTrue);
    final id = ((created.data['tasks'] as List).single as Map)['id'] as String;
    expect(
      (await repository.list()).single.sourceConversationId,
      conversation.id,
    );

    final listed = await invoke([
      {'action': 'list'},
    ]);
    final task = (listed.data['tasks'] as List).single as Map;
    expect(task['id'], id);
    expect(task['title'], 'Buy milk');
    expect(task['notes'], 'Corner store');
    expect(task['status'], 'open');

    final completed = await invoke([
      {'action': 'complete', 'id': id},
    ]);
    expect(completed.data['success'], isTrue);
    expect((await repository.list()).single.status.name, 'done');
    final active = await invoke([
      {'action': 'list'},
    ]);
    expect(active.data['tasks'], isEmpty);
    final done = await invoke([
      {'action': 'list', 'status': 'completed'},
    ]);
    expect((done.data['tasks'] as List).single['id'], id);

    final removed = await invoke([
      {'action': 'delete', 'id': id},
    ]);
    expect(removed.data['success'], isTrue);
    expect(await repository.list(), isEmpty);
  });

  test(
    'v2 task update changes title and notes without losing identity',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await insertTestConversation(db);
      final run = await AgentRunRepository(db).createRun(
        query: 'Tasks',
        title: 'Tasks',
        runType: 'agent_v2',
        conversationId: conversation.id,
      );
      final repository = DriftTasksRepository(db);
      final executor = RuntimeTasksExecutor(
        repository,
        InMemoryRuntimeRunContextRegistry()..bind(run.id, _Turn()),
      );
      Future<AgentCapabilityResult> invoke(Map<String, Object?> operation) =>
          executor.execute(
            AgentCapabilityCall(
              run: run,
              name: 'v2_tasks',
              arguments: {
                'operations': [operation],
              },
              executionScope: null,
            ),
          );

      final created = await invoke({'action': 'create', 'title': 'Old'});
      final id =
          ((created.data['tasks'] as List).single as Map)['id'] as String;
      final updated = await invoke({
        'action': 'update',
        'id': id,
        'title': 'New',
        'notes': 'details',
      });
      expect(updated.data['success'], isTrue);
      expect((await repository.list()).single.uuid, id);
      expect((await repository.list()).single.title, 'New');
      expect((await repository.list()).single.notes, 'details');

      final empty = await invoke({'action': 'update', 'id': id});
      expect(empty.hasError, isTrue);
      expect((await repository.list()).single.title, 'New');

      final dated = await invoke({
        'action': 'update',
        'id': id,
        'due_at': '2030-10-01T09:00:00+02:00',
        'remind': false,
      });
      expect(dated.data['success'], isTrue);
      expect(
        (await repository.list()).single.dueAt?.toUtc(),
        DateTime.utc(2030, 10, 1, 7),
      );
      expect((await repository.list()).single.remindAt, isNull);
    },
  );

  test(
    'authorized compound task remains saved when reminder scheduling is unavailable',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await runs.createRun(
        query: 'Reminder',
        title: 'Reminder',
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: const AgentPermissionState(
            grants: {
              AgentPermissionCategory.memoryWrite,
              AgentPermissionCategory.deviceNotification,
            },
          ).toJson(),
        },
      );
      final repository = DriftTasksRepository(db);
      final executor = RuntimeTasksExecutor.withNotifications(
        repository,
        InMemoryRuntimeRunContextRegistry()..bind(run.id, _Turn()),
      );
      final kernel = AgentCapabilityKernel(
        [executor],
        runRepository: runs,
        permissionService: AgentPermissionService(runs),
      );
      final due = DateTime.now().toUtc().add(const Duration(days: 1));
      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'v2_tasks_with_notifications',
          arguments: {
            'operations': [
              {
                'action': 'create',
                'title': 'Call the dentist',
                'due_at': due.toIso8601String(),
                'remind': true,
              },
            ],
          },
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: {'v2_tasks_with_notifications'},
          ),
        ),
      );
      expect(result.data['success'], isTrue);
      final task = (await repository.list()).single;
      expect(task.title, 'Call the dentist');
      expect(
        task.remindAt?.toUtc(),
        due.subtract(
          Duration(
            microseconds: due.microsecond,
            milliseconds: due.millisecond,
          ),
        ),
      );
      expect(task.dueAt?.toUtc(), task.remindAt?.toUtc());
      expect(result.data['error'], 'task_reminder_unavailable');
    },
  );

  test(
    'authorized compound task update stays saved when reminder is unavailable',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await runs.createRun(
        query: 'Reminder',
        title: 'Reminder',
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: const AgentPermissionState(
            grants: {
              AgentPermissionCategory.memoryWrite,
              AgentPermissionCategory.deviceNotification,
            },
          ).toJson(),
        },
      );
      final repository = DriftTasksRepository(db);
      final executor = RuntimeTasksExecutor.withNotifications(
        repository,
        InMemoryRuntimeRunContextRegistry()..bind(run.id, _Turn()),
      );
      final kernel = AgentCapabilityKernel(
        [executor],
        runRepository: runs,
        permissionService: AgentPermissionService(runs),
      );
      Future<AgentCapabilityResult> invoke(Map<String, Object?> operation) =>
          kernel.execute(
            AgentCapabilityCall(
              run: run,
              name: 'v2_tasks_with_notifications',
              arguments: {
                'operations': [operation],
              },
              executionScope: AgentCapabilityExecutionScope(
                runtimeTier: AgentCapabilityTier.agent,
                advertisedCapabilityNames: {'v2_tasks_with_notifications'},
              ),
            ),
          );

      final created = await invoke({'action': 'create', 'title': 'Old'});
      final id =
          ((created.data['tasks'] as List).single as Map)['id'] as String;
      final due = DateTime.now().toUtc().add(const Duration(days: 1));
      final updated = await invoke({
        'action': 'update',
        'id': id,
        'title': 'Call the dentist',
        'due_at': due.toIso8601String(),
        'remind': true,
      });

      expect(updated.data['success'], isTrue);
      expect(updated.data['error'], 'task_reminder_unavailable');
      final task = (await repository.list()).single;
      expect(task.uuid, id);
      expect(task.title, 'Call the dentist');
      expect(
        task.remindAt?.toUtc(),
        due.subtract(
          Duration(
            microseconds: due.microsecond,
            milliseconds: due.millisecond,
          ),
        ),
      );
      expect(task.dueAt?.toUtc(), task.remindAt?.toUtc());
    },
  );
  test(
    'ordinary task authority refuses reminder effects and rolls back the whole batch',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final runs = AgentRunRepository(db);
      final run = await runs.createRun(
        query: 'Ordinary task',
        title: 'Ordinary task',
        runType: 'agent_v2',
        metadata: {
          agentPermissionsMetadataKey: const AgentPermissionState(
            grants: {AgentPermissionCategory.memoryWrite},
            denials: {AgentPermissionCategory.deviceNotification},
          ).toJson(),
        },
      );
      final repository = DriftTasksRepository(db);
      final executor = RuntimeTasksExecutor(
        repository,
        InMemoryRuntimeRunContextRegistry()..bind(run.id, _Turn()),
      );
      final kernel = AgentCapabilityKernel(
        [executor],
        runRepository: runs,
        permissionService: AgentPermissionService(runs),
      );
      Future<AgentCapabilityResult> invoke(
        List<Map<String, Object?>> operations,
      ) => kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'v2_tasks',
          arguments: {'operations': operations},
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: {'v2_tasks'},
          ),
        ),
      );
      final due = DateTime.now().toUtc().add(const Duration(days: 1));
      final rejected = await invoke([
        {'action': 'create', 'title': 'Must roll back'},
        {
          'action': 'create',
          'title': 'Needs notification authority',
          'due_at': due.toIso8601String(),
          'remind': true,
        },
      ]);
      expect(rejected.hasError, true);
      expect(rejected.error, taskNotificationAuthorityRequired);
      expect(rejected.data['error_type'], taskNotificationAuthorityRequired);
      expect(await db.select(db.tasks).get(), isEmpty);
      final plain = await invoke([
        {'action': 'create', 'title': 'Ordinary task saved'},
      ]);
      expect(plain.data['success'], true);
      final before = (await db.select(db.tasks).get()).single.toJson();
      final id = ((plain.data['tasks'] as List).single as Map)['id'];
      final update = await invoke([
        {
          'action': 'update',
          'id': id,
          'title': 'Must remain unchanged',
          'due_at': due.toIso8601String(),
          'remind': true,
        },
      ]);
      expect(update.error, taskNotificationAuthorityRequired);
      expect(update.data['error_type'], taskNotificationAuthorityRequired);
      expect((await db.select(db.tasks).get()).single.toJson(), before);
    },
  );
}
