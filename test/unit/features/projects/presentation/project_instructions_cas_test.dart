// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';

import '../../../../helpers/test_database.dart';

void main() {
  late ProjectInstructionsStore instructions;
  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    final db = createTestDatabase();
    addTearDown(db.close);
    await db.customStatement("INSERT INTO projects(name) VALUES ('Project')");
    await db
        .into(db.appDataMigrations)
        .insertOnConflictUpdate(
          AppDataMigrationsCompanion.insert(
            migrationKey: 'workspace_project_files_v1',
            status: 'completed',
          ),
        );
    final root = await Directory.systemTemp.createTemp('instructions-cas-');
    addTearDown(() => root.delete(recursive: true));
    final paths = WorkspaceStoragePaths(root);
    final files = DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
    instructions = ProjectInstructionsStore(() async => files);
  });

  Matcher conflict() => throwsA(
    isA<WorkspaceException>().having(
      (error) => error.errorCode,
      'errorCode',
      AppErrorCode.workspaceRevisionConflict,
    ),
  );

  test(
    'instructions stale clear preserves a newer real workspace edit',
    () async {
      await instructions.save(1, 'Original');
      final older = await instructions.read(1);
      final newer = await instructions.save(
        1,
        'Newer',
        expectedRevision: older.revision,
      );
      await expectLater(
        instructions.save(1, '', expectedRevision: older.revision),
        conflict(),
      );
      final current = await instructions.read(1);
      expect(current.text, 'Newer');
      expect(current.revision, newer.revision);
    },
  );

  test(
    'instructions two absent editors cannot overwrite the first save',
    () async {
      final first = await instructions.read(1);
      final second = await instructions.read(1);
      expect(first.revision, isNull);
      expect(second.revision, isNull);
      await instructions.save(
        1,
        'First draft',
        expectedRevision: first.revision,
      );
      await expectLater(
        instructions.save(1, 'Second draft', expectedRevision: second.revision),
        conflict(),
      );
      expect((await instructions.read(1)).text, 'First draft');
    },
  );

  test(
    'instructions absent editor clear cannot delete a newly created file',
    () async {
      final absent = await instructions.read(1);
      await instructions.save(
        1,
        'Created meanwhile',
        expectedRevision: absent.revision,
      );
      await expectLater(
        instructions.save(1, '  ', expectedRevision: absent.revision),
        conflict(),
      );
      expect((await instructions.read(1)).text, 'Created meanwhile');
    },
  );
  test('instructions expected file UUID rejects delete/recreate ABA', () async {
    final first = await instructions.save(1, 'First lifetime');
    await instructions.save(
      1,
      '',
      expectedRevision: first.revision,
      expectedFileUuid: first.fileUuid,
    );
    final recreated = await instructions.save(1, 'Second lifetime');
    expect(recreated.revision, first.revision);
    expect(recreated.fileUuid, isNot(first.fileUuid));
    await expectLater(
      instructions.save(
        1,
        'Old edit',
        expectedRevision: first.revision,
        expectedFileUuid: first.fileUuid,
      ),
      conflict(),
    );
    await expectLater(
      instructions.save(
        1,
        '',
        expectedRevision: first.revision,
        expectedFileUuid: first.fileUuid,
      ),
      conflict(),
    );
    final current = await instructions.read(1);
    expect(current.text, 'Second lifetime');
    expect(current.fileUuid, recreated.fileUuid);
  });

  test('instructions blank absent clear is an unchanged no-op', () async {
    final cleared = await instructions.save(1, '  ');
    expect(cleared.revision, isNull);
    expect(cleared.fileUuid, isNull);
    final created = await instructions.save(1, 'First');
    expect(created.revision, 1);
  });
}
