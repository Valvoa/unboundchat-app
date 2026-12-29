// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';

TaskItem _task(
  String title, {
  DateTime? due,
  bool allDay = false,
  TaskPriority priority = TaskPriority.none,
  TaskStatus status = TaskStatus.open,
  DateTime? completedAt,
  DateTime? createdAt,
}) {
  final made = createdAt ?? DateTime(2026, 9, 1);
  return TaskItem(
    id: title.hashCode,
    uuid: title,
    title: title,
    dueAt: due,
    allDay: allDay,
    priority: priority,
    status: status,
    completedAt: completedAt,
    createdAt: made,
    updatedAt: completedAt ?? made,
  );
}

List<String> _titles(TaskSection section) =>
    section.tasks.map((task) => task.title).toList();

void main() {
  final now = DateTime(2026, 9, 28, 14, 30); // a Monday afternoon

  group('isTaskOverdue', () {
    test('an all-day task is overdue only from the next day', () {
      expect(
        isTaskOverdue(
          _task('today', due: DateTime(2026, 9, 28), allDay: true),
          now,
        ),
        isFalse,
      );
      expect(
        isTaskOverdue(
          _task('y', due: DateTime(2026, 9, 27), allDay: true),
          now,
        ),
        isTrue,
      );
    });

    test('a timed task is overdue once its time passed', () {
      expect(
        isTaskOverdue(_task('morning', due: DateTime(2026, 9, 28, 9)), now),
        isTrue,
      );
      expect(
        isTaskOverdue(_task('evening', due: DateTime(2026, 9, 28, 18)), now),
        isFalse,
      );
    });

    test('a done task is never overdue', () {
      expect(
        isTaskOverdue(
          _task('done', due: DateTime(2026, 9, 1), status: TaskStatus.done),
          now,
        ),
        isFalse,
      );
    });
  });

  test('Today holds overdue then today, all-day first, then by priority', () {
    final sections = taskSections(
      view: TasksView.today,
      open: [
        _task('later today', due: DateTime(2026, 9, 28, 18)),
        _task('all day low', due: DateTime(2026, 9, 28), allDay: true),
        _task(
          'all day high',
          due: DateTime(2026, 9, 28),
          allDay: true,
          priority: TaskPriority.high,
        ),
        _task('missed', due: DateTime(2026, 9, 26), allDay: true),
        _task('no date'),
        _task('next week', due: DateTime(2026, 10, 3)),
      ],
      done: const [],
      now: now,
    );
    expect(sections.map((section) => section.kind), [
      TaskSectionKind.overdue,
      TaskSectionKind.today,
    ]);
    expect(_titles(sections[0]), ['missed']);
    expect(_titles(sections[1]), [
      'all day high',
      'all day low',
      'later today',
    ]);
  });

  test('Upcoming groups by day this week, then later, then no date', () {
    final sections = taskSections(
      view: TasksView.upcoming,
      open: [
        _task('undated'),
        _task('tomorrow', due: DateTime(2026, 9, 29, 9)),
        _task('thursday', due: DateTime(2026, 10, 1), allDay: true),
        _task('next month', due: DateTime(2026, 10, 30)),
        _task('today', due: DateTime(2026, 9, 28, 20)),
      ],
      done: const [],
      now: now,
    );
    expect(sections.map((section) => section.kind), [
      TaskSectionKind.tomorrow,
      TaskSectionKind.day,
      TaskSectionKind.later,
      TaskSectionKind.noDate,
    ]);
    expect(sections[1].day, DateTime(2026, 10, 1));
    expect(_titles(sections[3]), ['undated']);
  });

  test('Done lists the most recently completed first', () {
    final sections = taskSections(
      view: TasksView.done,
      open: const [],
      done: [
        _task(
          'first',
          status: TaskStatus.done,
          completedAt: DateTime(2026, 9, 1),
        ),
        _task(
          'last',
          status: TaskStatus.done,
          completedAt: DateTime(2026, 9, 27),
        ),
      ],
      now: now,
    );
    expect(_titles(sections.single), ['last', 'first']);
  });

  test('empty views have no sections', () {
    for (final view in TasksView.values) {
      expect(
        taskSections(view: view, open: const [], done: const [], now: now),
        isEmpty,
      );
    }
  });

  test('the navigation badge counts overdue and due today', () {
    expect(
      todayTaskCount([
        _task('missed', due: DateTime(2026, 9, 20)),
        _task('today', due: DateTime(2026, 9, 28), allDay: true),
        _task('tomorrow', due: DateTime(2026, 9, 29)),
        _task('undated'),
      ], now),
      2,
    );
  });
}
