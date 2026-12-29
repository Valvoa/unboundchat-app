// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/agent/presentation/settings/runtime_soul_store.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';

import '../../../../../helpers/test_database.dart';

class _CapturedSoulFiles extends DriftWorkspaceFileStore {
  _CapturedSoulFiles(DriftWorkspaceFileStore files)
    : super(files.db, files.storage, legacyProjects: files.legacyProjects);
  int captures = 0;
  Future<void> Function()? afterCapture;
  Future<void> Function()? afterStat;

  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async {
    final entry = await super.stat(scope, path);
    await afterStat?.call();
    return entry;
  }

  @override
  Future<WorkspaceByteSnapshot> readByteSnapshot(
    WorkspaceScopeBinding scope,
    WorkspacePath path, {
    int maxBytes = 25 * 1024 * 1024,
    String? expectedFileUuid,
    int? expectedRevision,
    int? historicalRevision,
    void Function()? checkCurrent,
  }) async {
    captures++;
    final selected = await super.readByteSnapshot(
      scope,
      path,
      maxBytes: maxBytes,
      expectedFileUuid: expectedFileUuid,
      expectedRevision: expectedRevision,
      historicalRevision: historicalRevision,
      checkCurrent: checkCurrent,
    );
    await afterCapture?.call();
    return selected;
  }
}

void main() {
  late DriftWorkspaceFileStore files;
  late WorkspaceRuntimeSoulStore store;

  setUp(() async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final root = Directory('build/runtime-soul-store-test');
    if (await root.exists()) await root.delete(recursive: true);
    await root.create(recursive: true);
    addTearDown(() => root.delete(recursive: true));
    files = DriftWorkspaceFileStore(
      db,
      WorkspaceStoragePaths(root),
      legacyProjects: LegacyProjectMountBackend(ProjectRepository(db)),
    );
    store = WorkspaceRuntimeSoulStore(() async => files);
  });

  test('a missing file reads as the built-in identity', () async {
    final document = await store.read();
    expect(document.isCustom, isFalse);
    expect(document.revision, isNull);
  });

  test('saves where the runtime reads it, as the user', () async {
    final saved = await store.save('# Soul\nYou are Ada.\n');
    expect(saved.isCustom, isTrue);

    // The file sits where the runtime reads it (contract D12).
    final page = await files.readText(
      const WorkspaceScopeBinding(),
      WorkspaceRuntimeSoulStore.path,
    );
    expect(page.text.trim(), '# Soul\nYou are Ada.');
    final entry = await files.stat(
      const WorkspaceScopeBinding(),
      WorkspaceRuntimeSoulStore.path,
    );
    expect(entry!.lastWriter, WorkspaceActor.user);

    final reread = await store.read();
    expect(reread.text, '# Soul\nYou are Ada.\n');
    expect(reread.revision, saved.revision);
  });

  test('a save from a stale revision is refused, not overwritten', () async {
    final first = await store.save('one');
    await store.save('two', expectedRevision: first.revision);
    await expectLater(
      store.save('three', expectedRevision: first.revision),
      throwsA(
        isA<WorkspaceException>().having(
          (error) => error.errorCode,
          'errorCode',
          AppErrorCode.workspaceRevisionConflict,
        ),
      ),
    );
    expect((await store.read()).text, 'two');
  });

  test('blank save cannot delete a newer identity', () async {
    final original = await store.save('one');
    await store.save('another writer', expectedRevision: original.revision);
    await expectLater(
      store.save(' \n', expectedRevision: original.revision),
      throwsA(
        isA<WorkspaceException>().having(
          (e) => e.errorCode,
          'code',
          AppErrorCode.workspaceRevisionConflict,
        ),
      ),
    );
    expect((await store.read()).text, 'another writer');
  });

  for (final draft in ['new identity', ' \n']) {
    test(
      'missing-file editor cannot overwrite a concurrent creation: $draft',
      () async {
        final missing = await store.read();
        await store.save('another writer');
        await expectLater(
          store.save(draft, expectedRevision: missing.revision),
          throwsA(
            isA<WorkspaceException>().having(
              (e) => e.errorCode,
              'code',
              AppErrorCode.workspaceRevisionConflict,
            ),
          ),
        );
        expect((await store.read()).text, 'another writer');
      },
    );
  }

  test('a blank save removes the file; clear is idempotent', () async {
    final original = await store.save('You are Ada.');
    final blank = await store.save('  \n', expectedRevision: original.revision);
    expect(blank.isCustom, isFalse);
    expect(
      await files.stat(
        const WorkspaceScopeBinding(),
        WorkspaceRuntimeSoulStore.path,
      ),
      isNull,
    );
    expect((await store.read()).isCustom, isFalse);
    await store.clear();
    expect((await store.read()).isCustom, isFalse);
  });

  test('an identity can be written again after it was removed', () async {
    await store.save('You are Ada.');
    await store.clear();
    final again = await store.save('You are Grace.');
    expect(again.isCustom, isTrue);
    expect((await store.read()).text, 'You are Grace.');
  });

  for (final initiallyMissing in [false, true]) {
    test(
      'clear guards its observed file when missing=$initiallyMissing',
      () async {
        final original = initiallyMissing
            ? RuntimeSoulDocument.missing
            : await store.save('original');
        final captured = _CapturedSoulFiles(files);
        captured.afterStat = () async {
          captured.afterStat = null;
          await store.save(
            'another writer',
            expectedRevision: original.revision,
          );
        };
        final clearer = WorkspaceRuntimeSoulStore(() async => captured);
        await expectLater(
          clearer.clear(),
          throwsA(
            isA<WorkspaceException>().having(
              (e) => e.errorCode,
              'code',
              AppErrorCode.workspaceRevisionConflict,
            ),
          ),
        );
        expect((await store.read()).text, 'another writer');
      },
    );
  }

  for (final draft in ['stale replacement', '']) {
    test(
      'selected SOUL lifetime protects $draft from a replacement file',
      () async {
        final original = await store.save('original');
        await store.clear();
        final replacement = await store.save('replacement');
        expect(replacement.fileUuid, isNot(original.fileUuid));
        await expectLater(
          store.save(
            draft,
            expectedRevision: replacement.revision,
            expectedFileUuid: original.fileUuid,
          ),
          throwsA(
            isA<WorkspaceException>().having(
              (e) => e.errorCode,
              'code',
              AppErrorCode.workspaceRevisionConflict,
            ),
          ),
        );
        expect((await store.read()).text, 'replacement');
      },
    );
  }
  for (final multibyte in [false, true]) {
    for (final extra in [0, 1]) {
      test(
        'Soul save bounds UTF8 bytes multibyte=$multibyte extra=$extra',
        () async {
          final prefix = multibyte
              ? 'é' * (WorkspaceRuntimeSoulStore.maxBytes ~/ 2)
              : 'x' * WorkspaceRuntimeSoulStore.maxBytes;
          final text = prefix + 'x' * extra;
          if (extra == 0) {
            await store.save(text);
            expect((await store.read()).text, text);
          } else {
            final original = await store.save('original');
            await expectLater(
              store.save(text, expectedRevision: original.revision),
              throwsA(
                isA<WorkspaceException>().having(
                  (e) => e.errorCode,
                  'code',
                  AppErrorCode.workspaceTooLarge,
                ),
              ),
            );
            expect((await store.read()).text, 'original');
          }
        },
      );
    }
  }

  test(
    'Soul metadata and entire text share one selected revision despite head rewrite',
    () async {
      final original = List.generate(2105, (i) => 'old$i').join('\n');
      await store.save(original);
      final captured = _CapturedSoulFiles(files);
      captured.afterCapture = () async {
        captured.afterCapture = null;
        await store.save('new head', expectedRevision: 1);
      };
      final editor = WorkspaceRuntimeSoulStore(() async => captured);
      final selected = await editor.read();
      expect(selected.text, original);
      expect(selected.revision, 1);
      expect(captured.captures, 1);
      await expectLater(
        editor.save('stale edit', expectedRevision: selected.revision),
        throwsA(
          isA<WorkspaceException>().having(
            (e) => e.errorCode,
            'category',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect((await store.read()).text, 'new head');
    },
  );

  test(
    'Soul editor keeps explicit shipped malformedUTF8 observation without cache',
    () async {
      await files.writeBytes(
        const WorkspaceScopeBinding(),
        WorkspaceRuntimeSoulStore.path,
        Uint8List.fromList([65, 0xff, 66]),
        actor: WorkspaceActor.user,
        mimeType: 'text/markdown',
      );
      final selected = await store.read();
      expect(selected.text, utf8.decode([65, 0xff, 66], allowMalformed: true));
      expect(selected.revision, 1);
    },
  );
}
