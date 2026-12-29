// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';

import '../../../../helpers/test_database.dart';

TasksCompanion _task(
  int index, {
  String? title,
  DateTime? due,
  DateTime? completed,
}) {
  final created = DateTime.utc(2026, 1, 1).add(Duration(minutes: index));
  return TasksCompanion.insert(
    taskUuid: '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
    title: title ?? 'Task $index',
    dueAt: Value(taskDueForStorage(due, true)),
    allDay: Value(due != null),
    status: Value(completed == null ? 'open' : 'done'),
    completedAt: Value(completed),
    createdAt: Value(created),
    updatedAt: Value(completed ?? created),
  );
}

void main() {
  test(
    'task query cutoff retains due work ahead of 500 undated tasks',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final now = DateTime(2026, 10, 1, 12);
      await db.batch((batch) {
        batch.insertAll(db.tasks, [
          for (var i = 0; i < 500; i++) _task(i),
          _task(500, title: 'Due today', due: localDay(now)),
        ]);
      });
      final rows = await DriftTasksRepository(
        db,
      ).list(filter: const TaskListFilter(status: TaskStatus.open, limit: 500));
      expect(rows.length, 500);
      expect(todayTaskCount(rows, now), 1);
      expect(
        taskSections(
          view: TasksView.today,
          open: rows,
          done: [],
          now: now,
        ).single.tasks.single.title,
        'Due today',
      );
    },
  );

  test('task query cutoff starts with the newest completion', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final completed = DateTime.utc(2026, 10, 1);
    await db.batch((batch) {
      batch.insertAll(db.tasks, [
        for (var i = 0; i < 501; i++)
          _task(i, completed: completed.add(Duration(minutes: i))),
      ]);
    });
    final rows = await DriftTasksRepository(
      db,
    ).list(filter: const TaskListFilter(status: TaskStatus.done, limit: 500));
    expect(rows.length, 500);
    expect(rows.first.title, 'Task 500');
    expect(rows.last.title, 'Task 1');
  });

  test(
    'completed pages reach older work across equal completion times',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final completed = DateTime.utc(2026, 10, 1);
      await db.batch((batch) {
        batch.insertAll(db.tasks, [
          for (var i = 0; i < 1250; i++)
            _task(i, completed: completed.add(Duration(minutes: i ~/ 50))),
        ]);
      });
      final repository = DriftTasksRepository(db);
      final seen = <String>{};
      final titles = <String>[];
      TaskCursor? after;
      while (true) {
        final page = await repository
            .watchPage(
              filter: TaskListFilter(
                status: TaskStatus.done,
                limit: 37,
                after: after,
              ),
            )
            .first;
        expect(page.items.length, lessThanOrEqualTo(37));
        for (final task in page.items) {
          expect(seen.add(task.uuid), isTrue);
          titles.add(task.title);
        }
        if (!page.hasMore) break;
        after = page.next;
      }
      expect(titles, [for (var i = 1249; i >= 0; i--) 'Task $i']);
      expect(
        await repository
            .watchCount(filter: const TaskListFilter(status: TaskStatus.done))
            .first,
        1250,
      );
    },
  );

  const titles = [
    'quota 50% complete',
    'quota 500 complete',
    'path a_b ready',
    'path axb ready',
    r'path C:\draft\file',
    r'mixed a\_%🙂 東京',
    'mixed aXYP🙂 東京',
  ];
  const cases = {
    '50%': 'quota 50% complete',
    'a_b': 'path a_b ready',
    r'C:\draft\file': r'path C:\draft\file',
    r'a\_%': r'mixed a\_%🙂 東京',
    'QUOTA 50%': 'quota 50% complete',
    '東京': r'mixed a\_%🙂 東京',
  };
  for (final entry in cases.entries) {
    test('task title search matches literal ${entry.key}', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.batch((batch) {
        batch.insertAll(db.tasks, [
          for (var i = 0; i < titles.length; i++) _task(i, title: titles[i]),
        ]);
      });
      final rows = await DriftTasksRepository(
        db,
      ).list(filter: TaskListFilter(query: entry.key));
      expect(rows.map((task) => task.title), [
        entry.value,
        if (entry.key == '東京') 'mixed aXYP🙂 東京',
      ]);
    });
  }
  test(
    'task pages reach every one of 1250 tasks with a complete badge count',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final day = DateTime(2026, 10, 1);
      await db.batch(
        (batch) => batch.insertAll(db.tasks, [
          for (var i = 0; i < 1250; i++) _task(i, due: day),
        ]),
      );
      final repository = DriftTasksRepository(db);
      final seen = <String>{};
      TaskCursor? after;
      while (true) {
        final page = await repository
            .watchPage(
              filter: taskViewFilter(TasksView.today, day, after: after),
            )
            .first;
        expect(page.items.length, lessThanOrEqualTo(50));
        for (final task in page.items) {
          expect(seen.add(task.uuid), isTrue);
        }
        if (!page.hasMore) break;
        after = page.next;
      }
      expect(seen.length, 1250);
      expect(
        await repository
            .watchCount(filter: taskViewFilter(TasksView.today, day))
            .first,
        1250,
      );
    },
  );

  test(
    'task view filters precede the cutoff and include upcoming undated work',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final day = DateTime(2026, 10, 1);
      final tomorrow = DateTime(2026, 10, 2);
      await db.batch(
        (batch) => batch.insertAll(db.tasks, [
          for (var i = 0; i < 600; i++) _task(i, due: day),
          _task(600, title: 'Tomorrow', due: tomorrow),
          _task(601, title: 'Undated'),
        ]),
      );
      final repository = DriftTasksRepository(db);
      final upcoming = await repository
          .watchPage(filter: taskViewFilter(TasksView.upcoming, day))
          .first;
      expect(upcoming.items.map((task) => task.title), ['Tomorrow', 'Undated']);
      expect(upcoming.hasMore, isFalse);
      expect(
        await repository
            .watchCount(filter: taskViewFilter(TasksView.today, day))
            .first,
        600,
      );
    },
  );

  test(
    'task keyset retains its boundary when the preceding row is deleted',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.batch(
        (batch) =>
            batch.insertAll(db.tasks, [for (var i = 0; i < 120; i++) _task(i)]),
      );
      final repository = DriftTasksRepository(db);
      final first = await repository
          .watchPage(
            filter: const TaskListFilter(status: TaskStatus.open, limit: 50),
          )
          .first;
      await (db.delete(
        db.tasks,
      )..where((t) => t.id.equals(first.next!.id))).go();
      final next = await repository
          .watchPage(
            filter: TaskListFilter(
              status: TaskStatus.open,
              limit: 50,
              after: first.next,
            ),
          )
          .first;
      expect(next.items.first.title, 'Task 50');
      expect(next.items.length, 50);
      expect(
        next.items
            .map((task) => task.uuid)
            .toSet()
            .intersection(first.items.map((task) => task.uuid).toSet()),
        isEmpty,
      );
    },
  );
}
