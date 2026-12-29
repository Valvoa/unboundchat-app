// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show ProjectFileKind;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/projects/presentation/providers/runtime_project_providers.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/data/workspace_providers.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/features/workspace/presentation/providers/workspace_browser_providers.dart';

import '../../../../helpers/fake_workspace_file_store.dart';
import '../../../../helpers/native_file_delegate.dart';
import '../../../../helpers/service_failure_logs.dart';

String _uuid(int index) =>
    '00000000-0000-4000-8000-${index.toString().padLeft(12, '0')}';

WorkspaceFilesCompanion _file(
  int index,
  String path, {
  int? project,
  String? text,
  int byteSize = 0,
}) => WorkspaceFilesCompanion.insert(
  fileUuid: _uuid(index),
  scope: project == null ? 'home' : 'project',
  projectId: Value(project),
  path: path,
  name: path.split('/').last,
  kind: 'document',
  sizeBytes: text == null ? byteSize : utf8.encode(text).length,
  storagePath: '${_uuid(index)}/1.blob',
  extractedText: Value(text),
  origin: 'user',
);

final class _WorkspaceReads extends QueryInterceptor {
  int rows = 0;
  int queries = 0;

  void reset() {
    rows = 0;
    queries = 0;
  }

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    if (statement.toLowerCase().contains('workspace_files')) {
      queries++;
      rows += result.length;
    }
    return result;
  }
}

final class _CountFileReads extends NativeFileDelegate {
  _CountFileReads(super.native, this.count);
  final void Function() count;

  @override
  Future<Uint8List> readAsBytes() {
    count();
    return super.readAsBytes();
  }

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) {
    // Native openRead creates File(path).open in its subscription: count that
    // descriptor, not the stream factory too. Native readAsBytes calls its
    // own native instance's open, so its outer override above counts it once.
    if (mode == FileMode.read) count();
    return super.open(mode: mode);
  }
}

void main() {
  late AppDatabase db;
  late Directory root;
  late DriftWorkspaceFileStore store;
  late _WorkspaceReads reads;
  final subscriptions = <StreamSubscription<List<WorkspaceEntry>>>[];

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    reads = _WorkspaceReads();
    db = AppDatabase.forTesting(NativeDatabase.memory().interceptWith(reads));
    root = await Directory.systemTemp.createTemp('workspace-scale-');
    final paths = WorkspaceStoragePaths(root);
    store = DriftWorkspaceFileStore(
      db,
      paths,
      legacyProjects: LegacyProjectMountBackend(
        ProjectRepository(db, workspaceStorage: () async => paths),
      ),
    );
    await db.customStatement("INSERT INTO projects (name) VALUES ('one')");
    await db.customStatement("INSERT INTO projects (name) VALUES ('two')");
    await db.customStatement(
      "INSERT INTO app_data_migrations (migration_key, status) "
      "VALUES ('workspace_project_files_v1', 'completed')",
    );
  });

  tearDown(() async {
    for (final subscription in subscriptions) {
      await subscription.cancel();
    }
    subscriptions.clear();
    await db.close();
    await root.delete(recursive: true);
  });

  test(
    '1200 folder entries expose continuation instead of a silent cap',
    () async {
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          for (var i = 0; i < 1200; i++)
            _file(i + 1, 'large/f${i.toString().padLeft(4, '0')}.txt'),
        ]),
      );
      final container = ProviderContainer(
        overrides: [
          workspaceFileStoreProvider.overrideWith((ref) async => store),
        ],
      );
      addTearDown(container.dispose);
      final location = WorkspaceLocation.home(
        WorkspacePath.parse('/home/large'),
      );
      final subscription = container.listen(
        workspaceFolderProvider(location),
        (_, _) {},
      );
      addTearDown(subscription.close);
      final first = await container.read(
        workspaceFolderProvider(location).future,
      );
      expect(first.entries, hasLength(500));
      expect(first.hasMore, isTrue);
      final controller = container.read(
        workspaceFolderProvider(location).notifier,
      );
      await Future<void>.delayed(const Duration(milliseconds: 30));
      await controller.showMore();
      final second = container
          .read(workspaceFolderProvider(location))
          .requireValue;
      expect(second.entries, hasLength(1000));
      expect(second.hasMore, isTrue);
      expect(
        second.entries.take(500).map((e) => e.path.relative),
        first.entries.map((e) => e.path.relative),
      );
      await controller.showMore();
      final third = container
          .read(workspaceFolderProvider(location))
          .requireValue;
      expect(third.entries, hasLength(1200));
      expect(third.hasMore, isFalse);
      expect(
        third.entries.map((e) => e.path.relative).toSet(),
        hasLength(1200),
      );
      // Mutations outside the first page must still refresh the loaded window.
      await db.into(db.workspaceFiles).insert(_file(1201, 'large/f1200.txt'));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(
        container.read(workspaceFolderProvider(location)).requireValue.entries,
        hasLength(1201),
      );
    },
  );

  test(
    '6000-node tree reports truncation and a hidden folder opens directly',
    () async {
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          for (var i = 0; i < 6000; i++)
            _file(
              i + 1,
              '${i < 5000 ? 'first' : 'last'}/f${i.toString().padLeft(4, '0')}.txt',
            ),
        ]),
      );
      final container = ProviderContainer(
        overrides: [
          workspaceFileStoreProvider.overrideWith((ref) async => store),
        ],
      );
      addTearDown(container.dispose);
      final location = WorkspaceLocation.home(WorkspacePath.parse('/home'));
      final sub = container.listen(workspaceTreeProvider(location), (_, _) {});
      addTearDown(sub.close);
      final tree = await container.read(workspaceTreeProvider(location).future);
      expect(tree, hasLength(5000));
      expect(tree.truncated, isTrue);
      expect(tree.firstHidden!.parent, WorkspacePath.parse('/home/last'));
      final page = await store.listFolderPage(
        location.scope,
        WorkspacePath.parse('/home/last'),
      );
      expect(page.entries, hasLength(500));
      expect(page.next, isNotNull);
      final rest = await store.listFolderPage(
        location.scope,
        WorkspacePath.parse('/home/last'),
        after: page.next,
      );
      expect(rest.entries, hasLength(500));
      expect(rest.next, isNull);
    },
  );

  test(
    'Unicode folder pages preserve Dart case folding and bound retained metadata',
    () async {
      final names = [
        'Z.txt',
        'Ä.txt',
        'z.txt',
        'ä.txt',
        'Ω.txt',
        'ω.txt',
        for (var i = 0; i < 505; i++) '文${i.toString().padLeft(4, '0')}.txt',
      ];
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          for (var i = 0; i < names.length; i++) _file(i + 1, '目録/${names[i]}'),
        ]),
      );
      final expected = names.toList()
        ..sort((a, b) {
          final folded = a.toLowerCase().compareTo(b.toLowerCase());
          return folded == 0 ? a.compareTo(b) : folded;
        });
      final root = WorkspacePath.parse('/home/目録');
      final found = <String>[];
      WorkspaceFolderCursor? cursor;
      do {
        final page = await store.listFolderPage(
          const WorkspaceScopeBinding(),
          root,
          after: cursor,
          limit: 100,
        );
        found.addAll(page.entries.map((e) => e.path.name));
        cursor = page.next;
      } while (cursor != null);
      expect(found, expected);
    },
  );

  test(
    'legacy folder pages cover 1200 files without loading cached text',
    () async {
      await db.customStatement(
        "DELETE FROM app_data_migrations WHERE migration_key = 'workspace_project_files_v1'",
      );
      await db.batch(
        (batch) => batch.insertAll(db.projectFiles, [
          for (var i = 0; i < 1200; i++)
            ProjectFilesCompanion.insert(
              projectId: 1,
              filePath: 'unused',
              fileName: i == 0
                  ? 'Ä.txt'
                  : i == 1
                  ? 'ä.txt'
                  : 'f${i.toString().padLeft(4, '0')}.pem',
              kind: ProjectFileKind.document,
              fileSize: 1,
              extractedText: const Value('must not be hydrated'),
            ),
        ]),
      );
      const scope = WorkspaceScopeBinding(projectId: 1);
      final root = WorkspacePath.parse('/project');
      final found = <String>{};
      WorkspaceFolderCursor? cursor;
      do {
        final page = await store.listFolderPage(scope, root, after: cursor);
        expect(page.entries.length, lessThanOrEqualTo(500));
        found.addAll(page.entries.map((e) => e.path.name));
        cursor = page.next;
      } while (cursor != null);
      expect(found, hasLength(1200));
    },
  );

  test(
    'folder cursor keeps directories first and case ties deterministic',
    () async {
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          _file(1, 'z-folder/inside.txt'),
          _file(2, 'a.txt'),
          _file(3, 'A.txt'),
          _file(4, 'b-folder/inside.txt'),
        ]),
      );
      const scope = WorkspaceScopeBinding();
      final dir = WorkspacePath.parse('/home');
      final names = <String>[];
      WorkspaceFolderCursor? cursor;
      do {
        final page = await store.listFolderPage(
          scope,
          dir,
          after: cursor,
          limit: 1,
        );
        names.addAll(page.entries.map((e) => e.path.name));
        cursor = page.next;
      } while (cursor != null);
      expect(names, ['b-folder', 'z-folder', 'A.txt', 'a.txt']);
      await expectLater(
        store.listFolderPage(scope, dir, limit: 501),
        throwsA(isA<WorkspaceException>()),
      );
    },
  );

  test(
    'workspace native physical read counter follows descriptor ownership',
    () async {
      final source = File(p.join(root.path, 'read-counter.txt'));
      final expected = utf8.encode('native counter fixture');
      await source.writeAsBytes(expected);
      var physicalReads = 0;
      await IOOverrides.runZoned(
        () async {
          // Type/stat checks must use the same real native file as its counted
          // descriptor. A factory-only IO override must not fabricate absence.
          expect(
            await FileSystemEntity.type(source.path, followLinks: false),
            FileSystemEntityType.file,
          );
          expect(
            (await FileStat.stat(source.path)).type,
            FileSystemEntityType.file,
          );
          expect(
            (await File(
              source.path,
            ).openRead().toList()).expand((chunk) => chunk).toList(),
            expected,
          );
          expect(physicalReads, 1);
          physicalReads = 0;
          expect(await File(source.path).readAsBytes(), expected);
          expect(physicalReads, 1);
          physicalReads = 0;
          await File(source.path).readAsBytes();
          await File(source.path).openRead().toList();
          expect(physicalReads, 2);
        },
        fseGetType: (path, links) => Zone.root.run(
          () => FileSystemEntity.type(path, followLinks: links),
        ),
        fseGetTypeSync: (path, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(path, followLinks: links),
        ),
        stat: (path) => Zone.root.run(() => FileStat.stat(path)),
        statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
        createFile: (path) {
          final native = Zone.root.run(() => File(path));
          return path == source.path
              ? _CountFileReads(native, () => physicalReads++)
              : native;
        },
      );
    },
  );

  test(
    'workspace scale list materializes only the requested SQL cohort',
    () async {
      await db.batch((batch) {
        batch.insertAll(db.workspaceFiles, [
          for (var i = 0; i < 10000; i++)
            _file(i, 'elsewhere/file-$i.txt', project: i < 5000 ? 1 : 2),
          for (var i = 10000; i < 10012; i++)
            _file(i, 'chosen/file-$i.txt', project: 1),
          _file(10012, 'chosen-neighbor/keep.txt', project: 1),
        ]);
      });
      reads.reset();
      final entries = await store.list(
        const WorkspaceScopeBinding(projectId: 1),
        WorkspacePath.parse('/project/chosen'),
        recursive: true,
        limit: 20,
      );
      expect(entries, hasLength(12));
      expect(
        entries.every((entry) => entry.path.relative.startsWith('chosen/')),
        isTrue,
      );
      expect(reads.rows, lessThanOrEqualTo(20));
      expect(reads.queries, 1);
    },
  );

  test(
    'workspace scale watch emits no unrelated or sync-ack content snapshot',
    () async {
      await db.batch((batch) {
        batch.insertAll(db.workspaceFiles, [
          _file(1, 'chosen/AGENTS.md', project: 1, text: 'instructions'),
          _file(2, 'other/a.txt', project: 2, text: 'other'),
        ]);
      });
      final first = Completer<void>();
      final snapshots = <List<WorkspaceEntry>>[];
      final subscription = store
          .watch(
            const WorkspaceScopeBinding(projectId: 1),
            WorkspacePath.parse('/project/chosen'),
          )
          .listen((entries) {
            snapshots.add(entries);
            if (!first.isCompleted) first.complete();
          });
      subscriptions.add(subscription);
      await first.future;
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final initialSnapshots = snapshots.length;
      expect(initialSnapshots, greaterThanOrEqualTo(1));
      await (db.update(
        db.workspaceFiles,
      )..where((t) => t.fileUuid.equals(_uuid(2)))).write(
        const WorkspaceFilesCompanion(
          extractedText: Value('changed elsewhere'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(snapshots, hasLength(initialSnapshots));
      await (db.update(
        db.workspaceFiles,
      )..where((t) => t.fileUuid.equals(_uuid(1)))).write(
        const WorkspaceFilesCompanion(
          pendingSync: Value(false),
          localRevision: Value(4),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(snapshots, hasLength(initialSnapshots));
      await (db.update(
        db.workspaceFiles,
      )..where((t) => t.fileUuid.equals(_uuid(1)))).write(
        const WorkspaceFilesCompanion(
          currentRevision: Value(2),
          extractedText: Value('new instructions'),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(snapshots, hasLength(initialSnapshots + 1));
      expect(snapshots.last.single.revision, 2);
    },
  );

  test(
    'tree observes nested additions with unchanged directory representative',
    () async {
      final stamp = DateTime(2026, 1, 1);
      await db
          .into(db.workspaceFiles)
          .insert(
            _file(1, 'chosen/first/a.txt').copyWith(updatedAt: Value(stamp)),
          );
      final container = ProviderContainer(
        overrides: [
          workspaceFileStoreProvider.overrideWith((ref) async => store),
        ],
      );
      addTearDown(container.dispose);
      final location = WorkspaceLocation.home(
        WorkspacePath.parse('/home/chosen'),
      );
      final snapshots = <List<WorkspaceEntry>>[];
      final subscription = container.listen(workspaceTreeProvider(location), (
        _,
        next,
      ) {
        if (next.value case final entries?) snapshots.add(entries);
      });
      addTearDown(subscription.close);
      await container.read(workspaceTreeProvider(location).future);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      final initial = snapshots.length;
      await db
          .into(db.workspaceFiles)
          .insert(
            _file(
              2,
              'chosen/first/new-folder/b.txt',
            ).copyWith(updatedAt: Value(stamp)),
          );
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(snapshots.last.map((e) => e.path.relative), [
        'chosen/first/a.txt',
        'chosen/first/new-folder/b.txt',
      ]);
      expect(snapshots, hasLength(initial + 1));
      await db.into(db.workspaceFiles).insert(_file(3, 'unrelated/c.txt'));
      await (db.update(
        db.workspaceFiles,
      )..where((t) => t.fileUuid.equals(_uuid(1)))).write(
        const WorkspaceFilesCompanion(
          pendingSync: Value(false),
          localRevision: Value(4),
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(snapshots, hasLength(initial + 1));
    },
  );

  test(
    'search interrupts catastrophic regex and reports incomplete results',
    () async {
      final logs = captureServiceFailureLogs();
      final text = '${'a' * 30}!';
      final source = File(p.join(root.path, _uuid(1), '1.blob'));
      await source.parent.create(recursive: true);
      await source.writeAsString(text);
      await db
          .into(db.workspaceFiles)
          .insert(_file(1, 'hostile.txt', text: text));
      final timer = Stopwatch()..start();
      var heartbeat = false;
      final tick = Timer(
        const Duration(milliseconds: 100),
        () => heartbeat = true,
      );
      addTearDown(tick.cancel);
      final result = await store.scan(
        const WorkspaceScopeBinding(),
        WorkspaceSearchQuery(
          root: WorkspacePath.parse('/home/hostile.txt'),
          pattern: r'^(a+)+$',
        ),
      );
      expect(result.truncated, isTrue);
      expect(
        heartbeat,
        isTrue,
        reason: 'Matching must leave the parent responsive',
      );
      expect(result.hits, isEmpty);
      expect(timer.elapsed, lessThan(const Duration(seconds: 8)));
      expect(
        logs,
        contains(
          allOf(
            contains('event=performance.bounded_operation.timed_out'),
            contains('operation=workspace_regex'),
            contains('errorCode=operation_timed_out'),
          ),
        ),
      );
    },
    timeout: const Timeout(Duration(seconds: 60)),
  );

  for (final lineCount in [20000, 200000]) {
    test(
      'workspace scale search reads $lineCount lines once with exact late context',
      () async {
        const index = 10;
        final lines = [
          for (var line = 1; line <= lineCount; line++)
            line == lineCount - 1 ? 'needle-$line' : 'line-$line',
        ];
        final source = File(p.join(root.path, _uuid(index), '1.blob'));
        await source.parent.create(recursive: true);
        await source.writeAsString(lines.join('\n'));
        await db
            .into(db.workspaceFiles)
            .insert(_file(index, 'large.txt', byteSize: await source.length()));
        var physicalReads = 0;
        final hits = await IOOverrides.runZoned(
          () => store.search(
            const WorkspaceScopeBinding(),
            WorkspaceSearchQuery(
              root: WorkspacePath.parse('/home/large.txt'),
              pattern: 'needle',
              contextLines: 3,
              limit: 5,
            ),
          ),
          fseGetType: (path, links) => Zone.root.run(
            () => FileSystemEntity.type(path, followLinks: links),
          ),
          fseGetTypeSync: (path, links) => Zone.root.run(
            () => FileSystemEntity.typeSync(path, followLinks: links),
          ),
          stat: (path) => Zone.root.run(() => FileStat.stat(path)),
          statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
          createFile: (path) {
            final native = Zone.root.run(() => File(path));
            return p.normalize(path) == p.normalize(source.path)
                ? _CountFileReads(native, () => physicalReads++)
                : native;
          },
        );
        expect(hits, hasLength(1));
        expect(hits.single.line, lineCount - 1);
        expect(hits.single.preview, lines.sublist(lineCount - 5).join('\n'));
        expect(physicalReads, 1);
      },
    );
  }

  test(
    'workspace scale project tabs skip unrelated and metadata-only physical rereads',
    () async {
      final instructions = File(p.join(root.path, _uuid(20), '1.blob'));
      final skill = File(p.join(root.path, _uuid(21), '1.blob'));
      const skillText =
          '---\nname: study\ndescription: Study notes\n---\nRead notes.';
      for (final file in [instructions, skill]) {
        await file.parent.create(recursive: true);
      }
      await instructions.writeAsString('Project instructions');
      await skill.writeAsString(skillText);
      await db.batch((batch) {
        batch.insertAll(db.workspaceFiles, [
          _file(20, 'AGENTS.md', project: 1, byteSize: 20),
          _file(
            21,
            '.skills/study/SKILL.md',
            project: 1,
            byteSize: utf8.encode(skillText).length,
          ),
          _file(22, 'notes.txt', project: 1, text: 'project note'),
          _file(23, 'other.txt', project: 2, text: 'another project'),
        ]);
      });
      var physicalReads = 0;
      await IOOverrides.runZoned(
        () async {
          final container = ProviderContainer(
            overrides: [
              workspaceFileStoreProvider.overrideWith((ref) async => store),
            ],
          );
          try {
            final instructionSubscription = container.listen(
              projectInstructionsProvider(1),
              (_, _) {},
            );
            final skillSubscription = container.listen(
              projectSkillsProvider(1),
              (_, _) {},
            );
            try {
              expect(
                (await container.read(
                  projectInstructionsProvider(1).future,
                )).text,
                'Project instructions',
              );
              expect(
                (await container.read(
                  projectSkillsProvider(1).future,
                )).single.description,
                'Study notes',
              );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(physicalReads, greaterThanOrEqualTo(2));
              physicalReads = 0;
              await (db.update(
                db.workspaceFiles,
              )..where((t) => t.fileUuid.equals(_uuid(23)))).write(
                const WorkspaceFilesCompanion(
                  extractedText: Value('unrelated project edit'),
                ),
              );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(physicalReads, 0);
              await (db.update(
                db.workspaceFiles,
              )..where((t) => t.fileUuid.equals(_uuid(22)))).write(
                const WorkspaceFilesCompanion(
                  currentRevision: Value(2),
                  extractedText: Value('unrelated note edit'),
                ),
              );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(physicalReads, 0);
              await (db.update(db.workspaceFiles)..where(
                    (t) =>
                        t.fileUuid.equals(_uuid(20)) |
                        t.fileUuid.equals(_uuid(21)),
                  ))
                  .write(
                    const WorkspaceFilesCompanion(
                      pendingSync: Value(false),
                      localRevision: Value(3),
                    ),
                  );
              await Future<void>.delayed(const Duration(milliseconds: 20));
              expect(physicalReads, 0);
              expect(
                container
                    .read(projectInstructionsProvider(1))
                    .requireValue
                    .text,
                'Project instructions',
              );
              expect(
                container
                    .read(projectSkillsProvider(1))
                    .requireValue
                    .single
                    .description,
                'Study notes',
              );
            } finally {
              instructionSubscription.close();
              skillSubscription.close();
            }
          } finally {
            container.dispose();
            await Future<void>.delayed(Duration.zero);
            await db.customSelect('SELECT 1').get();
          }
        },
        fseGetType: (path, links) => Zone.root.run(
          () => FileSystemEntity.type(path, followLinks: links),
        ),
        fseGetTypeSync: (path, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(path, followLinks: links),
        ),
        stat: (path) => Zone.root.run(() => FileStat.stat(path)),
        statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
        createFile: (path) {
          final native = Zone.root.run(() => File(path));
          return path == instructions.path || path == skill.path
              ? _CountFileReads(native, () => physicalReads++)
              : native;
        },
      );
    },
  );

  test(
    'workspace scale folder deletion completes all 5001 descendants',
    () async {
      await db.batch((batch) {
        batch.insertAll(db.workspaceFiles, [
          for (var i = 0; i < 5001; i++)
            _file(i, 'remove/nested/file-${i.toString().padLeft(5, '0')}.txt'),
          _file(5001, 'remove-neighbor/keep.txt'),
        ]);
      });
      final actions = WorkspaceFileActions(
        store: () async => store,
        picker: FakeProjectFilePicker(),
        transfer: FakeTransferPort(),
      );
      final removed = await actions.delete(
        WorkspaceLocation.home(WorkspacePath.parse('/home/remove')),
        folder: true,
      );
      expect(removed, 5001);
      final alive = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.isDeleted.equals(false))).get();
      expect(alive.map((row) => row.path), ['remove-neighbor/keep.txt']);
      final deleted = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.isDeleted.equals(true))).get();
      expect(deleted, hasLength(5001));
      expect(
        deleted.every((row) => row.pendingSync && row.deletedBy == 'user'),
        isTrue,
      );
    },
  );

  test(
    'workspace Unicode roots group direct children in list and watch',
    () async {
      const relative = '😀😀😀';
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          _file(1, '$relative/a/first.txt'),
          _file(2, '$relative/a/second.txt'),
          _file(3, '$relative/b/third.txt'),
          _file(4, '$relative/c.txt'),
          _file(5, '$relative-neighbor/foreign.txt'),
        ]),
      );
      const scope = WorkspaceScopeBinding();
      final path = WorkspacePath.parse('/home/$relative');
      final expected = ['$relative/a', '$relative/b', '$relative/c.txt'];
      final kinds = [
        WorkspaceEntryKind.directory,
        WorkspaceEntryKind.directory,
        WorkspaceEntryKind.file,
      ];
      reads.reset();
      final listed = await store.list(scope, path, limit: 3);
      expect(listed.map((entry) => entry.path.relative), expected);
      expect(listed.map((entry) => entry.kind), kinds);
      expect(reads.rows, 3);
      final initial = Completer<List<WorkspaceEntry>>();
      final updated = Completer<List<WorkspaceEntry>>();
      final subscription = store.watch(scope, path).listen((entries) {
        if (!initial.isCompleted) {
          initial.complete(entries);
        }
        if (entries.any((entry) => entry.path.name == 'd.txt') &&
            !updated.isCompleted) {
          updated.complete(entries);
        }
      });
      subscriptions.add(subscription);
      final first = await initial.future.timeout(const Duration(seconds: 5));
      expect(first.map((entry) => entry.path.relative), expected);
      expect(first.map((entry) => entry.kind), kinds);
      await db.into(db.workspaceFiles).insert(_file(6, '$relative/d.txt'));
      final next = await updated.future.timeout(const Duration(seconds: 5));
      expect(next.map((entry) => entry.path.relative), [
        ...expected,
        '$relative/d.txt',
      ]);
      expect(next.map((entry) => entry.kind), [
        ...kinds,
        WorkspaceEntryKind.file,
      ]);
    },
  );

  test(
    'workspace scoped direct children group before bounds and keep literal paths',
    () async {
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          for (var i = 0; i < 1000; i++)
            _file(i, 'literal%_/first/file-$i.txt'),
          _file(1000, 'literal%_/second/one.txt'),
          _file(1001, 'literal%_/third.txt'),
          _file(1002, 'literalAX/foreign.txt'),
          _file(1003, 'LITERAL%_/foreign.txt'),
          _file(1004, 'literal%_-neighbor/foreign.txt'),
        ]),
      );
      reads.reset();
      final entries = await store.list(
        const WorkspaceScopeBinding(),
        WorkspacePath.parse('/home/literal%_'),
        limit: 3,
      );
      expect(entries.map((entry) => entry.path.name), [
        'first',
        'second',
        'third.txt',
      ]);
      expect(entries.map((entry) => entry.kind), [
        WorkspaceEntryKind.directory,
        WorkspaceEntryKind.directory,
        WorkspaceEntryKind.file,
      ]);
      expect(reads.rows, 3);
      expect(
        await store.countDescendants(
          const WorkspaceScopeBinding(),
          WorkspacePath.parse('/home/literal%_'),
        ),
        1002,
      );
    },
  );

  test(
    'workspace descendant count CAS refuses concurrent additions without tombstones',
    () async {
      const scope = WorkspaceScopeBinding(projectId: 1);
      final root = WorkspacePath.parse('/project/remove');
      await db
          .into(db.workspaceFiles)
          .insert(_file(1, 'remove/one.txt', project: 1));
      final confirmed = await store.countDescendants(scope, root);
      await db
          .into(db.workspaceFiles)
          .insert(_file(2, 'remove/two.txt', project: 1));
      await expectLater(
        store.deleteDescendants(
          scope,
          root,
          actor: WorkspaceActor.user,
          expectedCount: confirmed,
        ),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.workspaceRevisionConflict,
          ),
        ),
      );
      expect(await store.countDescendants(scope, root), 2);
      expect(
        (await db.select(db.workspaceFiles).get()).every(
          (row) => !row.isDeleted,
        ),
        isTrue,
      );
      expect(
        await store.deleteDescendants(
          scope,
          root,
          actor: WorkspaceActor.user,
          expectedCount: 2,
        ),
        2,
      );
      await db.batch(
        (batch) => batch.insertAll(db.workspaceFiles, [
          _file(3, 'keep.txt', project: 1),
          _file(4, '.skills/study/SKILL.md', project: 1),
          _file(5, 'keep.txt', project: 2),
        ]),
      );
      expect(
        await store.deleteDescendants(
          scope,
          const WorkspacePath.root(WorkspaceMount.project),
          actor: WorkspaceActor.user,
        ),
        1,
      );
      final alive = await (db.select(
        db.workspaceFiles,
      )..where((t) => t.isDeleted.equals(false))).get();
      expect(alive.map((row) => row.fileUuid).toSet(), {_uuid(4), _uuid(5)});
      expect(
        await store.deleteDescendants(
          scope,
          WorkspacePath.parse('/project/.skills'),
          actor: WorkspaceActor.user,
          expectedCount: 1,
        ),
        1,
      );
    },
  );

  test(
    'workspace scan checks cancellation and closed graph before physical bytes',
    () async {
      await db.into(db.workspaceFiles).insert(_file(1, 'plain.txt'));
      final admission = LocalDataWorkAdmissionBarrier(db.localDataIdentity);
      final paths = WorkspaceStoragePaths(
        root,
        identity: db.localDataIdentity,
        admission: admission,
      );
      final owned = DriftWorkspaceFileStore(
        db,
        paths,
        legacyProjects: store.legacyProjects,
      );
      final query = WorkspaceSearchQuery(
        root: WorkspacePath.parse('/home/plain.txt'),
        pattern: 'needle',
      );
      var physicalReads = 0;
      await IOOverrides.runZoned(
        () async {
          await expectLater(
            owned.scan(
              const WorkspaceScopeBinding(),
              query,
              checkCurrent: () => throw StateError('fixture_cancelled'),
            ),
            throwsStateError,
          );
          await admission.closeAndWait();
          await expectLater(
            owned.scan(const WorkspaceScopeBinding(), query),
            throwsA(isA<LocalDataWorkAdmissionException>()),
          );
        },
        fseGetType: (path, links) => Zone.root.run(
          () => FileSystemEntity.type(path, followLinks: links),
        ),
        fseGetTypeSync: (path, links) => Zone.root.run(
          () => FileSystemEntity.typeSync(path, followLinks: links),
        ),
        stat: (path) => Zone.root.run(() => FileStat.stat(path)),
        statSync: (path) => Zone.root.run(() => FileStat.statSync(path)),
        createFile: (path) => _CountFileReads(
          Zone.root.run(() => File(path)),
          () => physicalReads++,
        ),
      );
      expect(physicalReads, 0);
    },
  );

  test(
    'workspace scan bounds retained preview content and reports incompleteness',
    () async {
      final line = 'needle ${'x' * 9000}';
      final text = [for (var i = 0; i < 501; i++) line].join('\n');
      final source = File(p.join(root.path, _uuid(1), '1.blob'));
      await source.parent.create(recursive: true);
      await source.writeAsString(text);
      await db
          .into(db.workspaceFiles)
          .insert(_file(1, 'large.txt', text: text));
      final query = WorkspaceSearchQuery(
        root: WorkspacePath.parse('/home/large.txt'),
        pattern: 'needle',
        limit: 501,
      );
      final result = await store.scan(const WorkspaceScopeBinding(), query);
      expect(result.truncated, isTrue);
      expect(result.hits, isNotEmpty);
      expect(result.hits.every((hit) => hit.previewTruncated), isTrue);
      expect(
        result.hits.fold<int>(
          0,
          (size, hit) => size + (hit.preview?.length ?? 0),
        ),
        lessThanOrEqualTo(1024 * 1024),
      );
      await expectLater(
        store.search(const WorkspaceScopeBinding(), query),
        throwsA(
          isA<WorkspaceException>().having(
            (error) => error.errorCode,
            'code',
            AppErrorCode.workspaceTooLarge,
          ),
        ),
      );
    },
  );
}
