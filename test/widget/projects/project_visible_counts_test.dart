// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:flutter/material.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/features/projects/presentation/providers/project_providers.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/projects/presentation/widgets/runtime_project_dialogs.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/counting_project_repository.dart';

void main() {
  setUp(initTestPreferences);
  for (final surface in ['subtitle', 'header', 'dialog']) {
    testWidgets('project $surface counts the visible chat list', (
      tester,
    ) async {
      final setup = createTestOverrides();
      final db = setup.db;
      final root = await tester.runAsync(
        () => Directory.systemTemp.createTemp('project-visible-counts-'),
      );
      final counted = Completer<int>();
      final projects = CountingProjectRepository(
        db,
        WorkspaceStoragePaths(root!),
        counted,
      );
      try {
        await tester.runAsync(() async {
          await db.customStatement(
            "INSERT INTO projects (id,name) VALUES (1,'Project')",
          );
          await db.customStatement(
            "INSERT INTO conversations (id,title,kind,project_id) VALUES (1,'Normal','local',1),(2,'Empty agent','hermesRelay',1)",
          );
        });
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: [
              ...setup.overrides,
              projectRepositoryProvider.overrideWithValue(projects),
              ...workspaceOverrides(FakeWorkspaceFileStore()),
            ],
            child: surface == 'header'
                ? const RuntimeProjectDetailScreen(projectId: 1)
                : const RuntimeProjectsScreen(),
          ),
        );
        await tester.pumpAndSettle();
        final context = tester.element(
          surface == 'header'
              ? find.byType(RuntimeProjectDetailScreen)
              : find.byType(RuntimeProjectsScreen),
        );
        final scope = ProviderScope.containerOf(context);
        final count = await tester.runAsync(
          () => scope.read(projectConversationCountProvider(1).future),
        );
        await tester.pumpAndSettle();
        expect(count, 1);
        if (surface != 'dialog') {
          expect(find.text('1 conversation · 0 files'), findsOneWidget);
        } else {
          await tester.tap(find.byType(RuntimeProjectMenuButton).first);
          await tester.pumpAndSettle();
          await tester.tap(find.text('Delete project'));
          await tester.pumpAndSettle();
          await tester.runAsync(
            () => counted.future.timeout(const Duration(seconds: 5)),
          );
          await tester.pumpAndSettle();
          expect(
            find.text('Its chat stays in your chat list, outside any project.'),
            findsOneWidget,
          );
        }
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(db.close);
        await tester.pump(const Duration(seconds: 1));
        await tester.runAsync(() => root.delete(recursive: true));
      }
    });
  }
}
