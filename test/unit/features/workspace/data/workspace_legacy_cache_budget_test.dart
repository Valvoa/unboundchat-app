// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

final class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  @override
  Future<String?> getApplicationSupportPath() async => root.path;
}

final class _LegacyCacheReads extends QueryInterceptor {
  int returnedChars = 0;
  int largestString = 0;
  int returnedRows = 0;
  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.toLowerCase().contains('project_files')) {
      returnedRows += rows.length;
      for (final row in rows) {
        for (final value in row.values) {
          if (value is String) {
            returnedChars += value.length;
            if (value.length > largestString) largestString = value.length;
          }
        }
      }
    }
    return rows;
  }
}

void main() {
  const scope = WorkspaceScopeBinding(projectId: 1);
  final path = WorkspacePath.parse('/project/cache.txt');
  late Directory root;
  late AppDatabase db;
  late DriftWorkspaceFileStore store;
  late _LegacyCacheReads reads;
  late PathProviderPlatform previousPaths;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    root = await Directory.systemTemp.createTemp('workspace-legacy-cache-');
    previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _Paths(root);
    AppDirectories.clearCache();
    reads = _LegacyCacheReads();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(reads));
    await db.customStatement(
      "INSERT INTO projects (id, name) VALUES (1, 'legacy')",
    );
    final vault = await AppDirectories.getProjectVaultsDirectory(
      identity: db.localDataIdentity,
    );
    final bytes = File(p.join(vault.path, 'owned', 'cache.txt'));
    await bytes.parent.create(recursive: true);
    await bytes.writeAsString('owned legacy bytes');
    await db
        .into(db.projectFiles)
        .insert(
          ProjectFilesCompanion.insert(
            projectId: 1,
            filePath: bytes.path,
            fileName: 'cache.txt',
            kind: ProjectFileKind.document,
            fileSize: 18,
            mimeType: const Value('text/plain'),
          ),
        );
    // Restored legacy data can retain a cache larger than today's policy.
    // The real app-owned native bytes and legacy routing stay unchanged.
    await db.customStatement(
      "UPDATE project_files SET extracted_text = replace(hex(zeroblob(?)), '00', 'x') WHERE file_name = 'cache.txt'",
      [WorkspaceTextReader.maxSourceBytes + 1],
    );
    final storage = WorkspaceStoragePaths(
      Directory(p.join(root.path, 'workspace')),
    );
    store = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );
    reads.returnedChars = 0;
    reads.largestString = 0;
    reads.returnedRows = 0;
  });

  tearDown(() async {
    await db.close();
    AppDirectories.clearCache();
    PathProviderPlatform.instance = previousPaths;
    await root.delete(recursive: true);
  });

  void boundedProjection() {
    printOnFailure(
      'legacy cache SQL-to-Dart returnedChars=${reads.returnedChars} largestString=${reads.largestString}',
    );
    expect(reads.returnedChars, lessThanOrEqualTo(4096));
    expect(reads.largestString, lessThanOrEqualTo(4096));
  }

  final tooLarge = throwsA(
    isA<WorkspaceException>().having(
      (error) => error.errorCode,
      'errorCode',
      AppErrorCode.workspaceTooLarge,
    ),
  );

  test('legacy workspace stat does not hydrate oversized cache', () async {
    expect((await store.stat(scope, path))?.path, path);
    boundedProjection();
  });

  test('legacy workspace native byte read does not hydrate cache', () async {
    expect(
      utf8.decode(await store.readBytes(scope, path)),
      'owned legacy bytes',
    );
    boundedProjection();
  });

  test('legacy workspace text refuses cache before SQL hydration', () async {
    await expectLater(store.readText(scope, path), tooLarge);
    boundedProjection();
  });

  test('legacy workspace search refuses cache before SQL hydration', () async {
    await expectLater(
      store.scan(scope, WorkspaceSearchQuery(root: path, pattern: 'x')),
      tooLarge,
    );
    boundedProjection();
  });

  test(
    'legacy small cache preserves text, search and generic content semantics',
    () async {
      const cache = 'cache first\nneedle cached';
      const metadata = '{"preserved":true}';
      await db.customStatement(
        "UPDATE project_files SET extracted_text = ?, metadata = ? WHERE file_name = 'cache.txt'",
        [cache, metadata],
      );
      expect((await store.readText(scope, path)).text, cache);
      final scan = await store.scan(
        scope,
        WorkspaceSearchQuery(root: path, pattern: 'needle'),
      );
      expect(scan.hits.single.line, 2);
      expect(scan.hits.single.preview, 'needle cached');
      final generic = await ProjectRepository(
        db,
      ).findFileByName(projectId: 1, fileName: path.name);
      expect(generic?.extractedText, cache);
      expect(generic?.metadata, metadata);
      boundedProjection();
    },
  );

  test(
    'legacy cache budget counts encoded Unicode before SQL hydration',
    () async {
      await db.customStatement(
        "UPDATE project_files SET extracted_text = replace(hex(zeroblob(?)), '00', 'é') WHERE file_name = 'cache.txt'",
        [WorkspaceTextReader.maxSourceBytes ~/ 2 + 1],
      );
      await expectLater(store.readText(scope, path), tooLarge);
      await expectLater(
        store.scan(scope, WorkspaceSearchQuery(root: path, pattern: 'é')),
        tooLarge,
      );
      boundedProjection();
    },
  );

  test(
    'legacy workspace list transfers metadata without oversized cache',
    () async {
      final entries = await store.list(
        scope,
        WorkspacePath.parse('/project'),
        limit: 1,
      );
      expect(entries.single.path, path);
      expect(reads.returnedRows, 1);
      boundedProjection();
    },
  );

  test(
    'legacy metadata watch applies file root before its SQL row limit',
    () async {
      await db
          .into(db.projectFiles)
          .insert(
            ProjectFilesCompanion.insert(
              projectId: 1,
              filePath: 'unused-metadata-locator',
              fileName: 'a.txt',
              kind: ProjectFileKind.document,
              fileSize: 0,
            ),
          );
      final entries = await store.watchFiles(scope, path, limit: 1).first;
      expect(entries.single.path, path);
      expect(reads.returnedRows, 1);
      boundedProjection();
    },
  );
}
