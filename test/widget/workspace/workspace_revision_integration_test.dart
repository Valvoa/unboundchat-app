// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/scenario_keys.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_history_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/runtime/runtime_run_visibility.dart';
import 'package:unboundchat/features/agent/presentation/widgets/agent_run_detail_sheet.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_activity_keys.dart';
import 'package:unboundchat/features/agent/presentation/widgets/runtime_v2/runtime_learning_receipts.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/revisions/data/providers/revision_compare_provider.dart';
import 'package:unboundchat/features/revisions/presentation/widgets/revision_compare_sheet.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';
import 'package:unboundchat/features/workspace/presentation/widgets/workspace_file_dialogs.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> _compareThroughRealSheet(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Compare revisions').first);
  await tester.pumpAndSettle();
  final sheetFinder = find.byType(RevisionCompareSheet);
  expect(sheetFinder, findsOneWidget);
  final sheet = tester.widget<RevisionCompareSheet>(sheetFinder);
  final container = ProviderScope.containerOf(tester.element(sheetFinder));
  final revisions = await tester.runAsync(
    () => container.read(revisionSummariesProvider(sheet.target).future),
  );
  expect(revisions!.map((revision) => revision.revisionNumber), [1, 2]);
  await tester.pumpAndSettle();
  await tester.tap(
    find.byKey(const ValueKey(ScenarioKeys.revisionCompareRunButton)),
  );
  // Native descriptor and SQLite futures need a real event loop; retain the
  // actual UI action and controller while waiting for its rendered result.
  final result = find.byKey(const ValueKey(ScenarioKeys.revisionCompareResult));
  for (var attempt = 0; attempt < 100 && result.evaluate().isEmpty; attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  expect(result, findsOneWidget);
  expect(find.text('Changes found'), findsOneWidget);
  expect(find.text('- before'), findsOneWidget);
  expect(find.text('+ after'), findsOneWidget);
}

void main() {
  setUp(() async => initTestPreferences());

  for (final projectScoped in [false, true]) {
    final scopeName = projectScoped ? 'project' : 'Home';
    testWidgets('workspace revision history offers real $scopeName comparison', (
      tester,
    ) async {
      final (:overrides, :db) = createTestOverrides();
      Directory? root;
      try {
        late DriftWorkspaceFileStore files;
        late WorkspaceEntry entry;
        late WorkspaceLocation location;
        await tester.runAsync(() async {
          root = await Directory.systemTemp.createTemp(
            'workspace-revision-history-',
          );
          final storage = WorkspaceStoragePaths(root!);
          final projects = ProjectRepository(
            db,
            workspaceStorage: () async => storage,
          );
          files = DriftWorkspaceFileStore(
            db,
            storage,
            legacyProjects: LegacyProjectMountBackend(projects),
          );
          await db.customStatement(
            "INSERT INTO app_data_migrations (migration_key, status) VALUES ('workspace_project_files_v1', 'completed')",
          );
          final projectId = projectScoped
              ? (await projects.createProject(name: 'Native project')).id
              : null;
          final path = WorkspacePath.parse(
            projectScoped ? '/project/history.txt' : '/home/history.txt',
          );
          location = projectScoped
              ? WorkspaceLocation.project(projectId!, path)
              : WorkspaceLocation.home(path);
          await files.writeText(
            location.scope,
            path,
            'before\nshared',
            actor: WorkspaceActor.user,
          );
          entry = await files.writeText(
            location.scope,
            path,
            'after\nshared',
            actor: WorkspaceActor.user,
            expectedRevision: 1,
          );
          expect(
            (await files.revisions(
              location.scope,
              path,
            )).map((r) => r.revision),
            [1, 2],
          );
          expect(await db.select(db.projectFiles).get(), isEmpty);
        });
        await tester.pumpWidget(
          createReducedMotionTestApp(
            overrides: [
              ...overrides,
              workspaceFileStoreProvider.overrideWith((ref) async => files),
            ],
            child: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () => showWorkspaceRevisionsSheet(
                    context,
                    location,
                    entry: entry,
                    onOpen: (_) {},
                    onRestore: (_) async {},
                  ),
                  child: const Text('Open owned history'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('Open owned history'));
        await tester.pumpAndSettle();
        final context = tester.element(find.text('Version history'));
        final container = ProviderScope.containerOf(context);
        await tester.runAsync(
          () => container.read(workspaceRevisionsProvider(location).future),
        );
        await tester.pumpAndSettle();
        expect(find.text('Version 1'), findsOneWidget);
        expect(find.text('Version 2'), findsOneWidget);
        expect(find.byTooltip('Compare revisions'), findsWidgets);
        await _compareThroughRealSheet(tester);
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump();
        await tester.runAsync(() async {
          await db.close();
          if (root != null) await root!.delete(recursive: true);
        });
      }
    });

    testWidgets(
      'workspace run resources expose native $scopeName revisions from actual v2 detail',
      (tester) async {
        final (:overrides, :db) = createTestOverrides();
        Directory? root;
        ProviderContainer? ownedContainer;
        try {
          late DriftWorkspaceFileStore files;
          late ProjectRepository projects;
          late AgentRunRepository runs;
          late AgentRun run;
          await tester.runAsync(() async {
            root = await Directory.systemTemp.createTemp(
              'workspace-run-revisions-',
            );
            final storage = WorkspaceStoragePaths(root!);
            projects = ProjectRepository(
              db,
              workspaceStorage: () async => storage,
            );
            files = DriftWorkspaceFileStore(
              db,
              storage,
              legacyProjects: LegacyProjectMountBackend(projects),
            );
            runs = AgentRunRepository(db);
            run = await runs.createRun(
              query: 'fixture request',
              title: 'Native revision run',
              runType: runtimeV2LiveRunType,
            );
            await (db.update(
              db.agentRuns,
            )..where((row) => row.id.equals(run.id))).write(
              AgentRunsCompanion(
                status: const Value(AgentRunStatus.completed),
                completedAt: Value(DateTime.now()),
                resultMarkdown: const Value('Fixture complete.'),
              ),
            );
            run = await runs.getRun(run.id);
            await db.customStatement(
              "INSERT INTO app_data_migrations (migration_key, status) VALUES ('workspace_project_files_v1', 'completed')",
            );
            final projectId = projectScoped
                ? (await projects.createProject(name: 'Native project')).id
                : null;
            final scope = WorkspaceScopeBinding(projectId: projectId);
            final path = WorkspacePath.parse(
              projectScoped ? '/project/run-notes.txt' : '/home/run-notes.txt',
            );
            await files.writeText(
              scope,
              path,
              'before\nshared',
              actor: WorkspaceActor.agent,
              originRunId: run.id,
            );
            await files.writeText(
              scope,
              path,
              'after\nshared',
              actor: WorkspaceActor.agent,
              originRunId: run.id,
              expectedRevision: 1,
            );
            final native = await (db.select(
              db.workspaceFileRevisions,
            )..where((row) => row.originRunId.equals(run.id))).get();
            expect(native.map((revision) => revision.revisionNumber), [1, 2]);
            expect(await db.select(db.projectFileRevisions).get(), isEmpty);
          });
          await tester.runAsync(() async {
            ownedContainer = ProviderContainer(
              overrides: [
                ...overrides,
                projectRepositoryProvider.overrideWithValue(projects),
                agentRunRepositoryProvider.overrideWithValue(runs),
                workspaceFileStoreProvider.overrideWith((ref) async => files),
                runtimeLearningReceiptSourceProvider.overrideWithValue(
                  const UnavailableRuntimeLearningReceiptSource(),
                ),
              ],
            );
            // Start real durable query subscriptions outside Flutter's fake
            // timer zone, and retain them until the widget owner is disposed.
            final container = ownedContainer!;
            container.listen(agentRunDetailProvider(run.id), (_, _) {});
            container.listen(agentRunTimelineProvider(run.syncId!), (_, _) {});
            container.listen(
              agentRunProjectFileRevisionsProvider(run.id),
              (_, _) {},
            );
            container.listen(
              agentRunWorkspaceRevisionsProvider((run.id, run.syncId!, 0)),
              (_, _) {},
            );
            final resources = await container.read(
              agentRunWorkspaceRevisionsProvider((
                run.id,
                run.syncId!,
                0,
              )).future,
            );
            expect(resources.total, 2);
            expect(resources.items.map((item) => item.revision).toSet(), {
              1,
              2,
            });
            await container.read(agentRunDetailProvider(run.id).future);
            await container.read(agentRunTimelineProvider(run.syncId!).future);
            expect(
              await container.read(
                agentRunProjectFileRevisionsProvider(run.id).future,
              ),
              isEmpty,
            );
          });
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: ownedContainer!,
              child: createReducedMotionTestApp(
                overrides: const [],
                child: Scaffold(body: AgentRunDetailSheet(runId: run.id)),
              ),
            ),
          );
          await tester.pumpAndSettle();
          expect(
            find.byKey(const ValueKey(RuntimeActivityKeys.detail)),
            findsOneWidget,
          );
          final resources = find.byKey(
            const ValueKey('${ScenarioKeys.agentRunFilesButton}.workspace'),
          );
          expect(resources, findsOneWidget);
          await tester.tap(resources);
          await tester.pumpAndSettle();
          expect(find.textContaining('run-notes.txt'), findsWidgets);
          expect(find.byTooltip('Compare revisions'), findsWidgets);
          await _compareThroughRealSheet(tester);
        } finally {
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
          await tester.runAsync(() async {
            ownedContainer?.dispose();
            await db.close();
            if (root != null) await root!.delete(recursive: true);
          });
        }
      },
    );
  }
}
