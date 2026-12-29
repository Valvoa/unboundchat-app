// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/revisions/data/providers/revision_compare_provider.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';

import '../../../../../helpers/test_database.dart';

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
  late ProjectRepository projectRepository;
  late AgentRunRepository runRepository;
  late AgentWorkspaceRepository workspaceRepository;
  late RevisionCompareController controller;
  late AppDatabase db;

  setUp(() {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync('revision_compare_test_');
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    projectRepository = ProjectRepository(
      db,
      // This fixture owns a synthetic root, independently of app admission.
      workspaceStorage: () async =>
          WorkspaceStoragePaths(Directory(p.join(tempRoot.path, 'workspace'))),
    );
    runRepository = AgentRunRepository(db);
    workspaceRepository = AgentWorkspaceRepository(db);
    controller = RevisionCompareController(
      projectRepository: projectRepository,
      workspaceRepository: workspaceRepository,
      documentService: const AgentDocumentService(),
    );
  });

  tearDown(() async {
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  test('maps project text revisions to bounded sanitized excerpts', () async {
    final project = await projectRepository.createProject(name: 'Project');
    final file = await projectRepository.writeTextFile(
      projectId: project.id,
      fileName: 'notes.txt',
      content: r'C:\Users\example\secret.txt',
      mimeType: 'text/plain',
    );
    await projectRepository.writeTextFile(
      projectId: project.id,
      fileId: file.id,
      fileName: 'notes.txt',
      content: 'public note',
      mimeType: 'text/plain',
      mode: ProjectVaultWriteMode.overwrite,
      expectedRevision: file.currentRevision,
    );

    final result = await controller.compare(
      target: RevisionCompareTarget.projectFile(
        projectId: project.id,
        fileId: file.id,
      ),
      baseRevision: 1,
      targetRevision: 2,
    );

    expect(result.status, RevisionCompareStatus.changed);
    expect(result.deletedLineCount, 1);
    expect(result.insertedLineCount, 1);
    expect(result.excerpts.join('\n'), contains('[local path]'));
    expect(result.excerpts.join('\n'), isNot(contains(r'C:\Users')));
  });

  test('compares generated artifact revisions from immutable bytes', () async {
    final run = await runRepository.createRun(query: 'query', title: 'title');
    final artifact = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'artifact.txt',
      content: 'alpha\nshared',
      mimeType: 'text/plain',
    );
    await workspaceRepository.updateArtifactContent(
      runId: run.id,
      fileId: artifact.id,
      content: 'beta\nshared',
      mimeType: 'text/plain',
    );

    final revisions = await controller.revisions(
      RevisionCompareTarget.agentArtifact(runId: run.id, fileId: artifact.id),
    );
    final result = await controller.compare(
      target: RevisionCompareTarget.agentArtifact(
        runId: run.id,
        fileId: artifact.id,
      ),
      baseRevision: 1,
      targetRevision: 2,
    );

    expect(revisions.map((revision) => revision.revisionNumber), [1, 2]);
    expect(result.status, RevisionCompareStatus.changed);
    expect(result.deletedLineCount, 1);
    expect(result.insertedLineCount, 1);
    expect(result.excerpts, contains('- alpha'));
    expect(result.excerpts, contains('+ beta'));
  });

  test('exact comparison lets the UI event queue advance', () async {
    var eventProcessed = false;
    Timer.run(() => eventProcessed = true);
    final result = await controller.compareTextContent(
      oldText: List.generate(2000, (i) => 'old $i').join('\n'),
      newText: List.generate(2000, (i) => 'new $i').join('\n'),
      baseRevision: 1,
      targetRevision: 2,
      maxExcerpts: 12,
    );
    expect(eventProcessed, isTrue);
    expect(result.approximate, isFalse);
    expect(result.deletedLineCount, 2000);
    expect(result.insertedLineCount, 2000);
  });

  group('line-aligned text diff', () {
    test('aligns insertions and deletions with unified context', () async {
      final insertion = await controller.compareTextContent(
        oldText: 'one\nthree',
        newText: 'one\ntwo\nthree',
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      expect(insertion.insertedLineCount, 1);
      expect(insertion.deletedLineCount, 0);
      expect(insertion.changedLineCount, 0);
      expect(insertion.hunks, hasLength(1));
      expect(insertion.hunks.single.header, '@@ -1,2 +1,3 @@');
      expect(insertion.hunks.single.lines.map((line) => line.operation), [
        RevisionDiffOperation.context,
        RevisionDiffOperation.insert,
        RevisionDiffOperation.context,
      ]);

      final deletion = await controller.compareTextContent(
        oldText: 'one\ntwo\nthree',
        newText: 'one\nthree',
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      expect(deletion.insertedLineCount, 0);
      expect(deletion.deletedLineCount, 1);
      expect(deletion.hunks.single.lines.map((line) => line.operation), [
        RevisionDiffOperation.context,
        RevisionDiffOperation.delete,
        RevisionDiffOperation.context,
      ]);
    });

    test('pairs adjacent delete and insert as a modification', () async {
      final result = await controller.compareTextContent(
        oldText: 'before\nold value\nafter',
        newText: 'before\nnew value\nafter',
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      expect(result.insertedLineCount, 1);
      expect(result.deletedLineCount, 1);
      expect(result.changedLineCount, 1);
      expect(result.excerpts, containsAll(['- old value', '+ new value']));
    });

    test('represents a moved line as separately aligned edits', () async {
      final result = await controller.compareTextContent(
        oldText: 'alpha\nbeta\ngamma',
        newText: 'beta\nalpha\ngamma',
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      expect(result.insertedLineCount, 1);
      expect(result.deletedLineCount, 1);
      expect(result.changedLineCount, 0);
      expect(result.hunks, isNotEmpty);
    });

    test('falls back above 4000 total lines', () async {
      final oldText = List.generate(2001, (index) => 'old $index').join('\n');
      final newText = List.generate(2000, (index) => 'new $index').join('\n');
      final result = await controller.compareTextContent(
        oldText: oldText,
        newText: newText,
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      expect(result.approximate, isTrue);
      expect(result.hunks, isEmpty);
    });

    test('preserves hunk whitespace while redacting and bounding text', () async {
      final result = await controller.compareTextContent(
        oldText:
            '    print(1)  \n\tbuild\n  shared  \n\t/home/private/file sk-abcdefghijklmnopqrstuv',
        newText: '  print(1) \n    build\n  shared  \n\t${'x' * 250}',
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      final lines = result.hunks.expand((hunk) => hunk.lines).toList();
      expect(
        lines.map((line) => line.text),
        containsAll([
          '    print(1)  ',
          '\tbuild',
          '  print(1) ',
          '    build',
          '  shared  ',
          '\t[local path] [secret redacted]',
        ]),
      );
      expect(lines.every((line) => line.text.length <= 180), isTrue);
      expect(
        lines.map((line) => line.text).join('\n'),
        isNot(contains('private')),
      );
      expect(result.changedLineCount, 3);
    });

    test('scrubs every emitted hunk line', () async {
      final result = await controller.compareTextContent(
        oldText: 'same\n${r'C:\Users\example\secret.txt'}',
        newText: 'same\npublic',
        baseRevision: 1,
        targetRevision: 2,
        maxExcerpts: 12,
      );
      final emitted = result.hunks
          .expand((hunk) => hunk.lines)
          .map((line) => line.text);
      expect(emitted.join('\n'), contains('[local path]'));
      expect(emitted.join('\n'), isNot(contains(r'C:\Users')));
    });
  });

  test(
    'marks PDF comparisons unsupported when no text extractor exists',
    () async {
      final run = await runRepository.createRun(query: 'query', title: 'title');
      final artifact = await workspaceRepository.createBinaryArtifact(
        run: run,
        fileName: 'report.pdf',
        bytes: const [0x25, 0x50, 0x44, 0x46],
        mimeType: agentDocumentPdfMimeType,
      );
      await workspaceRepository.updateArtifactContent(
        runId: run.id,
        fileId: artifact.id,
        content: '%PDF second',
        mimeType: agentDocumentPdfMimeType,
      );

      final result = await controller.compare(
        target: RevisionCompareTarget.agentArtifact(
          runId: run.id,
          fileId: artifact.id,
        ),
        baseRevision: 1,
        targetRevision: 2,
      );

      expect(result.status, RevisionCompareStatus.unsupported);
      expect(result.excerpts, isEmpty);
    },
  );
}
