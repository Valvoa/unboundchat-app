// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_text_reader.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/runtime/tools/files/file_text_slice_cache.dart';

final class _CacheReads extends QueryInterceptor {
  int returnedChars = 0;
  int largestString = 0;

  void reset() {
    returnedChars = 0;
    largestString = 0;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.toLowerCase().contains('workspace_files')) {
      // Observe all projected strings, independently of SQL alias names. A
      // renamed/truncated cache projection must not evade the owning budget.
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
  const scope = WorkspaceScopeBinding();
  final path = WorkspacePath.parse('/home/cache.txt');
  late AppDatabase db;
  late Directory root;
  late DriftWorkspaceFileStore store;
  late _CacheReads reads;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    reads = _CacheReads();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(reads));
    root = await Directory.systemTemp.createTemp('workspace-cache-budget-');
    final storage = WorkspaceStoragePaths(root);
    store = DriftWorkspaceFileStore(
      db,
      storage,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => storage),
      ),
    );
    await store.writeText(
      scope,
      path,
      'owned bytes',
      actor: WorkspaceActor.user,
    );
    // A restored/legacy cache can exceed current extraction policy. Keep its
    // real immutable current bytes and revision intact; only poison the cache.
    await db.customStatement(
      "UPDATE workspace_files SET extracted_text = replace(hex(zeroblob(?)), '00', 'x') WHERE path = 'cache.txt'",
      [WorkspaceTextReader.maxSourceBytes + 1],
    );
    reads.reset();
  });

  tearDown(() async {
    await db.close();
    await root.delete(recursive: true);
  });

  void boundedProjection() {
    printOnFailure(
      'workspace cache SQL-to-Dart returnedChars=${reads.returnedChars} largestString=${reads.largestString}',
    );
    // Metadata and refusal flags fit here. Refusing after transferring a 25MiB
    // prefix or full cache is not protection at the SQL-to-Dart boundary.
    expect(reads.returnedChars, lessThanOrEqualTo(4096));
    expect(reads.largestString, lessThanOrEqualTo(4096));
  }

  test('warm slices do not hydrate the full stored preview again', () async {
    final preview = List.generate(2000, (i) => '$i ${'x' * 100}').join('\n');
    await db.customStatement(
      "UPDATE workspace_files SET extracted_text=? WHERE path='cache.txt'",
      [preview],
    );
    final cache = FileTextSliceCache();
    expect(
      (await store.readText(scope, path, cache: cache, limit: 1)).text,
      '0 ${'x' * 100}',
    );
    expect(reads.largestString, preview.length);
    reads.reset();
    final tail = await store.readText(
      scope,
      path,
      cache: cache,
      offset: 2000,
      limit: 1,
    );
    expect(tail.text, '1999 ${'x' * 100}');
    boundedProjection();
  });

  test(
    'workspace oversized cache stat returns metadata without hydrating payload',
    () async {
      final entry = await store.stat(scope, path);
      expect(entry?.path, path);
      expect(entry?.revision, 1);
      boundedProjection();
    },
  );

  test(
    'workspace oversized cache byte read keeps native bytes without cache hydration',
    () async {
      expect(utf8.decode(await store.readBytes(scope, path)), 'owned bytes');
      boundedProjection();
    },
  );

  test(
    'workspace oversized cache text read refuses before SQL-to-Dart hydration',
    () async {
      await expectLater(
        store.readText(scope, path),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
      boundedProjection();
    },
  );

  test(
    'workspace oversized cache search refuses before SQL-to-Dart hydration',
    () async {
      await expectLater(
        store.scan(scope, WorkspaceSearchQuery(root: path, pattern: 'x')),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
      boundedProjection();
    },
  );

  test(
    'workspace cached Unicode admission counts encoded bytes before hydration',
    () async {
      await db.customStatement(
        "UPDATE workspace_files SET extracted_text = replace(hex(zeroblob(?)), '00', char(128512)) WHERE path = 'cache.txt'",
        [WorkspaceTextReader.maxSourceBytes ~/ 4 + 1],
      );
      reads.reset();
      await expectLater(
        store.readText(scope, path),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'errorCode',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
      boundedProjection();
    },
  );

  test(
    'workspace oversized cache can be replaced without losing owned revision bytes',
    () async {
      final edited = await store.writeText(
        scope,
        path,
        'replacement',
        actor: WorkspaceActor.user,
        expectedRevision: 1,
      );
      expect(edited.revision, 2);
      expect(
        (await store.revisions(
          scope,
          path,
        )).map((revision) => revision.revision),
        [1, 2],
      );
      expect(
        utf8.decode(await store.readRevision(scope, path, 1)),
        'owned bytes',
      );
      expect((await store.readText(scope, path)).text, 'replacement');
    },
  );
}
