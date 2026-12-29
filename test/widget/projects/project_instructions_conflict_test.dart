// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/projects/presentation/screens/runtime_project_instructions_screen.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../helpers/reduced_motion_test_app.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> _joinUntil(WidgetTester tester, bool Function() ready) async {
  for (var attempt = 0; attempt < 100 && !ready(); attempt++) {
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 5)),
    );
    await tester.pump();
  }
  expect(ready(), isTrue);
}

void main() {
  setUp(() async => initTestPreferences());

  for (final absent in [false, true]) {
    testWidgets(
      absent
          ? 'an absent instructions editor shows a first-save conflict'
          : 'stale instructions clear shows conflict and preserves newer bytes',
      (tester) async {
        final (:overrides, :db) = createTestOverrides();
        Directory? root;
        late ProjectInstructionsStore instructions;
        try {
          await tester.runAsync(() async {
            root = await Directory.systemTemp.createTemp(
              'instructions-ui-cas-',
            );
            await db.customStatement(
              "INSERT INTO projects(id,name) VALUES(1,'Project')",
            );
            await db.customStatement(
              "INSERT INTO app_data_migrations(migration_key,status) "
              "VALUES('workspace_project_files_v1','completed')",
            );
            final paths = WorkspaceStoragePaths(root!);
            final projects = ProjectRepository(
              db,
              workspaceStorage: () async => paths,
            );
            final files = DriftWorkspaceFileStore(
              db,
              paths,
              legacyProjects: LegacyProjectMountBackend(projects),
            );
            instructions = ProjectInstructionsStore(() async => files);
            if (!absent) await instructions.save(1, 'Original');
          });
          await tester.pumpWidget(
            createReducedMotionTestApp(
              overrides: [
                ...overrides,
                projectInstructionsStoreProvider.overrideWithValue(
                  instructions,
                ),
              ],
              child: const RuntimeProjectInstructionsScreen(
                projectId: 1,
                projectName: 'Project',
              ),
            ),
          );
          final field = find.byKey(RuntimeProjectInstructionsScreen.fieldKey);
          await _joinUntil(tester, () => field.evaluate().isNotEmpty);
          expect(
            tester.widget<TextField>(field).controller!.text,
            absent ? '' : 'Original',
          );
          final newer = await tester.runAsync(
            () => instructions.save(
              1,
              'Saved elsewhere',
              expectedRevision: absent ? null : 1,
            ),
          );
          await tester.enterText(field, absent ? 'My draft' : '');
          await tester.pump();
          await tester.tap(
            find.byKey(RuntimeProjectInstructionsScreen.saveKey),
          );
          final l10n = AppLocalizations.of(tester.element(field))!;
          final conflict = find.text(l10n.runtimeProjectsInstructionsConflict);
          await _joinUntil(tester, () => conflict.evaluate().isNotEmpty);
          final current = await tester.runAsync(() => instructions.read(1));
          expect(current!.text, 'Saved elsewhere');
          expect(current.revision, newer!.revision);
          expect(current.fileUuid, newer.fileUuid);
          expect(
            tester.widget<TextField>(field).controller!.text,
            absent ? 'My draft' : '',
          );
          expect(
            find.text(l10n.runtimeProjectsInstructionsSaved),
            findsNothing,
          );
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
          await tester.runAsync(() async {
            await db.close();
            if (root != null) await root!.delete(recursive: true);
          });
        }
      },
    );
  }
}
