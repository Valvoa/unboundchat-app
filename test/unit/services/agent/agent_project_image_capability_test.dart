// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';

import '../../../helpers/test_database.dart';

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
  late ProjectRepository projectRepository;
  late AgentCapabilityKernel kernel;
  late Project project;
  late AgentRun run;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_project_image_capability_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);

    db = createTestDatabase();
    runRepository = AgentRunRepository(db);
    projectRepository = ProjectRepository(
      db,
      // This fixture owns a synthetic root, independently of app admission.
      workspaceStorage: () async =>
          WorkspaceStoragePaths(Directory(p.join(tempRoot.path, 'workspace'))),
    );
    kernel = AgentCapabilityKernel(
      [AgentViewProjectImageCapability(projectRepository)],
      runRepository: runRepository,
      permissionService: AgentPermissionService(runRepository),
    );
    project = await projectRepository.createProject(name: 'House');
    run = await runRepository.createRun(
      query: 'inspect project image',
      title: 'agent run',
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

  AgentCapabilityCall call(
    Map<String, dynamic> arguments, {
    bool modelSupportsVision = true,
  }) {
    return AgentCapabilityCall(
      run: run,
      name: 'agent_project_view_image',
      arguments: arguments,
      executionScope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: const {'agent_project_view_image'},
      ),
      modelId: 'openai/gpt-4o',
      modelSupportsVision: modelSupportsVision,
    );
  }

  test(
    'attaches project image without persisting image payload in audit',
    () async {
      final source = File(p.join(tempRoot.path, 'photo.jpg'));
      final imageBytes = [0xFF, 0xD8, 0xFF, 0xD9];
      await source.writeAsBytes(imageBytes);
      final file = await projectRepository.addFileFromPath(
        project: project,
        sourcePath: source.path,
        fileName: 'photo.jpg',
        mimeType: 'image/jpeg',
      );

      final result = await kernel.execute(call({'file_id': file.syncId}));

      expect(result.hasError, isFalse);
      expect(result.data['image_attached'], isTrue);
      expect(result.data['mime_type'], 'image/jpeg');
      expect(result.imageAttachments, hasLength(1));
      expect(result.imageAttachments.single.fileName, 'photo.jpg');
      expect(result.imageAttachments.single.mimeType, 'image/jpeg');
      expect(
        result.imageAttachments.single.base64Data,
        base64Encode(imageBytes),
      );

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains(base64Encode(imageBytes))));
      expect(persisted, isNot(contains(source.path)));
      expect(persisted, isNot(contains(file.filePath)));
    },
  );

  test('rejects non-image project files', () async {
    final source = File(p.join(tempRoot.path, 'notes.txt'));
    await source.writeAsString('not an image');
    final file = await projectRepository.addFileFromPath(
      project: project,
      sourcePath: source.path,
      fileName: 'notes.txt',
      mimeType: 'text/plain',
    );

    final result = await kernel.execute(call({'file_id': file.syncId}));

    expect(result.hasError, isTrue);
    expect(result.error, contains('not a supported image'));
    expect(result.imageAttachments, isEmpty);
  });

  test('rejects image viewing when selected model lacks vision', () async {
    final source = File(p.join(tempRoot.path, 'photo.jpg'));
    await source.writeAsBytes([0xFF, 0xD8, 0xFF, 0xD9]);
    final file = await projectRepository.addFileFromPath(
      project: project,
      sourcePath: source.path,
      fileName: 'photo.jpg',
      mimeType: 'image/jpeg',
    );

    final result = await kernel.execute(
      call({'file_id': file.syncId}, modelSupportsVision: false),
    );

    expect(result.hasError, isTrue);
    expect(result.error, contains('does not support image inputs'));
    expect(result.imageAttachments, isEmpty);
  });
}

String _encodedSteps(List<AgentRunStep> steps) {
  return steps
      .map((step) => '${step.inputJson ?? ''}${step.outputJson ?? ''}')
      .join('\n');
}
