// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/projects/presentation/widgets/runtime_project_chats_tab.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/test_data_builders.dart';
import '../../widget/projects/runtime_projects_test_support.dart';
import '../_harness/scenario_harness.dart';

void main() {
  group('Projects organize chats scenario', () {
    setUp(() async => initTestPreferences());

    testWidgets('moves a loose chat into a migrated project', (tester) async {
      final (:overrides, :db) = createTestOverrides();
      final project = await ProjectRepository(
        db,
        workspaceStorage: () async =>
            WorkspaceStoragePaths(Directory.systemTemp),
      ).createProject(name: 'Croatia trip');
      final loose = await insertTestConversation(db, title: 'Loose idea');
      try {
        await pumpScreen(
          tester,
          child: RuntimeProjectDetailScreen(projectId: project.id),
          overrides: [
            ...overrides,
            projectRepositoryProvider.overrideWith(
              (ref) => ProjectRepository(
                db,
                workspaceStorage: () async => WorkspaceStoragePaths(
                  Directory.systemTemp,
                  identity: db.localDataIdentity,
                  admission: ref.read(localDataWorkAdmissionBarrierProvider),
                ),
              ),
            ),
            ...runtimeProjectOverrides(
              store: FakeWorkspaceFileStore(),
              projects: [
                testProject(project.id, 'Croatia trip', legacyFolderId: 5),
              ],
              conversations: [
                testConversation(10, 'Ferry times', projectId: project.id),
                testConversation(loose.id, 'Loose idea'),
              ],
              chatCounts: {project.id: 1},
            ),
          ],
        );
        expectScreenRendered(tester, screenName: 'Migrated project');
        expect(find.text('Ferry times'), findsOneWidget);
        expect(find.text('Loose idea'), findsNothing);
        await tester.tap(find.byKey(RuntimeProjectChatsTab.addChatsKey));
        await tester.pumpAndSettle();
        expect(find.text('Add chats to Croatia trip'), findsOneWidget);
        expect(find.text('Loose idea'), findsOneWidget);
        await tester.tap(
          find.ancestor(
            of: find.text('Loose idea'),
            matching: find.byType(Interactive),
          ),
        );
        await tester.pumpAndSettle();
        final moved = await (db.select(
          db.conversations,
        )..where((row) => row.id.equals(loose.id))).getSingle();
        expect(moved.projectId, project.id);
        await drainAnimations(tester);
      } finally {
        await db.close();
      }
    });
  });
}
