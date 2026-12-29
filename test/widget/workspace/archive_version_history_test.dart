// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/agent/data/providers/runtime_hub_providers.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_memory_repository.dart';
import 'package:unboundchat/features/agent/domain/memory_store/legacy_archive_reader.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/screens/home_browser_screen.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

/// Home's version history, over the real workspace store, after an old
/// memory was deleted from the Assistant hub.
void main() {
  setUp(() async => initTestPreferences());

  testWidgets('version history no longer offers a deleted old memory', (
    tester,
  ) async {
    final (:overrides, :db) = createTestOverrides();
    addTearDown(db.close);
    final root = Directory('build/archive-version-history-test');
    late DriftWorkspaceFileStore store;
    await tester.runAsync(() async {
      if (await root.exists()) await root.delete(recursive: true);
      await root.create(recursive: true);
      final paths = WorkspaceStoragePaths(root);
      store = DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: LegacyProjectMountBackend(
          ProjectRepository(db, workspaceStorage: () async => paths),
        ),
      );
      await store.writeText(
        const WorkspaceScopeBinding(),
        runtimeHubMemoryArchivePath,
        '# Memory archive\n\n## decision\n\n'
        '### Hosting choice\nChose Hetzner.\n\n'
        '### Newsletter cadence\nEvery second Thursday.\n',
        actor: WorkspaceActor.migration,
      );
      final text = String.fromCharCodes(
        await store.readBytes(
          const WorkspaceScopeBinding(),
          runtimeHubMemoryArchivePath,
        ),
      );
      final hosting = parseRuntimeMemoryArchive(
        text,
      ).singleWhere((fact) => fact.title == 'Hosting choice');
      await RuntimeHubArchiveEraser(
        AgentMemoryRepository(db),
        () async => store,
      ).deleteFact(hosting);
    });
    addTearDown(() => root.delete(recursive: true));

    await tester.pumpWidget(
      createReducedMotionTestApp(
        overrides: [
          ...overrides,
          workspaceFileStoreProvider.overrideWith((ref) async => store),
          chatNowProvider.overrideWithValue(DateTime(2026, 9, 28, 12)),
        ],
        child: const HomeBrowserScreen(),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('More actions for memory-archive.md'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Version history'));
    await tester.pumpAndSettle();

    // The edit that removed the memory is the only version left to open or
    // restore.
    expect(find.text('Version 2'), findsOneWidget);
    expect(find.text('CURRENT'), findsOneWidget);
    expect(find.text('Version 1'), findsNothing);
    expect(find.text('Restore'), findsNothing);

    // Keep the real workspace watches through the assertions, then let Drift
    // finish deferred query cleanup before Flutter checks timers and the
    // database teardown waits for those queries.
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(Duration.zero);
  });
}
