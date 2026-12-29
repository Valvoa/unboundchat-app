// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/app_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_app_bar.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  testWidgets('detaching a migrated chat clears its project and folder', (
    tester,
  ) async {
    await initTestPreferences();
    final setup = createTestOverrides();
    addTearDown(setup.db.close);
    final folder = await insertTestFolder(setup.db, name: 'Old folder');
    final project = await insertTestProject(
      setup.db,
      name: 'Old folder project',
    );
    final chat = await insertTestConversation(setup.db, folderId: folder.id);
    await setup.db.customStatement(
      'UPDATE conversations SET project_id = ? WHERE id = ?',
      [project.id, chat.id],
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...setup.overrides,
          ...streamOverrides(projects: [project]),
        ],
        child: Scaffold(
          body: ChatAppBar(onSearchPressed: () {}, conversationId: chat.id),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byIcon(AppIcons.moreVert));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Change project'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Detach project'));
    await tester.pumpAndSettle();

    final updated = await (setup.db.select(
      setup.db.conversations,
    )..where((row) => row.id.equals(chat.id))).getSingle();
    expect(updated.projectId, isNull);
    expect(updated.folderId, isNull);
  });
}
