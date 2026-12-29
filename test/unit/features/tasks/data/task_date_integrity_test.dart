// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/tasks/data/tasks_repository.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';
import 'package:unboundchat/services/agent/runtime/tools/device/task_read_executor.dart';

import '../../../../helpers/test_database.dart';

void main() {
  for (final date in [
    DateTime(2026, 10, 16),
    DateTime(2026, 3, 29),
    DateTime(2026, 10, 25),
    DateTime(2026, 3, 8),
    DateTime(2026, 11, 1),
  ]) {
    test('legacy and new all-day rows retain calendar day $date', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftTasksRepository(db);
      final canonical = DateTime.utc(date.year, date.month, date.day);
      await db
          .into(db.tasks)
          .insert(
            TasksCompanion.insert(
              taskUuid: '00000000-0000-0000-0000-000000000001',
              title: 'Legacy',
              dueAt: Value(date),
              allDay: const Value(true),
            ),
          );
      await repository.apply([
        TaskCreate(title: 'New', dueAt: date, allDay: true),
        TaskCreate(
          title: 'Timed',
          dueAt: DateTime(date.year, date.month, date.day, 12),
        ),
      ], actor: TaskActor.user);
      final all = await repository.list();
      final legacy = all.singleWhere((task) => task.title == 'Legacy');
      expect(legacy.dueAt, canonical);
      expect(
        runtimeTaskToolJson(legacy)['due_at'],
        canonical.toIso8601String().substring(0, 10),
      );
      final filter = taskViewFilter(TasksView.today, date);
      final today = await repository.list(filter: filter);
      expect(today.map((task) => task.title).toSet(), {
        'Legacy',
        'New',
        'Timed',
      });
      expect(await repository.watchCount(filter: filter).first, 3);
      expect(
        await repository.list(filter: TaskListFilter(dueUntil: date)),
        isEmpty,
      );
      expect(
        (await repository.list(filter: TaskListFilter(dueBefore: date))).length,
        2,
      );
      final sorted = [...today]..sort(compareOpenTasks);
      expect(today.map((task) => task.id), sorted.map((task) => task.id));
      final first = await repository
          .watchPage(
            filter: TaskListFilter(
              dueFrom: date,
              dueUntil: DateTime(date.year, date.month, date.day + 1),
              limit: 1,
            ),
          )
          .first;
      final rest = await repository.list(
        filter: TaskListFilter(after: first.next),
      );
      expect([
        first.items.single.id,
        ...rest.map((task) => task.id),
      ], all.map((task) => task.id));
      final renamed = await repository.apply([
        TaskUpdate(uuid: legacy.uuid, title: 'Repaired title'),
      ], actor: TaskActor.user);
      expect(renamed.changed.single.dueAt, canonical);
      final toggled = await repository.apply([
        TaskUpdate(uuid: legacy.uuid, allDay: false),
      ], actor: TaskActor.user);
      expect(toggled.changed.single.dueAt, date);
      final back = await repository.apply([
        TaskUpdate(uuid: legacy.uuid, allDay: true),
      ], actor: TaskActor.user);
      expect(back.changed.single.dueAt, canonical);
      expect((await db.select(db.tasks).get()).first.dueAt!.toUtc(), canonical);
    });
  }

  test(
    'all-day dates persist as calendar fields, timed dates as instants',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftTasksRepository(db);
      final selected = DateTime(2026, 10, 16);
      final result = await repository.apply([
        TaskCreate(title: 'All day', dueAt: selected, allDay: true),
        TaskCreate(title: 'Timed', dueAt: selected),
      ], actor: TaskActor.user);
      expect(result.success, isTrue);
      final stored = await db.select(db.tasks).get();
      expect(stored[0].dueAt!.toUtc(), DateTime.utc(2026, 10, 16));
      expect(stored[1].dueAt!.toUtc(), selected.toUtc());
      final tasks = await repository.list();
      final allDay = tasks.singleWhere((task) => task.allDay);
      expect(runtimeTaskToolJson(allDay)['due_at'], '2026-10-16');

      final changed = await repository.apply([
        TaskUpdate(uuid: allDay.uuid, dueAt: DateTime(2026, 10, 18)),
      ], actor: TaskActor.user);
      expect(changed.success, isTrue);
      expect(changed.changed.single.dueAt, DateTime.utc(2026, 10, 18));
      final renamed = await repository.apply([
        TaskUpdate(uuid: allDay.uuid, title: 'Renamed'),
      ], actor: TaskActor.user);
      expect(renamed.changed.single.dueAt, DateTime.utc(2026, 10, 18));
    },
  );

  test(
    'UTC all-day date stays in its local calendar cohort and page',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftTasksRepository(db);
      final result = await repository.apply([
        TaskCreate(
          title: 'Calendar',
          dueAt: DateTime.utc(2026, 10, 16),
          allDay: true,
        ),
        TaskCreate(title: 'Midnight', dueAt: DateTime(2026, 10, 16)),
        TaskCreate(title: 'Late', dueAt: DateTime(2026, 10, 16, 23, 30)),
        TaskCreate(
          title: 'Tomorrow',
          dueAt: DateTime.utc(2026, 10, 17),
          allDay: true,
        ),
      ], actor: TaskActor.user);
      expect(result.success, isTrue);
      final filter = taskViewFilter(TasksView.today, DateTime(2026, 10, 16));
      final today = await repository.list(filter: filter);
      expect(today.map((task) => task.title), ['Calendar', 'Midnight', 'Late']);
      final calendar = today.first;
      expect(isTaskOverdue(calendar, DateTime(2026, 10, 16, 23)), isFalse);
      expect(todayTaskCount([calendar], DateTime(2026, 10, 16, 12)), 1);
      expect(runtimeTaskToolJson(calendar)['due_at'], '2026-10-16');
      expect(
        taskSections(
          view: TasksView.today,
          open: [calendar],
          done: [],
          now: DateTime(2026, 10, 16, 12),
        ).single.kind,
        TaskSectionKind.today,
      );
      final sorted = [...today]..sort(compareOpenTasks);
      expect(sorted.map((task) => task.uuid), today.map((task) => task.uuid));
      final after = await repository.list(
        filter: TaskListFilter(
          status: filter.status,
          dueUntil: filter.dueUntil,
          after: TaskCursor.from(calendar),
        ),
      );
      expect(after.map((task) => task.title), ['Midnight', 'Late']);
      expect(await repository.watchCount(filter: filter).first, 3);
    },
  );

  test(
    'changing all-day mode preserves the calendar day in both directions',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final repository = DriftTasksRepository(db);
      final created = await repository.apply([
        TaskCreate(title: 'Switch', dueAt: DateTime(2026, 10, 16, 23)),
      ], actor: TaskActor.user);
      final uuid = created.changed.single.uuid;
      final allDay = await repository.apply([
        TaskUpdate(uuid: uuid, allDay: true),
      ], actor: TaskActor.user);
      expect(allDay.changed.single.dueAt, DateTime.utc(2026, 10, 16));
      final timed = await repository.apply([
        TaskUpdate(uuid: uuid, allDay: false),
      ], actor: TaskActor.user);
      expect(timed.changed.single.dueAt, DateTime(2026, 10, 16));
    },
  );
}
