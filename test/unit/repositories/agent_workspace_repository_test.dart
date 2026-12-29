// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'dart:convert';
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';

import '../../helpers/test_database.dart';

class _FakePathProviderPlatform extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _FakePathProviderPlatform(this.root);

  final String root;

  String _ensure(String name) {
    final directory = Directory(p.join(root, name));
    if (!directory.existsSync()) {
      directory.createSync(recursive: true);
    }
    return directory.path;
  }

  @override
  Future<String?> getTemporaryPath() async => _ensure('tmp');

  @override
  Future<String?> getApplicationSupportPath() async => _ensure('support');

  @override
  Future<String?> getApplicationDocumentsPath() async => _ensure('docs');

  @override
  Future<String?> getApplicationCachePath() async => _ensure('cache');
}

void main() {
  late Directory tempRoot;
  late AppDatabase db;
  late AgentRunRepository runRepository;
  late AgentWorkspaceRepository repository;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync('agent_workspace_test_');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    runRepository = AgentRunRepository(db);
    repository = AgentWorkspaceRepository(db);
  });

  tearDown(() async {
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test('accepts canonical paths inside the run workspace', () async {
    final workspace = await repository.workspaceDirectory('run-inside');
    final file = File(p.join(workspace.path, 'notes.txt'));
    await file.writeAsString('inside');

    expect(
      await repository.isPathInsideWorkspace(workspace, file.path),
      isTrue,
    );
  });

  test('rejects traversal paths outside the run workspace', () async {
    final workspace = await repository.workspaceDirectory('run-traversal');
    final outside = File(p.join(tempRoot.path, 'outside.txt'));
    await outside.writeAsString('outside');
    final traversal = p.join(
      workspace.path,
      p.relative(outside.path, from: workspace.path),
    );

    expect(
      await repository.isPathInsideWorkspace(workspace, traversal),
      isFalse,
    );
  });

  test('rejects sibling paths with matching prefixes', () async {
    final workspace = await repository.workspaceDirectory('run-prefix');
    final sibling = Directory('${workspace.path}_other');
    sibling.createSync(recursive: true);
    final siblingFile = File(p.join(sibling.path, 'notes.txt'));
    await siblingFile.writeAsString('outside');

    expect(
      await repository.isPathInsideWorkspace(workspace, siblingFile.path),
      isFalse,
    );
  });

  test('rejects symlinks that resolve outside the workspace', () async {
    final workspace = await repository.workspaceDirectory('run-symlink');
    final outside = File(p.join(tempRoot.path, 'outside-link-target.txt'));
    await outside.writeAsString('outside');
    final link = Link(p.join(workspace.path, 'linked.txt'));

    try {
      await link.create(outside.path);
    } on FileSystemException {
      return;
    } on UnsupportedError {
      return;
    }

    expect(
      await repository.isPathInsideWorkspace(workspace, link.path),
      isFalse,
    );
  });

  test('readWorkspaceFile rejects outside paths before reading', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final outside = File(p.join(tempRoot.path, 'outside-read.txt'));
    await outside.writeAsString('outside');

    expect(
      () => repository.readWorkspaceFile(run: run, path: outside.path),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('readStoredFileBytes rejects tampered stored outside paths', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final outside = File(p.join(tempRoot.path, 'outside-stored.txt'));
    await outside.writeAsString('outside');
    final fileId = await db
        .into(db.agentWorkspaceFiles)
        .insert(
          AgentWorkspaceFilesCompanion.insert(
            runId: run.id,
            filePath: outside.path,
            fileName: 'outside-stored.txt',
            kind: AgentWorkspaceFileKind.document,
            fileSize: outside.lengthSync(),
            createdAt: Value(DateTime(2026, 6, 8)),
            updatedAt: Value(DateTime(2026, 6, 8)),
            syncId: const Value('outside-stored-file'),
          ),
        );

    expect(
      () => repository.readStoredFileBytes(runId: run.id, fileId: fileId),
      throwsA(isA<FileSystemException>()),
    );
  });

  test('treats inside paths case-insensitively on Windows', () async {
    if (!Platform.isWindows) return;

    final workspace = await repository.workspaceDirectory('run-case');
    final file = File(p.join(workspace.path, 'notes.txt'));
    await file.writeAsString('inside');

    expect(
      await repository.isPathInsideWorkspace(
        workspace,
        file.path.toUpperCase(),
      ),
      isTrue,
    );
  });

  test('copies workspace files into a continuation run workspace', () async {
    final parent = await runRepository.createRun(
      query: 'parent',
      title: 'parent',
    );
    final child = await runRepository.createRun(query: 'child', title: 'child');
    final source = File(p.join(tempRoot.path, 'source.txt'));
    await source.writeAsString('continuity notes');
    final parentFile = await repository.addFileFromPath(
      run: parent,
      sourcePath: source.path,
      fileName: 'source.txt',
      kind: AgentWorkspaceFileKind.document,
    );
    await (db.update(
      db.agentWorkspaceFiles,
    )..where((t) => t.id.equals(parentFile.id))).write(
      AgentWorkspaceFilesCompanion(
        metadata: Value(
          jsonEncode({
            agentWorkspaceExtractionStatusMetadataKey: 'extracted',
            'generatedBy': 'agent_workspace_write_note',
            'sourcePath': tempRoot.path,
            'secret': 'secret-token',
          }),
        ),
      ),
    );

    final copied = await repository.copyFilesToRun(
      sourceRun: parent,
      targetRun: child,
    );

    expect(copied, 1);
    final childFiles = await repository.getFiles(child.id);
    expect(childFiles, hasLength(1));
    final childFile = childFiles.single;
    expect(childFile.fileName, 'source.txt');
    expect(childFile.filePath, isNot(parentFile.filePath));
    expect(await File(childFile.filePath).readAsString(), 'continuity notes');
    expect(
      await repository.isPathInsideWorkspace(
        await repository.workspaceDirectory(child.syncId!),
        childFile.filePath,
      ),
      isTrue,
    );
    final metadata = jsonDecode(childFile.metadata!) as Map<String, dynamic>;
    expect(
      metadata[agentWorkspaceExtractionStatusMetadataKey],
      AgentWorkspaceExtractionStatus.extracted.name,
    );
    expect(metadata['generatedBy'], 'agent_workspace_write_note');
    expect(metadata['copiedFromRunSyncId'], parent.syncId);
    expect(metadata['copiedFromFileSyncId'], parentFile.syncId);
    expect(childFile.metadata, isNot(contains(tempRoot.path)));
    expect(childFile.metadata, isNot(contains('secret-token')));
  });

  test(
    'skips continuation copies for paths outside agent workspaces',
    () async {
      final parent = await runRepository.createRun(
        query: 'parent',
        title: 'parent',
      );
      final child = await runRepository.createRun(
        query: 'child',
        title: 'child',
      );
      final outside = File(p.join(tempRoot.path, 'outside-source.txt'));
      await outside.writeAsString('outside');
      await db
          .into(db.agentWorkspaceFiles)
          .insert(
            AgentWorkspaceFilesCompanion.insert(
              runId: parent.id,
              filePath: outside.path,
              fileName: 'outside-source.txt',
              kind: AgentWorkspaceFileKind.document,
              fileSize: outside.lengthSync(),
              createdAt: Value(DateTime(2026, 6, 8)),
              updatedAt: Value(DateTime(2026, 6, 8)),
              syncId: const Value('outside-file'),
            ),
          );

      final copied = await repository.copyFilesToRun(
        sourceRun: parent,
        targetRun: child,
      );

      expect(copied, 0);
      expect(await repository.getFiles(child.id), isEmpty);
    },
  );

  test('copies duplicate filenames with stable suffixes', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final source = File(p.join(tempRoot.path, 'notes.txt'));
    await source.writeAsString('duplicate notes');

    final first = await repository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'notes.txt',
      kind: AgentWorkspaceFileKind.document,
    );
    final second = await repository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'notes.txt',
      kind: AgentWorkspaceFileKind.document,
    );

    expect(first.fileName, 'notes.txt');
    expect(second.fileName, 'notes_1.txt');
    expect(first.filePath, isNot(second.filePath));
    expect(File(first.filePath).existsSync(), isTrue);
    expect(File(second.filePath).existsSync(), isTrue);
  });

  test(
    'creates generated artifacts with safe metadata and filenames',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');

      final artifact = await repository.createArtifact(
        run: run,
        fileName: r'..\secret/report?.json',
        content: '{"ok":true}',
        mimeType: 'application/json',
      );

      expect(artifact.kind, AgentWorkspaceFileKind.artifact);
      expect(artifact.fileName, 'report_.json');
      expect(artifact.fileName, isNot(contains('..')));
      expect(artifact.fileName, isNot(contains(r'\')));
      expect(artifact.fileName, isNot(contains('/')));
      expect(artifact.mimeType, 'application/json');
      expect(artifact.extractedText, '{"ok":true}');
      expect(
        await repository.isPathInsideWorkspace(
          await repository.workspaceDirectory(run.syncId!),
          artifact.filePath,
        ),
        isTrue,
      );

      final metadata = repository.decodeMetadata(artifact.metadata);
      expect(metadata['generated'], isTrue);
      expect(
        metadata[agentWorkspaceExtractionStatusMetadataKey],
        AgentWorkspaceExtractionStatus.extracted.name,
      );
      expect(artifact.metadata, isNot(contains(tempRoot.path)));
      expect(artifact.metadata, isNot(contains(artifact.filePath)));
    },
  );

  test(
    'adds MIME extension fallback and duplicate suffixes for artifacts',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');

      final first = await repository.createArtifact(
        run: run,
        fileName: 'summary',
        content: '{"one":1}',
        mimeType: 'application/json',
      );
      final second = await repository.createArtifact(
        run: run,
        fileName: 'summary',
        content: '{"two":2}',
        mimeType: 'application/json',
      );
      final csv = await repository.createArtifact(
        run: run,
        fileName: 'table',
        content: 'a,b\n1,2',
        mimeType: 'text/csv',
      );

      expect(first.fileName, 'summary.json');
      expect(second.fileName, 'summary_1.json');
      expect(csv.fileName, 'table.csv');
      expect(first.filePath, isNot(second.filePath));
      expect(File(first.filePath).existsSync(), isTrue);
      expect(File(second.filePath).existsSync(), isTrue);
    },
  );

  test(
    'stores immutable generated artifact revisions across updates',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');

      final artifact = await repository.createArtifact(
        run: run,
        fileName: 'notes.txt',
        content: 'first revision',
        mimeType: 'text/plain',
      );
      final updated = await repository.updateArtifactContent(
        runId: run.id,
        fileId: artifact.id,
        content: 'second revision',
        mimeType: 'text/plain',
      );

      expect(updated, isNotNull);
      expect(updated!.filePath, isNot(artifact.filePath));
      final revisions = await repository.getArtifactRevisions(
        runId: run.id,
        fileId: artifact.id,
      );
      expect(revisions.map((revision) => revision.revisionNumber), [1, 2]);
      expect(revisions.first.filePath, artifact.filePath);
      expect(revisions.last.filePath, updated.filePath);
      expect(
        utf8.decode(
          (await repository.readArtifactRevisionBytes(
            runId: run.id,
            fileId: artifact.id,
            revisionNumber: 1,
          ))!,
        ),
        'first revision',
      );
      expect(
        utf8.decode(
          (await repository.readArtifactRevisionBytes(
            runId: run.id,
            fileId: artifact.id,
            revisionNumber: 2,
          ))!,
        ),
        'second revision',
      );

      await repository.renameFile(
        run: run,
        fileId: artifact.id,
        newFileName: 'renamed.txt',
      );
      expect(
        utf8.decode(
          (await repository.readArtifactRevisionBytes(
            runId: run.id,
            fileId: artifact.id,
            revisionNumber: 2,
          ))!,
        ),
        'second revision',
      );
    },
  );

  test(
    'revision conflict inside publication rolls back its candidate and history',
    () async {
      final run = await runRepository.createRun(query: 'q', title: 't');
      final file = await repository.createArtifact(
        run: run,
        fileName: 'race.txt',
        content: 'original',
      );
      final racing = _InterveningReadRepository(db);
      racing.afterRead = () async {
        await repository.updateArtifactContent(
          runId: run.id,
          fileId: file.id,
          content: 'winner',
        );
      };
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await racing.updateArtifactContent(
        runId: run.id,
        fileId: file.id,
        content: 'loser',
        expectedRevision: file.localRevision,
      );
      expect(result, isNull);
      final current = (await repository.getFile(
        runId: run.id,
        fileId: file.id,
      ))!;
      expect(current.extractedText, 'winner');
      final history = await repository.getArtifactRevisions(
        runId: run.id,
        fileId: file.id,
      );
      expect(history.map((r) => r.revisionNumber), [1, 2]);
      expect(await File(history.first.filePath).readAsString(), 'original');
      expect(await File(history.last.filePath).readAsString(), 'winner');
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      final workspace = await repository.workspaceDirectory(run.syncId!);
      final stored = await workspace
          .list()
          .where((e) => e is File)
          .map((e) => e.path)
          .toList();
      expect(stored, unorderedEquals(history.map((r) => r.filePath)));
      expect(logs.join('\n'), contains('event=storage.file_journal.degraded'));
      expect(logs.join('\n'), isNot(contains('loser')));
    },
  );

  test(
    'streamed text selection counts complete UTF-8 source and exact boundaries',
    () async {
      final run = await runRepository.createRun(query: 'q', title: 't');
      final source = '${'é' * 500000}\n😀\n';
      final file = await repository.createBinaryArtifact(
        run: run,
        fileName: 'text.txt',
        bytes: utf8.encode(source),
        mimeType: 'text/plain',
      );
      final page = await repository.readWorkspaceTextPage(
        run: run,
        path: file.filePath,
        offset: 500000,
        maxChars: 4,
      );
      expect(page.content, '\n😀\n');
      expect(page.totalChars, source.length);
      expect(page.totalLines, 3);
      final eof = await repository.readWorkspaceTextPage(
        run: run,
        path: file.filePath,
        offset: source.length,
        maxChars: 1,
      );
      expect(eof.content, isEmpty);
      expect(eof.totalChars, source.length);
    },
  );

  test(
    'bounded OCR reader requests and consumes only limit plus sentinel',
    () async {
      final run = await runRepository.createRun(query: 'q', title: 't');
      final file = await repository.createBinaryArtifact(
        run: run,
        fileName: 'grown.png',
        bytes: [1],
        mimeType: 'image/png',
      );
      await File(file.filePath).writeAsBytes(List.filled(1000, 1));
      var consumed = 0;
      final requestedEnds = <int?>[];
      final result = await IOOverrides.runZoned(
        () => repository.readStoredFileBytesBounded(
          runId: run.id,
          fileId: file.id,
          maxBytes: 32,
        ),
        createFile: (path) => _ObservedReadFile(
          Zone.root.run(() => File(path)),
          (end) => requestedEnds.add(end),
          (count) => consumed += count,
        ),
      );
      expect(result!.tooLarge, isTrue);
      expect(result.bytes, isEmpty);
      expect(requestedEnds, [33]);
      expect(consumed, 33);
    },
  );

  test('sanitizes unsafe filenames and traversal input', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final source = File(p.join(tempRoot.path, 'source.txt'));
    await source.writeAsString('safe content');

    final stored = await repository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: r'..\secret/notes?.txt',
      kind: AgentWorkspaceFileKind.document,
    );

    expect(stored.fileName, 'notes_.txt');
    expect(stored.fileName, isNot(contains('..')));
    expect(stored.fileName, isNot(contains(r'\')));
    expect(stored.fileName, isNot(contains('/')));
    expect(
      await repository.isPathInsideWorkspace(
        await repository.workspaceDirectory(run.syncId!),
        stored.filePath,
      ),
      isTrue,
    );
  });

  test('stores extraction status metadata for text states', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final text = File(p.join(tempRoot.path, 'notes.txt'));
    final empty = File(p.join(tempRoot.path, 'empty.txt'));
    final pdf = File(p.join(tempRoot.path, 'report.pdf'));
    await text.writeAsString('workspace notes');
    await empty.writeAsString('');
    await pdf.writeAsBytes([0x25, 0x50, 0x44, 0x46]);

    final extracted = await repository.addFileFromPath(
      run: run,
      sourcePath: text.path,
      fileName: 'notes.txt',
      kind: AgentWorkspaceFileKind.document,
      mimeType: 'text/plain',
    );
    final emptyFile = await repository.addFileFromPath(
      run: run,
      sourcePath: empty.path,
      fileName: 'empty.txt',
      kind: AgentWorkspaceFileKind.document,
      mimeType: 'text/plain',
    );
    final unsupported = await repository.addFileFromPath(
      run: run,
      sourcePath: pdf.path,
      fileName: 'report.pdf',
      kind: AgentWorkspaceFileKind.document,
      mimeType: 'application/pdf',
    );

    expect(
      repository.extractionStatusFor(extracted),
      AgentWorkspaceExtractionStatus.extracted,
    );
    expect(
      repository.extractionStatusFor(emptyFile),
      AgentWorkspaceExtractionStatus.empty,
    );
    expect(
      repository.extractionStatusFor(unsupported),
      AgentWorkspaceExtractionStatus.unsupported,
    );
    expect(
      repository.decodeMetadata(
        extracted.metadata,
      )[agentWorkspaceExtractionStatusMetadataKey],
      'extracted',
    );
  });

  test('soft delete filters rows without deleting workspace files', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final source = File(p.join(tempRoot.path, 'notes.txt'));
    await source.writeAsString('soft delete notes');
    final stored = await repository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'notes.txt',
      kind: AgentWorkspaceFileKind.document,
    );

    final deleted = await repository.softDeleteFile(
      runId: run.id,
      fileId: stored.id,
    );

    expect(deleted, isTrue);
    expect(await repository.getFiles(run.id), isEmpty);
    expect(await repository.getFile(runId: run.id, fileId: stored.id), isNull);
    expect(File(stored.filePath).existsSync(), isTrue);
  });

  test('renames copies and moves files inside the run workspace', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final source = File(p.join(tempRoot.path, 'source.txt'));
    await source.writeAsString('workspace operation notes');
    final stored = await repository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'source.txt',
      kind: AgentWorkspaceFileKind.document,
      mimeType: 'text/plain',
    );

    final renamed = await repository.renameFile(
      run: run,
      fileId: stored.id,
      newFileName: 'renamed.txt',
    );
    final copied = await repository.copyFile(
      run: run,
      sourceFileId: renamed.id,
      targetFileName: 'copied.txt',
    );
    final moved = await repository.moveFile(
      run: run,
      fileId: copied.id,
      newFileName: 'moved.txt',
    );

    expect(renamed.fileName, 'renamed.txt');
    expect(File(stored.filePath).existsSync(), isFalse);
    expect(
      File(renamed.filePath).readAsStringSync(),
      'workspace operation notes',
    );
    expect(copied.fileName, 'copied.txt');
    expect(copied.filePath, isNot(renamed.filePath));
    expect(File(copied.filePath).existsSync(), isFalse);
    expect(moved.fileName, 'moved.txt');
    expect(
      File(moved.filePath).readAsStringSync(),
      'workspace operation notes',
    );
    expect(
      await repository.isPathInsideWorkspace(
        await repository.workspaceDirectory(run.syncId!),
        moved.filePath,
      ),
      isTrue,
    );

    await expectLater(
      () => repository.copyFile(
        run: run,
        sourceFileId: renamed.id,
        targetFileName: 'moved.txt',
      ),
      throwsA(
        isA<AgentWorkspaceFileOperationException>().having(
          (error) => error.type,
          'type',
          AgentWorkspaceFileOperationError.targetConflict,
        ),
      ),
    );
    await expectLater(
      () => repository.renameFile(
        run: run,
        fileId: renamed.id,
        newFileName: r'..\outside.txt',
      ),
      throwsA(
        isA<AgentWorkspaceFileOperationException>().having(
          (error) => error.type,
          'type',
          AgentWorkspaceFileOperationError.invalidFileName,
        ),
      ),
    );
  });

  test('file organization rejects tampered paths outside workspace', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final outside = File(p.join(tempRoot.path, 'outside-organize.txt'));
    await outside.writeAsString('outside');
    final fileId = await db
        .into(db.agentWorkspaceFiles)
        .insert(
          AgentWorkspaceFilesCompanion.insert(
            runId: run.id,
            filePath: outside.path,
            fileName: 'outside-organize.txt',
            kind: AgentWorkspaceFileKind.document,
            fileSize: outside.lengthSync(),
            createdAt: Value(DateTime(2026, 6, 29)),
            updatedAt: Value(DateTime(2026, 6, 29)),
            syncId: const Value('outside-organize-file'),
          ),
        );

    await expectLater(
      () => repository.copyFile(
        run: run,
        sourceFileId: fileId,
        targetFileName: 'copy.txt',
      ),
      throwsA(
        isA<AgentWorkspaceFileOperationException>().having(
          (error) => error.type,
          'type',
          AgentWorkspaceFileOperationError.pathIsolationFailed,
        ),
      ),
    );
  });
  for (final referenced in [false, true]) {
    test(
      'agent journal recovery preserves sources and referenced=$referenced',
      () async {
        final run = await runRepository.createRun(
          query: 'query',
          title: 'title',
        );
        final original = await repository.createArtifact(
          run: run,
          fileName: 'source.txt',
          content: 'retained source',
        );
        const operation = 'bbbbbbbb-bbbb-4bbb-8bbb-bbbbbbbbbbbb';
        const fileUuid = 'aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa';
        final agents = await AppDirectories.getAgentWorkspacesDirectory(
          identity: db.localDataIdentity,
        );
        final locator = p.join(run.syncId!, 'publication-$operation.txt');
        final candidate = File(p.join(agents.path, locator));
        await candidate.writeAsString('prepared candidate');
        if (referenced) {
          await (db.update(
            db.agentWorkspaceFiles,
          )..where((r) => r.id.equals(original.id))).write(
            AgentWorkspaceFilesCompanion(filePath: Value(candidate.path)),
          );
        }
        await db
            .into(db.workspacePublicationStages)
            .insert(
              WorkspacePublicationStagesCompanion.insert(
                stageUuid: operation,
                partitionKey: 'guest',
                capturedGeneration: 0,
                storageKind: 'agentWorkspace',
                rootId: run.syncId!,
                fileUuid: fileUuid,
                locator: locator,
                temporaryLocator: '$locator.tmp',
                phase: 'written',
                sourceLocator: Value(original.filePath),
                expectedRevision: Value(original.localRevision),
                runId: Value(run.id),
                workspaceFileId: Value(original.id),
              ),
            );
        final owner = ProviderContainer(
          overrides: [
            localDataIdentityPersistenceProvider.overrideWithValue(
              _RecoveryIdentity(),
            ),
            localDataSyncConfirmationPersistenceProvider.overrideWithValue(
              _RecoveryConfirmation(),
            ),
            localDataPartitionHooksProvider.overrideWithValue(_RecoveryHooks()),
          ],
        );
        addTearDown(owner.dispose);
        final storage = WorkspaceStoragePaths(
          agents,
          identity: db.localDataIdentity,
          readOnly: true,
        );
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final result = await owner
            .read(localDataPartitionControllerProvider.notifier)
            .runQuiescentMaintenance(
              expectedIdentity: db.localDataIdentity,
              isCurrent: () => true,
              mutate: () async {},
              finalize: () => storage.recoverPublicationStages(database: db),
            );
        expect(result.success, !referenced);
        expect(await candidate.exists(), referenced);
        expect(await File(original.filePath).readAsString(), 'retained source');
        expect(
          await db.select(db.workspacePublicationStages).get(),
          referenced ? hasLength(1) : isEmpty,
        );
        expect(
          lines.join('\n'),
          contains(
            referenced
                ? 'event=storage.file_journal.degraded'
                : 'event=storage.file_journal.ok',
          ),
        );
        expect(lines.join('\n'), isNot(contains('retained source')));
      },
    );
  }

  test(
    'rename SQL failure preserves original bytes and reports settlement',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      final original = await repository.createArtifact(
        run: run,
        fileName: 'original.txt',
        content: 'private sentinel',
      );
      await db.customStatement(
        "CREATE TRIGGER deny_revision_rename BEFORE UPDATE OF file_path ON agent_artifact_revisions BEGIN SELECT RAISE(ABORT,'injected'); END",
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        repository.renameFile(
          run: run,
          fileId: original.id,
          newFileName: 'renamed.txt',
        ),
        throwsA(isA<Exception>()),
      );
      expect(await File(original.filePath).readAsString(), 'private sentinel');
      expect(
        (await repository.getFile(
          runId: run.id,
          fileId: original.id,
        ))!.filePath,
        original.filePath,
      );
      expect(
        (await repository.getArtifactRevisions(
          runId: run.id,
          fileId: original.id,
        )).single.filePath,
        original.filePath,
      );
      expect(lines.join('\n'), contains('event=storage.file_journal.degraded'));
      expect(lines.join('\n'), isNot(contains('private sentinel')));
    },
  );

  test(
    'publication SQL failure retires only its journal-owned candidate',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      final workspace = await repository.workspaceDirectory(run.syncId!);
      final unrelated = File(p.join(workspace.path, 'unrelated.txt'));
      await unrelated.writeAsString('retained');
      await db.customStatement(
        "CREATE TRIGGER deny_file_insert BEFORE INSERT ON agent_workspace_files BEGIN SELECT RAISE(ABORT,'injected'); END",
      );
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await expectLater(
        repository.createArtifact(
          run: run,
          fileName: 'candidate.txt',
          content: 'private sentinel',
        ),
        throwsA(isA<Exception>()),
      );
      expect(await unrelated.readAsString(), 'retained');
      expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
      expect(
        await workspace
            .list()
            .where((entry) => entry is File && entry.path != unrelated.path)
            .toList(),
        isEmpty,
      );
      expect(lines.join('\n'), contains('event=storage.file_journal.degraded'));
      expect(lines.join('\n'), isNot(contains('private sentinel')));
    },
  );
}

class _RecoveryIdentity implements LocalDataIdentityPersistence {
  @override
  Future<LocalDataIdentity> read() async => const LocalDataIdentity.guest();
  @override
  Future<void> write(LocalDataIdentity identity) async {}
}

class _RecoveryConfirmation implements LocalDataSyncConfirmationPersistence {
  @override
  Future<void> clear(LocalDataIdentity identity) async {}
  @override
  Future<bool> isRequired(LocalDataIdentity identity) async => false;
  @override
  Future<void> setRequired(LocalDataIdentity identity) async {}
}

class _RecoveryHooks implements LocalDataPartitionHooks {
  @override
  Future<void> cancelChatStreamingIfActive() async {}
  @override
  Future<void> cancelAgentRunsIfActive() async {}
  @override
  Future<void> quiesceBackupsIfActive() async {}
  @override
  Future<void> quiesceSyncIfActive() async {}
  @override
  Future<void> closeDatabaseIfActive() async {}
  @override
  Future<void> invalidateAndRebuild(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseActiveAccountData(LocalDataIdentity identity) async {}
  @override
  Future<void> eraseClosedAccountDatabase(LocalDataIdentity identity) async {}
}

class _InterveningReadRepository extends AgentWorkspaceRepository {
  _InterveningReadRepository(super.db);
  Future<void> Function()? afterRead;

  @override
  Future<AgentWorkspaceFile?> getFile({
    required int runId,
    required int fileId,
  }) async {
    final file = await super.getFile(runId: runId, fileId: fileId);
    final action = afterRead;
    afterRead = null;
    await action?.call();
    return file;
  }
}

class _ObservedReadFile extends Fake implements File {
  _ObservedReadFile(this.delegate, this.onOpen, this.onChunk);
  final File delegate;
  final void Function(int?) onOpen;
  final void Function(int) onChunk;

  @override
  Future<String> resolveSymbolicLinks() => delegate.resolveSymbolicLinks();

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) =>
      delegate.open(mode: mode);

  @override
  Stream<List<int>> openRead([int? start, int? end]) {
    onOpen(end);
    return delegate.openRead(start, end).map((chunk) {
      onChunk(chunk.length);
      return chunk;
    });
  }
}
