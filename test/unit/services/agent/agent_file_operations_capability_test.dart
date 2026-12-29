// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as image;
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/mock_services.dart';

class _MediaCostRecorder extends Mock implements GenerationCostRecorder {
  bool called = false;
  bool settled = false;

  @override
  Future<T> runPaid<T>({
    ApiProviderType provider = ApiProviderType.openRouter,
    required String modelId,
    required Future<T> Function(PaidGenerationAttempt attempt) request,
    OpenRouterService? service,
    bool free = false,
    GenerationAdmissionReservation? parent,
  }) async {
    called = true;
    final attempt = PaidGenerationAttempt();
    final result = await request(attempt);
    settled = attempt.generationId == 'generation-1';
    return result;
  }
}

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
  late AgentWorkspaceRepository workspaceRepository;
  late ProjectRepository projectRepository;
  late AgentPermissionService permissionService;
  late AgentCapabilityKernel kernel;
  late Project project;
  late AgentRun run;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_file_operations_capability_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    runRepository = AgentRunRepository(db);
    workspaceRepository = AgentWorkspaceRepository(db);
    projectRepository = ProjectRepository(
      db,
      // This fixture owns a synthetic root, independently of app admission.
      workspaceStorage: () async =>
          WorkspaceStoragePaths(Directory(p.join(tempRoot.path, 'workspace'))),
    );
    permissionService = AgentPermissionService(runRepository);
    kernel = AgentCapabilityKernel(
      [
        AgentRenameWorkspaceFileCapability(workspaceRepository),
        AgentCopyWorkspaceFileCapability(workspaceRepository),
        AgentMoveWorkspaceFileCapability(workspaceRepository),
        AgentReadWorkspaceFileCapability(workspaceRepository),
        AgentEditWorkspaceFileCapability(workspaceRepository),
        AgentReadProjectFileCapability(projectRepository),
        AgentEditProjectFileCapability(projectRepository),
        AgentWriteProjectTextFileCapability(projectRepository),
        AgentCopyProjectFileCapability(projectRepository),
        AgentRenameProjectFileCapability(projectRepository),
        AgentMoveProjectFileCapability(projectRepository),
        AgentDeleteProjectFileCapability(runRepository, projectRepository),
        AgentExecuteProjectFileDeleteCapability(
          runRepository,
          projectRepository,
        ),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    project = await projectRepository.createProject(name: 'File Ops');
    run = await runRepository.createRun(
      query: 'file ops',
      title: 'file ops',
      metadata: {'attachedProjectId': project.id},
    );
  });

  tearDown(() async {
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  Future<void> grant(AgentPermissionCategory category) {
    return permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  AgentCapabilityCall call(String name, Map<String, dynamic> arguments) {
    return AgentCapabilityCall(
      run: run,
      name: name,
      arguments: arguments,
      executionScope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: {name},
      ),
      modelId: 'test-model',
    );
  }

  test(
    'project reads page by characters and lines, edits atomically, and appends',
    () async {
      await grant(AgentPermissionCategory.projectVaultRead);
      await grant(AgentPermissionCategory.projectVaultWrite);
      final file = await projectRepository.writeTextFile(
        projectId: project.id,
        fileName: 'notes.txt',
        content: 'one\nfoo\nfoo\nlast',
      );
      final page = await kernel.execute(
        call('agent_project_read_file', {
          'file_id': file.syncId,
          'offset': 4,
          'limit': 3,
        }),
      );
      expect(page.data['content'], 'foo');
      expect(page.data['total_chars'], 16);
      expect(page.data['total_lines'], 4);
      expect(page.data['next_offset'], 7);
      final beyond = await kernel.execute(
        call('agent_project_read_file', {
          'file_id': file.syncId,
          'offset': 100,
          'limit': 10,
        }),
      );
      expect(beyond.data['content'], isEmpty);
      expect(beyond.data['next_offset'], isNull);
      final lines = await kernel.execute(
        call('agent_project_read_file', {
          'file_id': file.syncId,
          'start_line': 2,
          'end_line': 3,
        }),
      );
      expect(lines.data['content'], 'foo\nfoo');
      final ambiguous = await kernel.execute(
        call('agent_project_edit_file', {
          'file_id': file.syncId,
          'edits': [
            {'old_text': 'foo', 'new_text': 'bar'},
          ],
        }),
      );
      expect(ambiguous.hasError, isTrue);
      expect(ambiguous.error, contains('2 matches'));
      final failedBatch = await kernel.execute(
        call('agent_project_edit_file', {
          'file_id': file.syncId,
          'edits': [
            {'old_text': 'one', 'new_text': 'two'},
            {'old_text': 'absent', 'new_text': 'x'},
          ],
        }),
      );
      expect(failedBatch.hasError, isTrue);
      expect(
        (await projectRepository.getFile(
          projectId: project.id,
          fileId: file.id,
        ))!.currentRevision,
        file.currentRevision,
      );
      final edited = await kernel.execute(
        call('agent_project_edit_file', {
          'file_id': file.syncId,
          'expected_revision': file.currentRevision,
          'edits': [
            {'old_text': 'foo', 'new_text': 'bar', 'replace_all': true},
          ],
        }),
      );
      expect(edited.hasError, isFalse);
      expect(edited.data['current_revision'], file.currentRevision + 1);
      final stale = await kernel.execute(
        call('agent_project_edit_file', {
          'file_id': file.syncId,
          'expected_revision': file.currentRevision,
          'edits': [
            {'old_text': 'bar', 'new_text': 'baz', 'replace_all': true},
          ],
        }),
      );
      expect(stale.hasError, isTrue);
      final appended = await kernel.execute(
        call('agent_project_write_text_file', {
          'file_id': file.id.toString(),
          'file_name': file.fileName,
          'content': '\nend',
          'mode': 'append',
        }),
      );
      expect(appended.hasError, isFalse);
      final finalText = await projectRepository.readProjectFileText(
        projectId: project.id,
        fileId: file.id,
      );
      expect(finalText, 'one\nbar\nbar\nlast\nend');
      final binary = await projectRepository.writeBinaryFile(
        projectId: project.id,
        fileName: 'photo.png',
        bytes: [1, 2, 3],
        mimeType: 'image/png',
      );
      final unsupported = await kernel.execute(
        call('agent_project_read_file', {'file_id': binary.syncId}),
      );
      expect(unsupported.data['supported'], isFalse);
    },
  );

  test(
    'workspace reads and edits text artifacts but rejects binary files',
    () async {
      await grant(AgentPermissionCategory.workspaceContentRead);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      final file = await workspaceRepository.createArtifact(
        run: run,
        fileName: 'draft.txt',
        content: 'red\nblue\ngreen',
        mimeType: 'text/plain',
      );
      final page = await kernel.execute(
        call('agent_workspace_read_file', {
          'file_id': file.syncId,
          'start_line': 2,
          'end_line': 2,
        }),
      );
      expect(page.data['content'], 'blue');
      final edited = await kernel.execute(
        call('agent_workspace_edit_file', {
          'file_id': file.syncId,
          'edits': [
            {'old_text': 'blue', 'new_text': 'cyan'},
          ],
        }),
      );
      expect(edited.hasError, isFalse);
      final current = await workspaceRepository.getFile(
        runId: run.id,
        fileId: file.id,
      );
      expect(current!.extractedText, 'red\ncyan\ngreen');
      final binary = await workspaceRepository.createBinaryArtifact(
        run: run,
        fileName: 'image.png',
        bytes: [1, 2, 3],
        mimeType: 'image/png',
      );
      final unsupported = await kernel.execute(
        call('agent_workspace_read_file', {'file_id': binary.syncId}),
      );
      expect(unsupported.data['supported'], isFalse);
      final rejectedEdit = await kernel.execute(
        call('agent_workspace_edit_file', {
          'file_id': binary.syncId,
          'edits': [
            {'old_text': 'x', 'new_text': 'y'},
          ],
        }),
      );
      expect(rejectedEdit.hasError, isTrue);
    },
  );

  test('edit refuses an update after capturing its source revision', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);
    await grant(AgentPermissionCategory.workspaceArtifactWrite);
    final file = await workspaceRepository.createArtifact(
      run: run,
      fileName: 'race.txt',
      content: 'original',
    );
    final racing = _ConcurrentWorkspaceRepository(db);
    racing.afterSnapshot = () async {
      await workspaceRepository.updateArtifactContent(
        runId: run.id,
        fileId: file.id,
        content: 'concurrent',
      );
    };
    final raceKernel = AgentCapabilityKernel(
      [AgentEditWorkspaceFileCapability(racing)],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final result = await raceKernel.execute(
      call('agent_workspace_edit_file', {
        'file_id': file.syncId,
        'expected_revision': file.localRevision,
        'edits': [
          {'old_text': 'original', 'new_text': 'stale'},
        ],
      }),
    );
    expect(result.hasError, isTrue);
    expect(result.data['error_type'], 'revision_conflict');
    expect(
      (await workspaceRepository.getFile(
        runId: run.id,
        fileId: file.id,
      ))!.extractedText,
      'concurrent',
    );
    final revisions = await workspaceRepository.getArtifactRevisions(
      runId: run.id,
      fileId: file.id,
    );
    expect(revisions.map((r) => r.revisionNumber), [1, 2]);
    expect(await File(revisions.first.filePath).readAsString(), 'original');
    expect(await File(revisions.last.filePath).readAsString(), 'concurrent');
    expect(
      logs.join('\n'),
      contains('event=agent.capability_execution.failed'),
    );
    expect(await db.select(db.workspacePublicationStages).get(), isEmpty);
  });

  test('uncached workspace text continues beyond the source prefix', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);
    // Multi-byte characters keep the offsets in Dart characters, not bytes.
    final content = '${'é' * 500000}${'z' * 500000}';
    final file = await workspaceRepository.createBinaryArtifact(
      run: run,
      fileName: 'large.txt',
      bytes: utf8.encode(content),
      mimeType: 'text/plain',
    );
    for (final offset in [400000, 500000, 900000, 1000000, 1100000]) {
      final result = await kernel.execute(
        call('agent_workspace_read_file', {
          'file_id': file.syncId,
          'offset': offset,
          'limit': 100000,
        }),
      );
      expect(result.hasError, isFalse);
      final start = offset.clamp(0, content.length);
      final end = (start + 100000).clamp(start, content.length);
      expect(result.data['content'], content.substring(start, end));
      expect(result.data['total_chars'], content.length);
      expect(result.data['total_lines'], 1);
      expect(result.data['truncated'], end < content.length);
      expect(result.data['next_offset'], end < content.length ? end : null);
      expect(result.data['returned_range'], {
        'start_offset': start,
        'end_offset': end,
      });
    }
  });

  test(
    'cached workspace line ranges retain access beyond the source window',
    () async {
      await grant(AgentPermissionCategory.workspaceContentRead);
      final file = await workspaceRepository.createArtifact(
        run: run,
        fileName: 'lines.txt',
        content: '${'a' * 600000}\nsecond\nthird',
      );
      final result = await kernel.execute(
        call('agent_workspace_read_file', {
          'file_id': file.syncId,
          'start_line': 2,
          'end_line': 2,
        }),
      );
      expect(result.data['content'], 'second');
      expect(result.data['total_lines'], 3);
      expect(result.data['source_truncated'], isFalse);
      expect(result.data['returned_range'], {
        'start_offset': 600001,
        'end_offset': 600007,
        'start_line': 2,
        'end_line': 2,
      });
    },
  );

  test('image output writes an artifact through the paid boundary', () async {
    final client = MockOpenRouterService();
    final recorder = _MediaCostRecorder();
    final bytes = image.encodePng(image.Image(width: 2, height: 3));
    when(() => client.consentAdmission).thenReturn(null);
    when(() => client.isFreeTier).thenReturn(false);
    when(
      () => client.streamMessage(
        transferPurpose: any(named: 'transferPurpose'),
        transferOperation: any(named: 'transferOperation'),
        modelId: any(named: 'modelId'),
        messages: any(named: 'messages'),
        supportsImageGeneration: any(named: 'supportsImageGeneration'),
        zdrEnabled: any(named: 'zdrEnabled'),
      ),
    ).thenAnswer(
      (_) => Stream.value(
        StreamingChunk(
          imageUrls: ['data:image/png;base64,${base64Encode(bytes)}'],
          generationId: 'generation-1',
        ),
      ),
    );
    final capability = AgentGenerateImageCapability(
      workspaceRepository,
      client,
      recorder,
      const [
        UnifiedModel(
          id: 'image-model',
          name: 'Image model',
          provider: ApiProviderType.openRouter,
          supportsImageGeneration: true,
        ),
      ],
    );
    expect(
      capability.definition.egress.map((field) => field.argument),
      contains('prompt'),
    );
    final result = await capability.execute(
      call('agent_generate_image', {'prompt': 'A red dot'}),
    );
    expect(result.hasError, isFalse);
    expect(result.data['width'], 2);
    expect(result.data['height'], 3);
    expect(result.imageAttachments, hasLength(1));
    expect(recorder.settled, isTrue);
    final files = await workspaceRepository.getFiles(run.id);
    expect(files.single.mimeType, 'image/png');
    final missing = AgentGenerateImageCapability(
      workspaceRepository,
      null,
      recorder,
      const [],
    );
    final noModel = await missing.execute(
      call('agent_generate_image', {'prompt': 'A red dot'}),
    );
    expect(noModel.data['error'], 'no_image_model');
  });

  for (final voice in [null, '', 'alloy']) {
    test(
      'speech output uses alloy for voice $voice through the paid boundary',
      () async {
        final client = MockOpenRouterService();
        final recorder = _MediaCostRecorder();
        when(() => client.consentAdmission).thenReturn(null);
        when(() => client.isFreeTier).thenReturn(false);
        when(
          () => client.generateSpeech(
            transferPurpose: any(named: 'transferPurpose'),
            transferOperation: any(named: 'transferOperation'),
            text: any(named: 'text'),
            modelId: any(named: 'modelId'),
            voice: any(named: 'voice'),
            zdrEnabled: any(named: 'zdrEnabled'),
            onGeneration: any(named: 'onGeneration'),
          ),
        ).thenAnswer((_) async => Uint8List.fromList(List.filled(100, 0)));
        final capability = AgentTextToSpeechCapability(
          workspaceRepository,
          client,
          recorder,
          'openRouter:audio-model',
        );
        final result = await capability.execute(
          call('agent_text_to_speech', {'text': 'Hello', 'voice': ?voice}),
        );
        expect(result.hasError, isFalse);
        verify(
          () => client.generateSpeech(
            transferPurpose: any(named: 'transferPurpose'),
            transferOperation: any(named: 'transferOperation'),
            text: 'Hello',
            modelId: 'audio-model',
            voice: 'alloy',
            zdrEnabled: any(named: 'zdrEnabled'),
            onGeneration: any(named: 'onGeneration'),
          ),
        ).called(1);
        expect(recorder.called, isTrue);
        expect(
          (await workspaceRepository.getFiles(run.id)).single.mimeType,
          'audio/wav',
        );
      },
    );
  }

  test('speech rejects a non-empty invalid voice', () async {
    final capability = AgentTextToSpeechCapability(
      workspaceRepository,
      null,
      _MediaCostRecorder(),
      null,
    );
    final result = await capability.execute(
      call('agent_text_to_speech', {'text': 'Hello', 'voice': 'bad voice!'}),
    );
    expect(result.error, 'Invalid voice name.');
  });

  test('workspace vision rejects a file over the image size guard', () async {
    final file = await workspaceRepository.createBinaryArtifact(
      run: run,
      fileName: 'oversize.png',
      bytes: [1, 2, 3],
      mimeType: 'image/png',
    );
    await (db.update(
      db.agentWorkspaceFiles,
    )..where((row) => row.id.equals(file.id))).write(
      const AgentWorkspaceFilesCompanion(fileSize: Value(10 * 1024 * 1024 + 1)),
    );
    final capability = AgentViewWorkspaceImageCapability(workspaceRepository);
    final result = await capability.execute(
      AgentCapabilityCall(
        run: run,
        name: 'agent_workspace_view_image',
        arguments: {'file_id': file.syncId},
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {'agent_workspace_view_image'},
        ),
        modelSupportsVision: true,
      ),
    );
    expect(result.hasError, isTrue);
    expect(result.error, contains('too large'));
  });

  test('workspace vision downscales a wide image before attachment', () async {
    final source = image.encodePng(image.Image(width: 2050, height: 2));
    final file = await workspaceRepository.createBinaryArtifact(
      run: run,
      fileName: 'wide.png',
      bytes: source,
      mimeType: 'image/png',
    );
    final result = await AgentViewWorkspaceImageCapability(workspaceRepository)
        .execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_workspace_view_image',
            arguments: {'file_id': file.syncId},
            executionScope: AgentCapabilityExecutionScope(
              runtimeTier: AgentCapabilityTier.agent,
              advertisedCapabilityNames: {'agent_workspace_view_image'},
            ),
            modelSupportsVision: true,
          ),
        );
    expect(result.hasError, isFalse);
    expect(result.data['downscaled'], isTrue);
    final attached = image.decodeImage(
      base64Decode(result.imageAttachments.single.base64Data),
    );
    expect(attached!.width, 2048);
  });

  test(
    'workspace copy move and ambiguity return structured safe results',
    () async {
      await grant(AgentPermissionCategory.workspaceContentRead);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      final source = File(p.join(tempRoot.path, 'source.txt'));
      await source.writeAsString('Private workspace operation body');
      final stored = await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'source.txt',
        kind: AgentWorkspaceFileKind.document,
        mimeType: 'text/plain',
      );

      final copy = await kernel.execute(
        call('agent_workspace_copy_file', {
          'file_id': stored.syncId,
          'target_file_name': 'copy.txt',
        }),
      );
      final conflict = await kernel.execute(
        call('agent_workspace_copy_file', {
          'file_id': stored.syncId,
          'target_file_name': 'copy.txt',
        }),
      );
      final move = await kernel.execute(
        call('agent_workspace_move_file', {
          'file_id': copy.data['file_id'],
          'target_file_name': 'moved.txt',
        }),
      );

      expect(copy.hasError, isFalse);
      expect(copy.data['copied'], isTrue);
      expect(conflict.hasError, isTrue);
      expect(conflict.data['error_type'], 'target_conflict');
      expect(move.hasError, isFalse);
      expect(move.data['moved'], isTrue);
      expect(move.data['file_name'], 'moved.txt');

      final copyStep = (await runRepository.getSteps(
        run.id,
      )).firstWhere((step) => step.capability == 'agent_workspace_copy_file');
      final copyInput = jsonDecode(copyStep.inputJson!) as Map<String, dynamic>;
      final copyOutput =
          jsonDecode(copyStep.outputJson!) as Map<String, dynamic>;
      expect(copyInput['fileOperation']['phase'], 'start');
      expect(copyInput['fileOperation']['operation_kind'], 'copy');
      expect(copyInput['fileOperation']['source_file_id'], stored.syncId);
      expect(copyInput['fileOperation']['target_file_name'], 'copy.txt');
      expect(copyOutput['fileOperation']['phase'], 'finish');
      expect(copyOutput['fileOperation']['copied'], isTrue);
      expect(copyOutput['fileOperation']['file_name'], 'copy.txt');

      final duplicatePath = File(p.join(tempRoot.path, 'duplicate.txt'));
      await duplicatePath.writeAsString('Private duplicate body');
      final workspace = await workspaceRepository.workspaceDirectory(
        run.syncId!,
      );
      final duplicateStoredPath = p.join(workspace.path, 'duplicate-b.txt');
      await duplicatePath.copy(duplicateStoredPath);
      await db
          .into(db.agentWorkspaceFiles)
          .insert(
            AgentWorkspaceFilesCompanion.insert(
              runId: run.id,
              filePath: duplicateStoredPath,
              fileName: 'source.txt',
              kind: AgentWorkspaceFileKind.document,
              fileSize: duplicatePath.lengthSync(),
              createdAt: Value(DateTime(2026, 6, 29)),
              updatedAt: Value(DateTime(2026, 6, 29)),
              syncId: const Value('duplicate-source-file'),
            ),
          );
      final ambiguous = await kernel.execute(
        call('agent_workspace_rename_file', {
          'file_name': 'source.txt',
          'new_file_name': 'renamed.txt',
        }),
      );

      expect(ambiguous.hasError, isTrue);
      expect(ambiguous.data['error_type'], 'ambiguous_source');
      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains(tempRoot.path)));
      expect(persisted, isNot(contains(stored.filePath)));
      expect(persisted, isNot(contains('Private workspace operation body')));
      expect(persisted, isNot(contains('Private duplicate body')));
    },
  );

  test(
    'project copy overwrite uses revisions and maps stale revision errors',
    () async {
      await grant(AgentPermissionCategory.projectVaultWrite);
      final source = await projectRepository.writeTextFile(
        projectId: project.id,
        fileName: 'source.txt',
        content: 'Private project source body',
      );
      final target = await projectRepository.writeTextFile(
        projectId: project.id,
        fileName: 'target.txt',
        content: 'Private project target body',
      );

      final overwrite = await kernel.execute(
        call('agent_project_copy_file', {
          'file_id': source.syncId,
          'target_file_name': 'target.txt',
          'mode': 'overwrite',
          'target_expected_revision': target.currentRevision,
        }),
      );
      final stale = await kernel.execute(
        call('agent_project_copy_file', {
          'file_id': source.syncId,
          'target_file_name': 'target.txt',
          'mode': 'overwrite',
          'target_expected_revision': target.currentRevision,
        }),
      );
      final renameConflict = await kernel.execute(
        call('agent_project_rename_file', {
          'file_id': source.syncId,
          'new_file_name': 'target.txt',
          'expected_revision': source.currentRevision,
        }),
      );

      expect(overwrite.hasError, isFalse);
      expect(overwrite.data['copied'], isTrue);
      expect(overwrite.data['overwrote_existing'], isTrue);
      expect(overwrite.data['current_revision'], 2);
      expect(stale.hasError, isTrue);
      expect(stale.data['error_type'], 'revision_conflict');
      expect(renameConflict.hasError, isTrue);
      expect(renameConflict.data['error_type'], 'target_conflict');
      final staleStep = (await runRepository.getSteps(run.id)).lastWhere(
        (step) =>
            step.capability == 'agent_project_copy_file' &&
            step.status == AgentRunStepStatus.failed,
      );
      final staleInput =
          jsonDecode(staleStep.inputJson!) as Map<String, dynamic>;
      final staleOutput =
          jsonDecode(staleStep.outputJson!) as Map<String, dynamic>;
      expect(staleInput['fileOperation']['operation_kind'], 'copy');
      expect(staleInput['fileOperation']['target_file_name'], 'target.txt');
      expect(staleOutput['fileOperation']['error_type'], 'revision_conflict');
      expect(
        staleOutput['fileOperation']['recovery_hint_key'],
        'revision_conflict',
      );
      final revisions = await projectRepository.getFileRevisions(
        projectId: project.id,
        fileId: target.id,
      );
      expect(revisions.map((revision) => revision.revisionNumber), [1, 2]);
      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains(tempRoot.path)));
      expect(persisted, isNot(contains(source.filePath)));
      expect(persisted, isNot(contains(target.filePath)));
      expect(persisted, isNot(contains('Private project source body')));
      expect(persisted, isNot(contains('Private project target body')));
    },
  );

  test(
    'project delete drafts confirmation and blocks unconfirmed tombstone',
    () async {
      await grant(AgentPermissionCategory.projectVaultWrite);
      final file = await projectRepository.writeTextFile(
        projectId: project.id,
        fileName: 'delete-me.txt',
        content: 'Private project delete body',
      );

      final draft = await kernel.execute(
        call('agent_project_delete_file', {'file_id': file.syncId}),
      );
      final unconfirmed = await kernel.execute(
        call('agent_project_execute_delete_file', {
          'draft_id': draft.data['draft_id'],
          'confirmation_token': draft.data['confirmation_token'],
          'file_id': file.syncId,
        }),
      );
      final stillPresent = await projectRepository.getFile(
        projectId: project.id,
        fileId: file.id,
      );

      expect(draft.hasError, isFalse);
      expect(draft.data['status'], 'pending_confirmation');
      expect(unconfirmed.hasError, isTrue);
      expect(unconfirmed.data['error_type'], 'external_action_invalidStatus');
      expect(stillPresent, isNotNull);

      await runRepository.confirmExternalActionDraft(
        runId: run.id,
        draftId: draft.data['draft_id']!.toString(),
        confirmationToken: draft.data['confirmation_token']!.toString(),
      );
      final confirmed = await kernel.execute(
        call('agent_project_execute_delete_file', {
          'draft_id': draft.data['draft_id'],
          'confirmation_token': draft.data['confirmation_token'],
          'file_id': file.syncId,
        }),
      );
      final deleted = await projectRepository.getFile(
        projectId: project.id,
        fileId: file.id,
      );
      final tombstoned = await projectRepository.getFile(
        projectId: project.id,
        fileId: file.id,
        includeDeleted: true,
      );

      expect(confirmed.hasError, isFalse);
      expect(confirmed.data['deleted'], isTrue);
      expect(confirmed.data['mode'], 'tombstone');
      expect(deleted, isNull);
      expect(tombstoned, isNotNull);
      expect(tombstoned!.isDeleted, isTrue);

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains(tempRoot.path)));
      expect(persisted, isNot(contains(file.filePath)));
      expect(persisted, isNot(contains('Private project delete body')));
    },
  );
}

String _encodedSteps(List<AgentRunStep> steps) {
  return jsonEncode(
    steps
        .map(
          (step) => {
            'input': step.inputJson,
            'output': step.outputJson,
            'error': step.errorMessage,
          },
        )
        .toList(growable: false),
  );
}

class _ConcurrentWorkspaceRepository extends AgentWorkspaceRepository {
  _ConcurrentWorkspaceRepository(super.db);
  Future<void> Function()? afterSnapshot;

  @override
  Future<List<AgentWorkspaceFile>> getFiles(int runId) async {
    final files = await super.getFiles(runId);
    final action = afterSnapshot;
    afterSnapshot = null;
    await action?.call();
    return files;
  }
}
