// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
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
  late AgentPermissionService permissionService;
  late AgentCapabilityKernel kernel;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'artifact_capabilities_filename_note_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    runRepository = AgentRunRepository(db);
    final workspaceRepository = AgentWorkspaceRepository(db);
    permissionService = AgentPermissionService(runRepository);
    kernel = AgentCapabilityKernel(
      [
        AgentCreateArtifactCapability(workspaceRepository),
        AgentWriteMarkdownArtifactCapability(workspaceRepository),
        AgentWriteNoteCapability(workspaceRepository),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
  });

  tearDown(() async {
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  });

  Future<AgentCapabilityResult> execute({
    required String query,
    required String name,
    required Map<String, dynamic> arguments,
  }) async {
    final run = await runRepository.createRun(
      query: query,
      title: 'Artifact filename note test',
      metadata: const {},
    );
    await permissionService.allowOnceForRun(
      runId: run.id,
      category: AgentPermissionCategory.workspaceArtifactWrite,
    );
    return kernel.execute(
      AgentCapabilityCall(
        run: run,
        name: name,
        arguments: arguments,
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
        modelId: 'test-model',
      ),
    );
  }

  test('create artifact adds note when query filename differs', () async {
    final result = await execute(
      query: 'Please save this as report.pdf',
      name: 'agent_workspace_create_artifact',
      arguments: {'file_name': 'summary.txt', 'content': 'Summary'},
    );

    expect(result.hasError, isFalse);
    expect(result.data.containsKey('note'), isTrue);
    expect(
      result.data['note'],
      isA<String>().having(
        (value) => value,
        'value',
        allOf(isNotEmpty, contains('report.pdf')),
      ),
    );
  });

  test(
    'markdown artifact omits note for case-insensitive exact match',
    () async {
      final result = await execute(
        query: 'Please write Notes.MD for the meeting',
        name: 'agent_workspace_write_markdown_artifact',
        arguments: {'file_name': 'notes', 'content': '# Notes'},
      );

      expect(result.hasError, isFalse);
      expect(result.data.containsKey('note'), isFalse);
    },
  );

  test('write note omits note when query has no filename extension', () async {
    final result = await execute(
      query: 'Write a summary of the meeting',
      name: 'agent_workspace_write_note',
      arguments: {'title': 'Meeting summary', 'body': 'Decisions made.'},
    );

    expect(result.hasError, isFalse);
    expect(result.data.containsKey('note'), isFalse);
  });

  test(
    'create artifact omits note when query has more than three candidates',
    () async {
      final result = await execute(
        query: 'Compare one.txt, two.md, three.csv, and four.json',
        name: 'agent_workspace_create_artifact',
        arguments: {'file_name': 'summary.txt', 'content': 'Summary'},
      );

      expect(result.hasError, isFalse);
      expect(result.data.containsKey('note'), isFalse);
    },
  );
}
