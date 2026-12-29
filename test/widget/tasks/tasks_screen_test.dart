// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_editor_sheet.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'tasks_test_support.dart';

class _DelayedFailureRepository extends FakeTasksRepository {
  final result = Completer<TaskBatchOutcome>();

  @override
  Future<TaskBatchOutcome> apply(
    List<TaskOperation> operations, {
    required TaskActor actor,
    int? sourceConversationId,
    bool allowNotificationEffects = true,
  }) => result.future;
}

void main() {
  setUp(() async => initTestPreferences());

  // Morning, so a default reminder at 09:00 or later today still fits.
  final now = DateTime(2026, 9, 28, 8, 15);
  final today = DateTime(2026, 9, 28);
  late FakeTasksRepository repository;

  Future<void> pumpTasks(
    WidgetTester tester, {
    bool remindersSupported = true,
    FakeTasksRepository? repositoryOverride,
  }) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    repository = repositoryOverride ?? FakeTasksRepository(now: now);
    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: [
          ...overrides,
          ...taskOverrides(
            repository: repository,
            now: now,
            remindersSupported: remindersSupported,
            chats: {7: testChat(7, 'Trip planning')},
          ),
        ],
        child: const TasksScreen(),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> write(
    WidgetTester tester,
    List<TaskOperation> operations, {
    TaskActor actor = TaskActor.user,
    int? sourceConversationId,
  }) async {
    await repository.apply(
      operations,
      actor: actor,
      sourceConversationId: sourceConversationId,
    );
    await tester.pumpAndSettle();
  }

  testWidgets('editing a UTC all-day date preserves its calendar label', (
    tester,
  ) async {
    await pumpTasks(tester);
    await write(tester, [
      TaskCreate(
        title: 'Calendar date',
        dueAt: DateTime.utc(2026, 9, 28),
        allDay: true,
      ),
    ]);
    expect(find.text('TODAY · 1'), findsOneWidget);
    await tester.tap(find.text('Calendar date'));
    await tester.pumpAndSettle();
    expect(find.text('Today'), findsWidgets);
    expect(find.text('Yesterday'), findsNothing);
    await tester.ensureVisible(find.byKey(TaskEditorSheet.saveKey));
    await tester.tap(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();
    final update = repository.applied.last.operations.single as TaskUpdate;
    expect(update.dueAt, today);
    expect(update.allDay, isTrue);
  });

  testWidgets('quick add on Today makes a task due today', (tester) async {
    await pumpTasks(tester);
    expect(find.text('Nothing due today'), findsOneWidget);

    await tester.enterText(find.byKey(TasksScreen.quickAddKey), 'Pay rent');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    final saved = repository.items.single;
    expect(saved.title, 'Pay rent');
    expect(saved.dueAt, today);
    expect(saved.allDay, isTrue);
    expect(repository.applied.single.actor, TaskActor.user);
    expect(find.text('Pay rent'), findsOneWidget);
    expect(find.text('TODAY · 1'), findsOneWidget);
  });

  testWidgets('quick add on Upcoming makes an undated task', (tester) async {
    await pumpTasks(tester);
    await tester.tap(find.text('Upcoming'));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(TasksScreen.quickAddKey), 'Read a book');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await tester.pumpAndSettle();

    expect(repository.items.single.dueAt, isNull);
    expect(find.text('NO DATE · 1'), findsOneWidget);
  });

  testWidgets('ticking a task moves it to Done and offers Undo', (
    tester,
  ) async {
    await pumpTasks(tester);
    await write(tester, [
      TaskCreate(title: 'Water plants', dueAt: today, allDay: true),
    ]);

    await tester.tap(find.bySemanticsLabel('Mark “Water plants” as done'));
    await tester.pumpAndSettle();

    expect(repository.items.single.status, TaskStatus.done);
    expect(find.text('Water plants'), findsNothing);
    expect(find.text('Undo'), findsOneWidget);

    await tester.tap(find.text('Undo'));
    await tester.pumpAndSettle();
    expect(repository.items.single.status, TaskStatus.open);
    expect(find.text('Water plants'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('Mark “Water plants” as done'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Done'));
    await tester.pumpAndSettle();
    expect(find.text('Water plants'), findsOneWidget);
    expect(find.text('COMPLETED · 1'), findsOneWidget);
  });

  testWidgets('a task the agent writes appears live, linked to its chat', (
    tester,
  ) async {
    await pumpTasks(tester);

    await write(
      tester,
      [TaskCreate(title: 'Book the ferry', dueAt: today, allDay: true)],
      actor: TaskActor.agent,
      sourceConversationId: 7,
    );

    expect(find.text('Book the ferry'), findsOneWidget);
    expect(find.text('From “Trip planning”'), findsOneWidget);
  });

  testWidgets('the editor saves priority, notes and a reminder', (
    tester,
  ) async {
    await pumpTasks(tester);
    await tester.tap(find.byKey(TasksScreen.newTaskKey));
    await tester.pumpAndSettle();

    await tester.enterText(find.byKey(TaskEditorSheet.titleKey), 'Dentist');
    await tester.enterText(find.byKey(TaskEditorSheet.notesKey), 'Bring card');
    await tester.tap(find.text('High'));
    await tester.pumpAndSettle();
    expect(find.text('No reminder'), findsOneWidget);
    await tester.ensureVisible(find.byKey(TaskEditorSheet.reminderKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(TaskEditorSheet.reminderKey));
    await tester.pumpAndSettle();
    expect(find.textContaining('Today · 9:00'), findsOneWidget);
    await tester.ensureVisible(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();

    final create = repository.applied.single.operations.single as TaskCreate;
    expect(create.title, 'Dentist');
    expect(create.notes, 'Bring card');
    expect(create.priority, TaskPriority.high);
    expect(create.dueAt, today);
    expect(create.allDay, isTrue);
    expect(create.remindAt, DateTime(2026, 9, 28, 9));
    expect(find.text('Dentist'), findsOneWidget);
    expect(find.text('High'), findsOneWidget);
  });

  testWidgets('committed save stays joined beyond the UI deadline', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await pumpTasks(tester);
    await tester.tap(find.byKey(TasksScreen.newTaskKey));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(TaskEditorSheet.titleKey), 'Held save');
    await tester.ensureVisible(find.byKey(TaskEditorSheet.reminderKey));
    await tester.tap(find.byKey(TaskEditorSheet.reminderKey));
    await tester.pumpAndSettle();
    final settlement = Completer<void>();
    repository.reminderSettlement = settlement.future;
    await tester.ensureVisible(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(TaskEditorSheet.saveKey));
    await tester.pump(const Duration(seconds: 7));
    expect(repository.items, hasLength(1));
    expect(repository.items.single.remindAt, isNotNull);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=performance.bounded_operation.timed_out'),
          contains('errorCode=operation_timed_out'),
        ),
      ),
    );
    expect(find.text("Couldn't save the task. Try again."), findsNothing);
    await tester.tap(find.byKey(TaskEditorSheet.saveKey));
    await tester.pump();
    expect(repository.applied, hasLength(1));
    settlement.complete();
    await tester.pumpAndSettle();
    expect(find.byType(TaskEditorSheet), findsNothing);
    expect(repository.items, hasLength(1));
  });

  testWidgets('late storage failure reports its event and visible feedback', (
    tester,
  ) async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final failing = _DelayedFailureRepository();
    await pumpTasks(tester, repositoryOverride: failing);
    await tester.tap(find.byKey(TasksScreen.newTaskKey));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(TaskEditorSheet.titleKey),
      'Failure fixture',
    );
    await tester.ensureVisible(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(TaskEditorSheet.saveKey));
    await tester.pump(const Duration(seconds: 7));
    expect(find.text("Couldn't save the task. Try again."), findsNothing);
    failing.result.completeError(StateError('private-canary'));
    await tester.pumpAndSettle();
    expect(find.text("Couldn't save the task. Try again."), findsOneWidget);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=agent.runtime_tasks_save.failed'),
          contains('errorCode=bounded_operation_failed'),
        ),
      ),
    );
    expect(logs.lines.join('\n'), isNot(contains('private-canary')));
  });

  for (final overdue in [false, true]) {
    testWidgets('expired reminder picker is valid (overdue=$overdue)', (
      tester,
    ) async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      await pumpTasks(tester);
      await write(tester, [
        TaskCreate(
          title: 'Expired reminder',
          allDay: true,
          dueAt: overdue ? today.subtract(const Duration(days: 1)) : today,
          remindAt: today.subtract(const Duration(days: 1)),
        ),
      ]);
      await tester.tap(find.text('Expired reminder'));
      await tester.pumpAndSettle();
      final edit = find.byTooltip('Change the reminder time');
      await tester.ensureVisible(edit);
      await tester.pumpAndSettle();
      await tester.tap(edit);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        find.byType(DatePickerDialog),
        overdue ? findsNothing : findsOneWidget,
      );
      if (overdue) {
        expect(
          logs.lines,
          contains(
            allOf(
              contains('event=agent.runtime_task_input.blocked'),
              contains('errorCode=operation_invalid_argument'),
              contains('errorRuntimeType=ArgumentError'),
            ),
          ),
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
      } else {
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
      }
      await tester.enterText(
        find.byKey(TaskEditorSheet.notesKey),
        'Edited notes',
      );
      await tester.ensureVisible(find.byKey(TaskEditorSheet.saveKey));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(TaskEditorSheet.saveKey));
      await tester.pumpAndSettle();
      expect(repository.items.single.notes, 'Edited notes');
      expect(
        repository.items.single.remindAt,
        today.subtract(const Duration(days: 1)),
      );
    });
  }

  testWidgets('the reminder needs a date first', (tester) async {
    await pumpTasks(tester);
    await tester.tap(find.text('Upcoming'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(TasksScreen.newTaskKey));
    await tester.pumpAndSettle();

    expect(find.text('Add a date first'), findsOneWidget);
    await tester.tap(find.byKey(TaskEditorSheet.reminderKey));
    await tester.pumpAndSettle();
    expect(find.text('Add a date first'), findsOneWidget);
  });

  testWidgets('without device reminders the switch explains why', (
    tester,
  ) async {
    await pumpTasks(tester, remindersSupported: false);
    await tester.tap(find.byKey(TasksScreen.newTaskKey));
    await tester.pumpAndSettle();
    expect(
      find.text("Reminders aren't available on this device."),
      findsOneWidget,
    );
  });

  testWidgets('a refused save names the reason and keeps the editor open', (
    tester,
  ) async {
    await pumpTasks(tester);
    await tester.tap(find.byKey(TasksScreen.newTaskKey));
    await tester.pumpAndSettle();
    await tester.enterText(find.byKey(TaskEditorSheet.titleKey), 'Call');
    repository.refuseWith = 'task_reminder_invalid';
    await tester.ensureVisible(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(TaskEditorSheet.saveKey));
    await tester.pumpAndSettle();

    expect(
      find.text('The reminder has to come before the task is due.'),
      findsOneWidget,
    );
    expect(find.byKey(TaskEditorSheet.saveKey), findsOneWidget);
  });

  testWidgets('deleting from the row menu asks first', (tester) async {
    await pumpTasks(tester);
    await write(tester, [
      TaskCreate(title: 'Old errand', dueAt: today, allDay: true),
    ]);

    await tester.tap(find.byTooltip('More actions'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();
    expect(find.text('Delete this task?'), findsOneWidget);
    await tester.tap(find.text('Delete').last);
    await tester.pumpAndSettle();

    expect(repository.items, isEmpty);
    expect(find.text('Old errand'), findsNothing);
  });
  testWidgets(
    'task page controls reach older work and return without duplicates',
    (tester) async {
      await pumpTasks(tester);
      await write(tester, [
        for (var i = 0; i < 120; i++)
          TaskCreate(title: 'Paged task $i', dueAt: today, allDay: true),
      ]);
      expect(find.text('TODAY · 50'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('runtimeTasks.row.task-51')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('runtimeTasks.nextPage')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('runtimeTasks.row.task-51')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('runtimeTasks.row.task-1')),
        findsNothing,
      );
      await tester.tap(find.byKey(const ValueKey('runtimeTasks.nextPage')));
      await tester.pumpAndSettle();
      expect(find.text('TODAY · 20'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('runtimeTasks.row.task-101')),
        findsOneWidget,
      );
      await tester.tap(find.byKey(const ValueKey('runtimeTasks.previousPage')));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('runtimeTasks.row.task-51')),
        findsOneWidget,
      );
      await tester.tap(find.text('Upcoming'));
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('runtimeTasks.previousPage')),
        findsNothing,
      );
    },
  );
}
