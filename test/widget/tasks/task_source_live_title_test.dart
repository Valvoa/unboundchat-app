// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/tasks/domain/task_item.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_row.dart';
import 'package:unboundchat/features/tasks/presentation/widgets/task_editor_sheet.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'tasks_test_support.dart';

void main() {
  for (final editor in [false, true]) {
    testWidgets('${editor ? 'editor' : 'row'} follows a source chat rename', (
      tester,
    ) async {
      await initTestPreferences();
      final (:overrides, :db) = createTestOverrides();
      addTearDown(db.close);
      final titles = StreamController<Conversation?>.broadcast();
      addTearDown(titles.close);
      final now = DateTime(2026, 10, 11);
      final task = TaskItem(
        id: 1,
        uuid: 'task',
        title: 'Pay invoices',
        sourceConversationId: 7,
        createdAt: now,
        updatedAt: now,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...overrides,
            ...taskOverrides(
              repository: FakeTasksRepository(now: now),
              now: now,
              chats: {7: testChat(7, 'New Chat')},
            ),
            liveConversationProvider(7).overrideWith((ref) => titles.stream),
          ],
          child: Scaffold(
            body: editor
                ? TaskEditorSheet(task: task)
                : TaskRow(
                    task: task,
                    now: now,
                    onToggle: () {},
                    onAction: (_) {},
                  ),
          ),
        ),
      );
      titles.add(testChat(7, 'New Chat'));
      await tester.pumpAndSettle();
      expect(find.textContaining('New Chat'), findsOneWidget);
      titles.add(testChat(7, 'Schedule Invoice Payment'));
      await tester.pumpAndSettle();
      expect(find.textContaining('Schedule Invoice Payment'), findsOneWidget);
      expect(find.textContaining('New Chat'), findsNothing);
    });
  }
}
