// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/projects/presentation/screens/projects_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_detail_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_instructions_screen.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_projects_screen.dart';
import 'package:unboundchat/features/projects/presentation/widgets/project_files_sheet.dart';
import 'package:unboundchat/features/projects/presentation/widgets/runtime_project_chats_tab.dart';
import 'package:unboundchat/features/projects/presentation/widgets/runtime_project_instructions_tab.dart';
import 'package:unboundchat/features/projects/presentation/widgets/runtime_project_skills_tab.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';
import 'package:unboundchat/features/workspace/presentation/screens/home_browser_screen.dart';

import '../../helpers/fake_workspace_file_store.dart';
import '../../helpers/counting_project_repository.dart';
import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'runtime_projects_test_support.dart';

void main() {
  setUp(() async => initTestPreferences());

  final trip = testProject(
    1,
    'Croatia trip',
    icon: 'airplane',
    legacyFolderId: 5,
  );
  final thesis = testProject(2, 'Thesis');

  Future<FakeWorkspaceFileStore> pump(
    WidgetTester tester,
    Widget child, {
    FakeWorkspaceFileStore? store,
    List<Object> conversations = const [],
    Map<int, int> fileCounts = const {1: 3},
    Completer<int>? deletionCount,
  }) async {
    final (:overrides, :db) = createTestOverrides();
    Directory? root;
    addTearDown(() async {
      // Dispose provider subscriptions before joining the real native owner.
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.runAsync(() async {
        await db.close();
        final directory = root;
        if (directory != null && await directory.exists()) {
          await directory.delete(recursive: true);
        }
      });
    });
    await tester.runAsync(() async {
      root = await Directory.systemTemp.createTemp('project-dialog-count-');
      // The count used by the confirmation comes from the actual SQL action,
      // including hidden instructions and skill files, rather than UI counts.
      await db.customStatement(
        "INSERT INTO projects (id, name) VALUES (1, 'Croatia trip'), (2, 'Thesis')",
      );
      await db.customStatement(
        "INSERT INTO app_data_migrations (migration_key, status) VALUES ('workspace_project_files_v1', 'completed')",
      );
      await db.batch((batch) {
        batch.insertAll(db.workspaceFiles, [
          for (final (index, path) in [
            (1, 'itinerary.md'),
            (2, 'AGENTS.md'),
            (3, '.skills/ferry-times/SKILL.md'),
          ])
            WorkspaceFilesCompanion.insert(
              fileUuid:
                  '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}',
              scope: 'project',
              projectId: const Value(1),
              path: path,
              name: path.split('/').last,
              kind: 'document',
              sizeBytes: 0,
              storagePath: '$index/1.blob',
              origin: 'user',
            ),
        ]);
      });
    });
    final storage = WorkspaceStoragePaths(root!);
    final files = store ?? FakeWorkspaceFileStore();
    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: [
          ...overrides,
          projectRepositoryProvider.overrideWithValue(
            CountingProjectRepository(db, storage, deletionCount),
          ),
          ...runtimeProjectOverrides(
            store: files,
            projects: [trip, thesis],
            conversations: [
              testConversation(10, 'Ferry times', projectId: 1),
              testConversation(11, 'Packing list', projectId: 1),
              testConversation(12, 'Loose idea'),
              // In folder 5 (now the trip project) but attached to Thesis.
              testConversation(13, 'Sources', projectId: 2, folderId: 5),
            ],
            chatCounts: {1: 2, 2: 1},
            fileCounts: fileCounts,
          ),
        ],
        child: child,
      ),
    );
    await tester.pumpAndSettle();
    return files;
  }

  testWidgets('lists projects, migrated folders included, with Home', (
    tester,
  ) async {
    await pump(tester, const ProjectsScreen());
    expect(find.byType(RuntimeProjectsScreen), findsOneWidget);
    expect(find.text('Croatia trip'), findsOneWidget);
    expect(find.text('Thesis'), findsOneWidget);
    expect(find.text('2 conversations · 3 files'), findsOneWidget);
    expect(find.text('PROJECTS · 2'), findsOneWidget);

    await tester.tap(find.byKey(RuntimeProjectsScreen.homeKey));
    await tester.pumpAndSettle();
    expect(find.byType(HomeBrowserScreen), findsOneWidget);
  });

  testWidgets('says once that a chat now shows only in its project', (
    tester,
  ) async {
    await pump(tester, const RuntimeProjectsScreen());
    expect(find.text('Folders are now projects'), findsOneWidget);
    expect(find.textContaining('1 chat was in a folder'), findsOneWidget);
    await tester.tap(
      find.byKey(const ValueKey('runtimeProjects.folderNotice.dismiss')),
    );
    await tester.pumpAndSettle();
    expect(find.text('Folders are now projects'), findsNothing);
  });

  testWidgets('delete says what happens to chats and files', (tester) async {
    // The displayed count is stale; confirmation must count all three real
    // SQL entries, including the hidden instruction and skill file.
    final deletionCount = Completer<int>();
    await pump(
      tester,
      const RuntimeProjectsScreen(),
      fileCounts: const {1: 1},
      deletionCount: deletionCount,
    );
    await tester.tap(find.byTooltip('More actions for Croatia trip'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Delete project'));
    // The menu result resumes its action in the widget zone. Finish that
    // dispatch and popup dismissal before awaiting the real SQL receipt.
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      expect(await deletionCount.future.timeout(const Duration(seconds: 2)), 3);
    });
    await tester.pumpAndSettle();

    expect(find.text('Delete “Croatia trip”?'), findsOneWidget);
    expect(
      find.text('Its 2 chats stay in your chat list, outside any project.'),
      findsOneWidget,
    );
    expect(
      find.text('Its 3 files, instructions and project skills are deleted.'),
      findsOneWidget,
    );
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(find.text('Croatia trip'), findsOneWidget);
  });

  testWidgets('a project shows its chats, files, instructions and skills', (
    tester,
  ) async {
    const scope = WorkspaceScopeBinding(projectId: 1);
    final store = FakeWorkspaceFileStore()
      ..seed(
        scope,
        '/project/itinerary.md',
        '# Day 1',
        mimeType: 'text/markdown',
      )
      ..seed(
        scope,
        '/project/AGENTS.md',
        'Budget travel. Ferries over flights.',
      )
      ..seed(
        scope,
        '/project/.skills/ferry-times/SKILL.md',
        '---\nname: ferry-times\ndescription: Look up Jadrolinija timetables.\n'
            '---\n\nOpen the timetable page and read the next departures.\n',
      );
    await pump(
      tester,
      const RuntimeProjectDetailScreen(projectId: 1),
      store: store,
    );

    // Chats (default tab).
    expect(find.byType(RuntimeProjectChatsTab), findsOneWidget);
    expect(find.text('Ferry times'), findsOneWidget);
    expect(find.text('Packing list'), findsOneWidget);
    expect(find.text('Loose idea'), findsNothing);
    expect(find.byKey(RuntimeProjectDetailScreen.newChatKey), findsOneWidget);

    // Files: the project mount, without the hidden skills folder.
    await tester.tap(find.text('Files').first);
    await tester.pumpAndSettle();
    expect(find.text('itinerary.md'), findsOneWidget);
    expect(find.text('AGENTS.md'), findsOneWidget);
    expect(find.text('.skills'), findsNothing);

    // Instructions.
    await tester.tap(find.text('Instructions'));
    await tester.pumpAndSettle();
    expect(find.byType(RuntimeProjectInstructionsTab), findsOneWidget);
    expect(find.text('Budget travel. Ferries over flights.'), findsOneWidget);
    expect(find.text('36 / 20,000 characters'), findsOneWidget);

    // Skills: read-only, with the library link.
    await tester.tap(find.text('Skills'));
    await tester.pumpAndSettle();
    expect(find.text('ferry-times'), findsOneWidget);
    expect(find.text('Look up Jadrolinija timetables.'), findsOneWidget);
    expect(find.byKey(RuntimeProjectSkillsTab.libraryKey), findsOneWidget);
  });

  testWidgets('the instructions editor measures and saves AGENTS.md', (
    tester,
  ) async {
    const scope = WorkspaceScopeBinding(projectId: 2);
    final store = FakeWorkspaceFileStore();
    await pump(
      tester,
      const RuntimeProjectInstructionsScreen(
        projectId: 2,
        projectName: 'Thesis',
      ),
      store: store,
    );
    expect(find.text('0 / 20,000 characters'), findsOneWidget);

    await tester.enterText(
      find.byKey(RuntimeProjectInstructionsScreen.fieldKey),
      'Cite in APA.',
    );
    await tester.pumpAndSettle();
    expect(find.text('12 / 20,000 characters'), findsOneWidget);
    await tester.tap(find.byKey(RuntimeProjectInstructionsScreen.saveKey));
    await tester.pumpAndSettle();

    final bytes = await store.readBytes(
      scope,
      WorkspacePath.parse('/project/AGENTS.md'),
    );
    expect(String.fromCharCodes(bytes), 'Cite in APA.');
    expect(
      find.text('Instructions saved. They apply from the next message.'),
      findsOneWidget,
    );
  });

  testWidgets('over the cap the meter warns what the agent will do', (
    tester,
  ) async {
    const scope = WorkspaceScopeBinding(projectId: 2);
    final store = FakeWorkspaceFileStore()
      ..seed(scope, '/project/AGENTS.md', 'x' * 20001);
    await pump(
      tester,
      const RuntimeProjectInstructionsScreen(
        projectId: 2,
        projectName: 'Thesis',
      ),
      store: store,
    );
    await tester.scrollUntilVisible(
      find.textContaining('Over the limit'),
      300,
      scrollable: find
          .ancestor(
            of: find.byType(TextField),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    expect(find.text('20,001 / 20,000 characters'), findsOneWidget);
  });

  testWidgets('leaving with unsaved instructions asks first', (tester) async {
    await pump(
      tester,
      Builder(
        builder: (context) => Center(
          child: TextButton(
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(
                builder: (_) => const RuntimeProjectInstructionsScreen(
                  projectId: 2,
                  projectName: 'Thesis',
                ),
              ),
            ),
            child: const Text('open'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
    await tester.enterText(
      find.byKey(RuntimeProjectInstructionsScreen.fieldKey),
      'Draft',
    );
    await tester.pumpAndSettle();
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('Discard your changes?'), findsOneWidget);
  });

  testWidgets('Add chats moves another chat into the project', (tester) async {
    await pump(tester, const RuntimeProjectDetailScreen(projectId: 1));
    await tester.tap(find.byKey(RuntimeProjectChatsTab.addChatsKey));
    await tester.pumpAndSettle();
    expect(find.text('Add chats to Croatia trip'), findsOneWidget);
    expect(find.text('Loose idea'), findsOneWidget);
    expect(find.text('Now in Thesis'), findsOneWidget);
    // Chats already in the project are not offered (the one listed is the
    // project's own chat list behind the sheet).
    expect(find.text('Ferry times'), findsOneWidget);
    expect(
      find.ancestor(
        of: find.text('Loose idea'),
        matching: find.byType(Interactive),
      ),
      findsOneWidget,
    );
  });

  testWidgets('with the flag on, the project chip opens the Files tab', (
    tester,
  ) async {
    await pump(
      tester,
      Builder(
        builder: (context) => Center(
          child: TextButton(
            onPressed: () =>
                ProjectFilesSheet.show(context: context, project: trip),
            child: const Text('chip'),
          ),
        ),
      ),
    );
    await tester.tap(find.text('chip'));
    await tester.pumpAndSettle();
    expect(find.byType(RuntimeProjectDetailScreen), findsOneWidget);
    expect(find.byType(ProjectFilesSheet), findsNothing);
    final filesTab = tester.widget<PillChip>(
      find.byKey(const ValueKey('runtimeProjects.tab.files')),
    );
    expect(filesTab.on, isTrue);
  });
}
