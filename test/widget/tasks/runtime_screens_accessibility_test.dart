// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'dart:ui' show SemanticsAction, SemanticsActionEvent, CheckedState;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/screens/tasks_screen.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_row.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/screens/home_browser_screen.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../projects/runtime_projects_test_support.dart';
import 'tasks_test_support.dart';

/// Large text, right-to-left and keyboard use on the v2 Tasks, Projects and
/// Home screens, at phone width with long, representative names.
void main() {
  setUp(() async => initTestPreferences());

  final now = DateTime(2026, 9, 28, 8, 15);
  final today = DateTime(2026, 9, 28);

  void phone(WidgetTester tester) {
    tester.view.physicalSize = const Size(360, 780) * 2;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
  }

  Future<FakeTasksRepository> tasks() async {
    final repository = FakeTasksRepository(now: now);
    await repository.apply([
      for (var i = 0; i < 24; i++)
        TaskCreate(
          title:
              'Task $i: renew the residence permit paperwork at the city office before it closes',
          notes: i.isEven ? 'Bring the passport and two photos' : null,
          dueAt: i < 12 ? today : today.add(Duration(days: i)),
          allDay: i.isEven,
          priority: TaskPriority.values[i % 4],
        ),
    ], actor: TaskActor.user);
    await repository.apply(
      [TaskCreate(title: 'Agent-made task with a long title', dueAt: today)],
      actor: TaskActor.agent,
      sourceConversationId: 7,
    );
    return repository;
  }

  for (final (label, locale, scale) in [
    ('large text', const Locale('en'), 2.0),
    ('right-to-left', const Locale('ar'), 1.3),
    ('long German labels', const Locale('de'), 1.5),
  ]) {
    testWidgets('Tasks lays out with $label', (tester) async {
      phone(tester);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final repository = await tasks();
      await tester.pumpWidget(
        createReducedMotionTestApp(
          locale: locale,
          textScale: scale,
          overrides: [
            ...overrides,
            ...taskOverrides(
              repository: repository,
              now: now,
              chats: {
                7: testChat(7, 'Residence permit and a very long chat title'),
              },
            ),
          ],
          child: const TasksScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(find.byType(TaskRow), findsWidgets);
      await tester.drag(find.byType(ListView).last, const Offset(0, -3000));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });

    testWidgets('Projects and a project lay out with $label', (tester) async {
      phone(tester);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final projects = [
        for (var i = 1; i <= 26; i++)
          testProject(
            i,
            'Project $i with a deliberately long name that will not fit on one line',
          ),
      ];
      final store = FakeWorkspaceFileStore()
        ..seed(
          const WorkspaceScopeBinding(projectId: 1),
          '/project/a-very-long-file-name-for-the-quarterly-budget-review.xlsx',
          'x',
        );
      final all = runtimeProjectOverrides(
        store: store,
        projects: projects,
        conversations: [
          for (var i = 1; i <= 20; i++)
            testConversation(
              i,
              'Conversation $i about the renovation budget',
              projectId: 1,
            ),
        ],
        chatCounts: {1: 20},
        fileCounts: {1: 1},
      );
      await tester.pumpWidget(
        createReducedMotionTestApp(
          locale: locale,
          textScale: scale,
          overrides: [...overrides, ...all],
          child: const RuntimeProjectsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        createReducedMotionTestApp(
          locale: locale,
          textScale: scale,
          overrides: [...overrides, ...all],
          child: const RuntimeProjectDetailScreen(projectId: 1),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      for (final tab in RuntimeProjectTab.values) {
        await tester.ensureVisible(
          find.byKey(ValueKey('runtimeProjects.tab.${tab.name}')),
        );
        await tester.tap(
          find.byKey(ValueKey('runtimeProjects.tab.${tab.name}')),
        );
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull, reason: tab.name);
      }
    });

    testWidgets('Home lays out with $label', (tester) async {
      phone(tester);
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final store = FakeWorkspaceFileStore()
        ..seed(const WorkspaceScopeBinding(), '/home/SOUL.md', '# Ada')
        ..seed(
          const WorkspaceScopeBinding(),
          '/home/trackers/very-long-tracker-name-for-weekly-grocery-spending.csv',
          'a,b\n',
        );
      await tester.pumpWidget(
        createReducedMotionTestApp(
          locale: locale,
          textScale: scale,
          overrides: [...overrides, ...workspaceOverrides(store)],
          child: const HomeBrowserScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('screen reader can complete and reopen independently of edit', (
    tester,
  ) async {
    final handle = tester.ensureSemantics();
    var toggles = 0;
    var edits = 0;
    Future<void> pump(bool checked) => tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: const [],
        child: Material(
          child: TaskRow(
            task: TaskItem(
              id: 1,
              uuid: 'accessible-task',
              title: 'Accessible task',
              status: checked ? TaskStatus.done : TaskStatus.open,
              createdAt: now,
              updatedAt: now,
            ),
            now: now,
            onToggle: () => toggles++,
            onAction: (_) => edits++,
          ),
        ),
      ),
    );
    for (final checked in [false, true]) {
      await pump(checked);
      final node = tester.getSemantics(find.byType(TaskCheckBox));
      expect(node.getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
      expect(
        node.flagsCollection.isChecked,
        checked ? CheckedState.isTrue : CheckedState.isFalse,
      );
      tester.binding.performSemanticsAction(
        SemanticsActionEvent(
          type: SemanticsAction.tap,
          nodeId: node.id,
          viewId: tester.view.viewId,
        ),
      );
      await tester.pump();
    }
    expect(toggles, 2);
    expect(edits, 0);
    await tester.tap(find.text('Accessible task'));
    expect(edits, 1);
    handle.dispose();
  });

  testWidgets('keyboard: Tab reaches the check box and Space ticks it', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final repository = FakeTasksRepository(now: now);
    await repository.apply([
      TaskCreate(title: 'Only task', dueAt: today, allDay: true),
    ], actor: TaskActor.user);
    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: [
          ...overrides,
          ...taskOverrides(repository: repository, now: now),
        ],
        child: const TasksScreen(),
      ),
    );
    await tester.pumpAndSettle();

    final checkBox = find.descendant(
      of: find.byType(TaskCheckBox),
      matching: find.byType(InkResponse),
    );
    for (var i = 0; i < 20; i++) {
      final focus = FocusManager.instance.primaryFocus;
      final inside =
          focus?.context != null &&
          find
              .descendant(
                of: find.byType(TaskCheckBox),
                matching: find.byWidgetPredicate(
                  (widget) => identical(widget, focus!.context!.widget),
                ),
              )
              .evaluate()
              .isNotEmpty;
      if (inside) break;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pumpAndSettle();
    }
    expect(checkBox, findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    await tester.pumpAndSettle();
    expect(repository.items.single.status, TaskStatus.done);
  });
}
