// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_editor_sheet.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'tasks_test_support.dart';

/// Representative fixture data (not live availability): a realistic week
/// with long titles, an agent-made task, overdue items and every priority.
Future<FakeTasksRepository> seededTasks(DateTime now) async {
  final repository = FakeTasksRepository(now: now);
  final today = DateTime(now.year, now.month, now.day);
  DateTime day(int offset, [int hour = 0, int minute = 0]) =>
      DateTime(today.year, today.month, today.day + offset, hour, minute);
  await repository.apply([
    TaskCreate(
      title: 'Renew the car registration before the inspection station closes',
      dueAt: day(-2),
      allDay: true,
      priority: TaskPriority.high,
    ),
    TaskCreate(
      title: 'Reply to Ana about the flat viewing',
      dueAt: day(-1, 17),
    ),
    TaskCreate(
      title: 'Pay the electricity bill',
      notes: 'HEP account 4417-22, due on the 28th',
      dueAt: day(0),
      allDay: true,
      priority: TaskPriority.medium,
      remindAt: day(0, 9),
    ),
    TaskCreate(title: 'Pick up the dry cleaning', dueAt: day(0, 18, 30)),
    TaskCreate(
      title: 'Call the dentist to move Thursday’s appointment',
      dueAt: day(0, 11),
      priority: TaskPriority.low,
    ),
    TaskCreate(title: 'Water the balcony plants', dueAt: day(1), allDay: true),
    TaskCreate(
      title: 'Send the quarterly VAT figures to the accountant',
      dueAt: day(2, 10),
      priority: TaskPriority.high,
      remindAt: day(2, 9),
    ),
    TaskCreate(
      title: 'Buy a birthday present for Luka',
      dueAt: day(4),
      allDay: true,
    ),
    TaskCreate(
      title: 'Book the winter tyres change',
      dueAt: day(12),
      allDay: true,
    ),
    const TaskCreate(title: 'Read “The Remains of the Day”'),
    const TaskCreate(title: 'Sort the photos from the summer trip'),
  ], actor: TaskActor.user);
  await repository.apply(
    [
      TaskCreate(
        title: 'Book the Split–Hvar ferry for Saturday morning',
        dueAt: day(0),
        allDay: true,
        priority: TaskPriority.medium,
      ),
    ],
    actor: TaskActor.agent,
    sourceConversationId: 7,
  );
  final done = await repository.apply([
    const TaskCreate(title: 'Return the library books'),
    const TaskCreate(title: 'Cancel the old phone contract'),
  ], actor: TaskActor.user);
  await repository.apply([
    for (final task in done.changed) TaskComplete(task.uuid),
  ], actor: TaskActor.user);
  return repository;
}

void main() {
  setUpAll(loadDesignGoldenFonts);

  final now = DateTime(2026, 9, 28, 8, 30);

  for (final brightness in Brightness.values) {
    for (final formFactor in DesignGoldenFormFactor.values) {
      for (final view in [TasksView.today, TasksView.upcoming]) {
        testWidgets('${brightness.name} ${formFactor.name} Tasks ${view.name}', (
          tester,
        ) async {
          prepareDesignGoldenViewport(tester, formFactor);
          await initTestPreferences();
          final (:overrides, :db) = createTestOverrides();
          addTearDown(db.close);
          final repository = await seededTasks(now);
          await pumpDesignGolden(
            tester,
            brightness: brightness,
            formFactor: formFactor,
            overrides: [
              ...overrides,
              ...taskOverrides(
                repository: repository,
                now: now,
                chats: {7: testChat(7, 'Weekend in Hvar')},
              ),
            ],
            home: TasksScreen(initialView: view),
            // Riverpod pauses subscriptions under a disabled TickerMode;
            // reduced motion already stills every animation.
            tickerModeEnabled: true,
          );
          await tester.pump(const Duration(milliseconds: 50));
          await expectLater(
            find.byType(TasksScreen),
            matchesGoldenFile(
              'goldens/tasks_${view.name}_${brightness.name}_${formFactor.name}.png',
            ),
          );
        });
      }

      testWidgets('${brightness.name} ${formFactor.name} task editor', (
        tester,
      ) async {
        prepareDesignGoldenViewport(tester, formFactor);
        await initTestPreferences();
        final (:overrides, :db) = createTestOverrides();
        addTearDown(db.close);
        final repository = await seededTasks(now);
        final agentTask = repository.items.firstWhere(
          (task) => task.sourceConversationId != null,
        );
        await pumpDesignGolden(
          tester,
          brightness: brightness,
          formFactor: formFactor,
          overrides: [
            ...overrides,
            ...taskOverrides(
              repository: repository,
              now: now,
              chats: {7: testChat(7, 'Weekend in Hvar')},
            ),
          ],
          // The sheet paints on the sheet surface, as showAppSheet does.
          home: Builder(
            builder: (context) => Material(
              color: context.chroma.surface,
              child: SafeArea(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: TaskEditorSheet(task: agentTask),
                  ),
                ),
              ),
            ),
          ),
          tickerModeEnabled: true,
        );
        await tester.pump(const Duration(milliseconds: 50));
        await expectLater(
          find.byType(TaskEditorSheet),
          matchesGoldenFile(
            'goldens/task_editor_${brightness.name}_${formFactor.name}.png',
          ),
        );
      });
    }
  }
}
