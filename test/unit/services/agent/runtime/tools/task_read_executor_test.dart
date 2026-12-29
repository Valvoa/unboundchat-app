// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:convert';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/task_list_codec.dart';
import '../../../../../helpers/test_database.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_labels.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/services/agent/agent_run_lifecycle.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/device_tool_family.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/task_read_executor.dart';

class _Run extends Fake implements AgentRun {
  @override
  int get id => 1;
  @override
  int get conversationId => 1;
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  @override
  final token = AgentRunCancellationToken(runId: 1, syncId: 'read-test');
}

class _State extends Fake implements ToolAdapterState {}

class _Repository extends Fake implements TasksRepository {
  final filters = <TaskListFilter>[];
  Completer<void>? gate;
  int writes = 0;
  List<TaskOperation>? captured;
  @override
  Future<List<TaskItem>> list({
    TaskListFilter filter = const TaskListFilter(),
  }) async {
    filters.add(filter);
    await gate?.future;
    return [];
  }

  @override
  Future<TaskBatchOutcome> apply(
    List<TaskOperation> operations, {
    required TaskActor actor,
    int? sourceConversationId,
    bool allowNotificationEffects = true,
  }) async {
    writes++;
    captured = operations;
    return const TaskBatchOutcome(success: true, changed: []);
  }
}

class _Kernel implements KernelInvoker {
  final calls = <String>[];
  @override
  AgentPermissionDecision preview(String name, Map<String, Object?> args) =>
      AgentPermissionDecision.allow;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    calls.add(name);
    return KernelInvocationResult(
      kernelName: name,
      result: AgentCapabilityResult.ok({}),
      purity: name == 'v2_tasks_read'
          ? AgentCapabilityPurity.pureRead
          : AgentCapabilityPurity.sideEffecting,
      dispatched: true,
    );
  }
}

void main() {
  late _Repository repository;
  late _Turn turn;
  late InMemoryRuntimeRunContextRegistry contexts;
  late RuntimeTasksReadExecutor executor;
  setUp(() {
    repository = _Repository();
    turn = _Turn();
    contexts = InMemoryRuntimeRunContextRegistry()..bind(1, turn);
    executor = RuntimeTasksReadExecutor(repository, contexts);
  });
  AgentCapabilityCall call(Map<String, dynamic> arguments) =>
      AgentCapabilityCall(
        run: _Run(),
        name: 'v2_tasks_read',
        arguments: arguments,
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {'v2_tasks_read'},
        ),
      );

  test('mixed list snapshots follow mutations in request order', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repo = DriftTasksRepository(db);
    final created = await repo.apply([
      const TaskCreate(title: 'X'),
    ], actor: TaskActor.agent);
    final id = created.changed.single.uuid;
    final result = await RuntimeTasksExecutor(repo, contexts).execute(
      call({
        'operations': [
          {'action': 'list'},
          {'action': 'complete', 'id': id},
          {'action': 'list'},
          {'action': 'list', 'status': 'completed'},
        ],
      }),
    );
    final tasks = (result.data['tasks'] as List).cast<Map>();
    expect(tasks.where((item) => item['status'] == 'open'), hasLength(1));
    final pages = (result.data['list_results'] as List).cast<Map>();
    expect(pages.map((page) => page['operation_index']), [0, 2, 3]);
    expect(pages[1]['tasks'], isEmpty);
    expect((pages[2]['tasks'] as List).single['id'], id);
  });

  test('agent can discover task 101 through bounded continuation', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final repo = DriftTasksRepository(db);
    await repo.apply(
      List.generate(101, (i) => TaskCreate(title: 'Task $i')),
      actor: TaskActor.agent,
    );
    final reader = RuntimeTasksReadExecutor(repo, contexts);
    final first = await reader.execute(
      call({
        'operations': [
          {'action': 'list'},
        ],
      }),
    );
    expect(first.data['tasks'], hasLength(100));
    final page = (first.data['list_results'] as List).single as Map;
    expect(page['has_more'], true);
    final second = await reader.execute(
      call({
        'operations': [
          {'action': 'list', 'cursor': page['next_cursor']},
        ],
      }),
    );
    expect(second.hasError, false);
    expect(second.data['tasks'], hasLength(1));
    final ids = [
      ...first.data['tasks'] as List,
      ...second.data['tasks'] as List,
    ].map((item) => item['id']).toSet();
    expect(ids, hasLength(101));
    expect(
      ((second.data['list_results'] as List).single as Map)['has_more'],
      false,
    );
  });

  test(
    'invalid pagination is rejected and logged before any batch I/O',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final now = DateTime.utc(2026);
      final cursor = encodeRuntimeTaskCursor(
        TaskCursor(
          id: 1,
          dueAt: null,
          allDay: false,
          priority: TaskPriority.none,
          completedAt: null,
          updatedAt: now,
          createdAt: now,
        ),
        TaskStatus.open,
      );
      final validFields =
          jsonDecode(utf8.decode(base64Url.decode(cursor))) as Map;
      final invalidCursors = <Object?>[
        null,
        4,
        '',
        'PRIVATE_CURSOR_SENTINEL',
        'x' * 2049,
        base64Url.encode(utf8.encode('{}')),
        base64Url.encode(utf8.encode('[]')),
        for (final patch in <Map<String, Object?>>[
          {'created': 8640000000000001},
          {'v': 2},
          {'v': 1.0},
          {'id': 0},
          {'due': 'PRIVATE_DATE'},
          {'all_day': 1},
          {'priority': 'urgent'},
          {'unexpected': true},
          {'updated': null},
        ])
          base64Url.encode(utf8.encode(jsonEncode({...validFields, ...patch}))),
      ];
      final invalid = <Map<String, Object?>>[
        for (final value in [0, 101, 1.5, '2', null])
          {'action': 'list', 'limit': value},
        for (final value in invalidCursors) {'action': 'list', 'cursor': value},
        {'action': 'list', 'cursor': cursor, 'status': 'completed'},
        {'action': 'list', 'cursor': cursor, 'status': 'all'},
      ];
      for (final operation in invalid) {
        expect(
          (await executor.execute(
            call({
              'operations': [
                {'action': 'list'},
                operation,
              ],
            }),
          )).hasError,
          true,
        );
        expect(
          (await RuntimeTasksExecutor(repository, contexts).execute(
            call({
              'operations': [
                {'action': 'create', 'title': 'Never saved'},
                operation,
              ],
            }),
          )).hasError,
          true,
        );
      }
      expect(repository.filters, isEmpty);
      expect(repository.writes, 0);
      expect(
        lines.where(
          (line) => line.contains('agent.runtime_task_input.blocked'),
        ),
        hasLength(invalid.length * 2),
      );
      expect(lines.join(), isNot(contains('PRIVATE_CURSOR_SENTINEL')));
      expect(lines.join(), contains('operation_invalid_argument'));
    },
  );

  test(
    'mixed batch rollback discards snapshots and preserves operation indices',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      final repo = DriftTasksRepository(db);
      final result = await RuntimeTasksExecutor(repo, contexts).execute(
        call({
          'operations': [
            {'action': 'create', 'title': 'Rollback'},
            {'action': 'list'},
            {'action': 'complete', 'id': 'missing'},
          ],
        }),
      );
      expect(result.data['success'], false);
      expect(result.data['failed_index'], 2);
      expect(result.data['tasks'], isEmpty);
      expect(result.data['list_results'], isEmpty);
      expect(await repo.list(), isEmpty);
    },
  );

  for (final status in ['open', 'completed', 'all']) {
    test(
      'read and mixed pagination traverse $status with deleted boundary',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        final repo = DriftTasksRepository(db);
        final created = await repo.apply(
          List.generate(
            7,
            (i) => TaskCreate(
              title: 'Task $i',
              dueAt: i.isEven ? DateTime.utc(2027, 1, i + 1) : null,
              allDay: i.isEven,
              priority: TaskPriority.values[i % 4],
            ),
          ),
          actor: TaskActor.agent,
        );
        if (status == 'completed') {
          await repo.apply(
            created.changed.map((task) => TaskComplete(task.uuid)).toList(),
            actor: TaskActor.agent,
          );
        }
        final reader = RuntimeTasksReadExecutor(repo, contexts);
        final writer = RuntimeTasksExecutor(repo, contexts);
        final expected = await repo.list(
          filter: TaskListFilter(
            status: status == 'all'
                ? null
                : status == 'completed'
                ? TaskStatus.done
                : TaskStatus.open,
          ),
        );
        final ids = <String>[];
        String? cursor;
        for (var pageIndex = 0; pageIndex < 4; pageIndex++) {
          final request = call({
            'operations': [
              {
                'action': 'list',
                'status': status,
                'limit': 2,
                'cursor': ?cursor,
              },
            ],
          });
          final result = pageIndex.isEven
              ? await reader.execute(request)
              : await writer.execute(request);
          expect(result.hasError, false);
          final page = (result.data['list_results'] as List).single as Map;
          final tasks = (page['tasks'] as List).cast<Map>();
          ids.addAll(tasks.map((task) => task['id'] as String));
          cursor = page['next_cursor'] as String?;
          if (pageIndex == 0) {
            await repo.apply([TaskDelete(ids.last)], actor: TaskActor.agent);
          }
          if (page['has_more'] == false) {
            expect(cursor, isNull);
            break;
          }
          expect(cursor, isNotNull);
        }
        expect(ids, expected.map((task) => task.uuid).toList());
      },
    );
  }

  test(
    'runtime date-only create and update preserve calendar-day intent',
    () async {
      final writer = RuntimeTasksExecutor(repository, contexts);
      for (final action in ['create', 'update']) {
        for (final due in ['2026-10-16', '2026-10-16T09:00:00+02:00']) {
          final result = await writer.execute(
            call({
              'operations': [
                {
                  'action': action,
                  'id': 'task',
                  'title': 'Pay invoices',
                  'due_at': due,
                },
              ],
            }),
          );
          expect(result.hasError, false);
          final op = repository.captured!.single;
          final allDay = switch (op) {
            TaskCreate() => op.allDay,
            TaskUpdate() => op.allDay,
            _ => null,
          };
          expect(allDay, due == '2026-10-16');
        }
      }
    },
  );

  test(
    'task read-back returns a date for all-day and a timestamp for timed',
    () {
      final due = DateTime(2026, 10, 16);
      for (final allDay in [true, false]) {
        final json = runtimeTaskToolJson(
          TaskItem(
            id: 1,
            uuid: 'task',
            title: 'Pay invoices',
            dueAt: due,
            allDay: allDay,
            createdAt: due,
            updatedAt: due,
          ),
        );
        expect(json['all_day'], allDay);
        expect(json['due_at'], allDay ? '2026-10-16' : due.toIso8601String());
      }
    },
  );

  testWidgets('runtime date-only task has no clock and is due through Friday', (
    tester,
  ) async {
    final writer = RuntimeTasksExecutor(repository, contexts);
    await writer.execute(
      call({
        'operations': [
          {'action': 'create', 'title': 'Pay invoices', 'due_at': '2026-10-16'},
        ],
      }),
    );
    final created = repository.captured!.single as TaskCreate;
    final now = DateTime(2026, 10, 16, 23, 59);
    final task = TaskItem(
      id: 1,
      uuid: 'task',
      title: created.title,
      dueAt: created.dueAt,
      allDay: created.allDay,
      createdAt: now,
      updatedAt: now,
    );
    expect(isTaskOverdue(task, now), false);
    expect(isTaskOverdue(task, DateTime(2026, 10, 17)), true);
    await tester.pumpWidget(
      MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Builder(
          builder: (context) => Text(taskDueLabel(context, task, now)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Today'), findsOneWidget);
    expect(find.textContaining('00:00'), findsNothing);
  });

  test(
    'explicit all_day is accepted for creation and flag-only updates',
    () async {
      final writer = RuntimeTasksExecutor(repository, contexts);
      await writer.execute(
        call({
          'operations': [
            {
              'action': 'create',
              'title': 'Pay invoices',
              'due_at': '2026-10-16T09:00:00+02:00',
              'all_day': true,
            },
          ],
        }),
      );
      expect((repository.captured!.single as TaskCreate).allDay, true);
      final result = await writer.execute(
        call({
          'operations': [
            {'action': 'update', 'id': 'task', 'all_day': true},
          ],
        }),
      );
      expect(result.hasError, false);
      expect((repository.captured!.single as TaskUpdate).allDay, true);
      expect((repository.captured!.single as TaskUpdate).dueAt, isNull);
    },
  );

  test('static read authority is memoryRead and pureRead', () {
    expect(
      executor.definition.requiredPermissionCategory,
      AgentPermissionCategory.memoryRead,
    );
    expect(executor.definition.purity, AgentCapabilityPurity.pureRead);
  });
  test('all validation precedes any repository read or mutation', () async {
    for (final arguments in <Map<String, dynamic>>[
      {},
      {'operations': []},
      {
        'operations': [null],
      },
      {
        'operations': [
          {'action': 'list'},
          {'action': 'create', 'title': 'forbidden'},
        ],
      },
      {
        'operations': [
          {'action': 'list'},
          {'action': 'unknown'},
        ],
      },
      {
        'operations': [
          {'action': 'list', 'id': 'forbidden'},
        ],
      },
      {
        'operations': [
          {'action': 'list', 'status': null},
        ],
      },
      {
        'operations': [
          {'action': 'list', 'status': 'invalid'},
        ],
      },
      {
        'operations': [
          {'action': 'list'},
        ],
        'other': true,
      },
    ]) {
      expect((await executor.execute(call(arguments))).hasError, true);
    }
    expect(repository.filters, isEmpty);
    expect(repository.writes, 0);
  });
  test('valid statuses preserve ordering and never call apply', () async {
    final result = await executor.execute(
      call({
        'operations': [
          {'action': 'list'},
          {'action': 'list', 'status': 'completed'},
          {'action': 'list', 'status': 'all'},
        ],
      }),
    );
    expect(result.hasError, false);
    expect(repository.filters.map((filter) => filter.status), [
      TaskStatus.open,
      TaskStatus.done,
      null,
    ]);
    expect(repository.writes, 0);
  });
  test('Stop during held read prevents late successful content', () async {
    repository.gate = Completer<void>();
    final reading = executor.execute(
      call({
        'operations': [
          {'action': 'list'},
        ],
      }),
    );
    final rejected = expectLater(
      reading,
      throwsA(isA<AgentRunCancelledException>()),
    );
    await Future<void>.delayed(Duration.zero);
    turn.token.cancel();
    repository.gate!.complete();
    await rejected;
    expect(repository.writes, 0);
  });
  test(
    'context replacement during held read prevents old-owner success',
    () async {
      repository.gate = Completer<void>();
      final reading = executor.execute(
        call({
          'operations': [
            {'action': 'list'},
          ],
        }),
      );
      final rejected = expectLater(
        reading,
        throwsA(isA<AgentCapabilityCancelledException>()),
      );
      await Future<void>.delayed(Duration.zero);
      contexts.bind(1, _Turn());
      repository.gate!.complete();
      await rejected;
    },
  );
  test(
    'adapter routes only all-list batches to read; mixed and unknown stay write',
    () async {
      const adapter = TasksToolAdapter();
      final kernel = _Kernel();
      for (final operations in [
        [
          {'action': 'list'},
        ],
        [
          {'action': 'list', 'status': 'all'},
          {'action': 'list'},
        ],
        [
          {'action': 'list'},
          {'action': 'complete', 'id': 'task'},
        ],
        [
          {'action': 'unknown'},
        ],
        <Object?>[],
      ]) {
        final context = ToolInvocationContext(
          toolCallId: 'task-call',
          toolName: 'tasks',
          arguments: {'operations': operations},
          rawArguments: '{}',
          turn: turn,
          kernel: kernel,
          state: _State(),
        );
        expect(
          adapter.preview(context).single.kernelName,
          operations.isNotEmpty &&
                  operations.every(
                    (item) => item is Map && item['action'] == 'list',
                  )
              ? 'v2_tasks_read'
              : 'v2_tasks',
        );
        await adapter.execute(context);
      }
      expect(kernel.calls, [
        'v2_tasks_read',
        'v2_tasks_read',
        'v2_tasks',
        'v2_tasks',
        'v2_tasks',
      ]);
    },
  );
}
