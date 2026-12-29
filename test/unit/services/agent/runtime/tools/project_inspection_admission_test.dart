// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/runtime/contracts/turn_analytics.dart';
import 'dart:typed_data';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/workspace/data/drift_workspace_file_store.dart';
import 'package:unboundchat/features/workspace/data/legacy_project_mount_backend.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/core/privacy/ai_transfer_operation.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/features/workspace/domain/workspace_path.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_capabilities.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/agent/runtime/contracts/capability_gateway.dart';
import 'package:unboundchat/services/agent/runtime/contracts/run_context_registry.dart';
import 'package:unboundchat/services/agent/runtime/contracts/tool_surface.dart';
import 'package:unboundchat/services/agent/runtime/contracts/turn_types.dart';
import 'package:unboundchat/services/agent/runtime/tools/media/document_tool_family.dart';

import '../../../../../helpers/test_database.dart';

class _Store extends Fake implements WorkspaceFileStore {
  _Store([this.delegate]);
  final WorkspaceFileStore? delegate;
  int revision = 1;
  String uuid = 'private-project-file';
  int reads = 0;
  bool mutateDuringRead = false;
  @override
  Future<WorkspaceEntry?> stat(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
  ) async => delegate != null
      ? delegate!.stat(scope, path)
      : WorkspaceEntry(
          fileUuid: uuid,
          path: path,
          kind: WorkspaceEntryKind.file,
          mimeType: 'image/png',
          sizeBytes: 3,
          revision: revision,
          updatedAt: DateTime.utc(2026),
        );
  @override
  Future<Uint8List> readRevision(
    WorkspaceScopeBinding scope,
    WorkspacePath path,
    int revision,
  ) async {
    reads++;
    if (mutateDuringRead) this.revision++;
    return delegate != null
        ? delegate!.readRevision(scope, path, revision)
        : Uint8List.fromList([1, 2, 3]);
  }
}

class _Turn extends Fake implements RuntimeTurnScope {
  @override
  TurnAnalytics? get analytics => null;

  _Turn(this.run, this.workspace);
  @override
  final AgentRun run;
  @override
  final WorkspaceScopeBinding workspace;
}

class _State extends Fake implements ToolAdapterState {}

class _Engine implements AgentOcrEngine, AgentUiAnnotationEngine {
  final sources = <AgentOcrSource>[];
  @override
  Future<AgentOcrResult> extractText({
    required String modelId,
    required AgentOcrSource source,
    required int maxTextChars,
    required int maxTables,
    required int maxTableRows,
    required int maxCharts,
    required int maxChartSeries,
    required int maxChartPoints,
    String? purpose,
    bool zdrEnabled = false,
    bool supportsZdr = false,
    bool Function()? requestIsCurrent,
    AiTransferOperation? transferOperation,
  }) async {
    sources.add(source);
    return const AgentOcrResult(
      text: 'ocr',
      tables: [],
      totalTextChars: 3,
      truncated: false,
    );
  }

  @override
  Future<AgentUiAnnotationResult> annotateUiScreenshot({
    required String modelId,
    required AgentOcrSource source,
    required int maxElements,
    required int maxIssues,
    String? purpose,
    bool zdrEnabled = false,
    bool supportsZdr = false,
    bool Function()? requestIsCurrent,
    AiTransferOperation? transferOperation,
  }) async {
    sources.add(source);
    return const AgentUiAnnotationResult(
      elements: [],
      issues: [],
      coordinateStatus: AgentUiCoordinateStatus.unavailable,
      truncated: false,
    );
  }
}

class _Invoker implements KernelInvoker {
  _Invoker(this.execute);
  final Future<AgentCapabilityResult> Function(String, Map<String, Object?>)
  execute;
  String? name;
  Map<String, Object?>? arguments;
  @override
  Future<KernelInvocationResult> call(
    String name,
    Map<String, Object?> args,
  ) async {
    this.name = name;
    arguments = args;
    return KernelInvocationResult(
      kernelName: name,
      result: await execute(name, args),
      purity: AgentCapabilityPurity.pureRead,
      dispatched: true,
    );
  }

  @override
  AgentPermissionDecision preview(
    String name,
    Map<String, Object?> arguments,
  ) =>
      throw StateError('A permission preview cannot authorize a project read.');
}

class _Paths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _Paths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getApplicationDocumentsPath() async => root;
}

void main() {
  for (final tool in ['ocr_extract', 'ui_annotate']) {
    group(tool, () {
      late AppDatabase db;
      late AgentRunRepository runs;
      late AgentPermissionService permissions;
      late AgentRun run;
      late _Store files;
      late _Engine engine;
      late InMemoryRuntimeRunContextRegistry contexts;
      late AgentCapabilityKernel kernel;
      late DocumentInspectToolAdapter adapter;
      late ToolInvocationContext invocation;
      late _Invoker invoker;
      bool ownerChanged = false;

      AgentCapabilityKernel buildKernel() => AgentCapabilityKernel(
        [
          AgentProjectExtractOcrCapability(
            ProjectRepository(db),
            engine,
            workspaceFiles: () async {
              if (ownerChanged) throw const LocalDataWorkAdmissionException();
              return files;
            },
            contexts: contexts,
          ),
          AgentProjectAnnotateUiScreenshotCapability(
            ProjectRepository(db),
            engine,
            workspaceFiles: () async {
              if (ownerChanged) throw const LocalDataWorkAdmissionException();
              return files;
            },
            contexts: contexts,
          ),
        ],
        runRepository: runs,
        permissionService: permissions,
      );

      Future<AgentCapabilityResult> execute(
        String name,
        Map<String, Object?> args, {
        bool cancelled = false,
      }) => kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: name,
          arguments: args.cast<String, dynamic>(),
          executionScope: AgentCapabilityExecutionScope(
            runtimeTier: AgentCapabilityTier.agent,
            advertisedCapabilityNames: {name},
          ),
          modelId: 'test-model',
          modelSupportsVision: true,
          isCancelled: () => cancelled,
        ),
      );

      Future<AgentPermissionRequest> pending() async =>
          AgentPermissionState.fromRunMetadata(
            runs.decodeMetadata((await runs.getRun(run.id)).metadata),
          ).pendingRequests.single;

      setUp(() async {
        ownerChanged = false;
        db = createTestDatabase();
        await db.customStatement(
          "INSERT INTO conversations (id,title) VALUES (1,'chat')",
        );
        runs = AgentRunRepository(db);
        permissions = AgentPermissionService(runs);
        run = await runs.createRun(
          conversationId: 1,
          query: 'inspect',
          title: 'inspect',
          metadata: {
            'attachedProjectId': 2,
            agentPermissionsMetadataKey: const AgentPermissionState(
              autonomy: AgentAutonomyMode.askEveryTime,
              grants: {
                AgentPermissionCategory.ocrImageExtraction,
                AgentPermissionCategory.workspaceContentRead,
              },
              askFirst: {AgentPermissionCategory.projectVaultRead},
            ).toJson(),
          },
        );
        files = _Store();
        engine = _Engine();
        contexts = InMemoryRuntimeRunContextRegistry();
        final turn = _Turn(
          run,
          const WorkspaceScopeBinding(conversationId: 1, projectId: 2),
        );
        contexts.bind(run.id, turn);
        kernel = buildKernel();
        invoker = _Invoker((name, args) => execute(name, args));
        adapter = DocumentInspectToolAdapter(
          tool,
          () => files,
          AgentWorkspaceRepository(db),
        );
        invocation = ToolInvocationContext(
          toolCallId: 'inspect-call',
          toolName: tool,
          arguments: {'path': '/project/private.png'},
          rawArguments: '{}',
          turn: turn,
          kernel: invoker,
          state: _State(),
        );
      });
      tearDown(() => db.close());

      test(
        'read approval precedes bytes; provider approval is separately bound after reconstruction',
        () async {
          final waiting = await adapter.execute(invocation);
          expect(waiting.content, contains('requires user confirmation'));
          expect(files.reads, 0);
          expect(engine.sources, isEmpty);
          expect(await AgentWorkspaceRepository(db).getFiles(run.id), isEmpty);
          final read = await pending();
          expect(read.category, AgentPermissionCategory.projectVaultRead);
          expect(read.scope, isNull);
          final captured = Map<String, Object?>.of(invoker.arguments!);
          final name = invoker.name!;
          await permissions.allowOnceForRun(
            runId: run.id,
            category: read.category,
          );
          kernel = buildKernel();
          final providerWaiting = await execute(name, captured);
          expect(providerWaiting.hasError, isTrue);
          expect(files.reads, 1);
          expect(engine.sources, isEmpty);
          final provider = await pending();
          expect(provider.scope, isNotNull);
          await permissions.allowOnceForRun(
            runId: run.id,
            category: provider.category,
            scope: provider.scope,
          );
          kernel = buildKernel();
          final approved = await execute(name, captured);
          expect(approved.hasError, isFalse);
          expect(engine.sources.single.bytes, [1, 2, 3]);
          final resumed = await adapter.completeAfterRestart(
            invocation,
            pausedInvocationIndex: 0,
            pausedResult: KernelInvocationResult(
              kernelName: name,
              result: approved,
              purity: AgentCapabilityPurity.pureRead,
              dispatched: true,
            ),
            earlierInvocationResults: [],
          );
          expect(resumed.content, isNot(contains('error')));
          expect(engine.sources, hasLength(1));
        },
      );

      test(
        'read denial performs neither content access nor provider dispatch',
        () async {
          await permissions.denyForRun(
            runId: run.id,
            category: AgentPermissionCategory.projectVaultRead,
          );
          final denied = await adapter.execute(invocation);
          expect(denied.content, contains('denied'));
          expect(files.reads, 0);
          expect(engine.sources, isEmpty);
        },
      );

      for (final changed in [
        'revision',
        'uuid',
        'scope',
        'cancel',
        'account',
      ]) {
        test(
          '$changed after parked read admission cannot inspect a replacement source',
          () async {
            await adapter.execute(invocation);
            final captured = Map<String, Object?>.of(invoker.arguments!);
            await permissions.allowOnceForRun(
              runId: run.id,
              category: AgentPermissionCategory.projectVaultRead,
            );
            if (changed == 'revision') files.revision++;
            if (changed == 'uuid') files.uuid = 'replacement';
            if (changed == 'scope') {
              contexts.bind(
                run.id,
                _Turn(
                  run,
                  const WorkspaceScopeBinding(conversationId: 9, projectId: 8),
                ),
              );
            }
            kernel = buildKernel();
            if (changed == 'account') {
              ownerChanged = true;
              await expectLater(
                execute(invoker.name!, captured),
                throwsA(isA<LocalDataWorkAdmissionException>()),
              );
            } else if (changed == 'cancel') {
              await expectLater(
                execute(invoker.name!, captured, cancelled: true),
                throwsA(isA<AgentCapabilityCancelledException>()),
              );
            } else {
              expect((await execute(invoker.name!, captured)).hasError, isTrue);
            }
            expect(files.reads, 0);
            expect(engine.sources, isEmpty);
          },
        );
      }

      test(
        'mutation while reading refuses provider approval for the changed source',
        () async {
          await adapter.execute(invocation);
          await permissions.allowOnceForRun(
            runId: run.id,
            category: AgentPermissionCategory.projectVaultRead,
          );
          files.mutateDuringRead = true;
          expect(
            (await execute(invoker.name!, invoker.arguments!)).hasError,
            isTrue,
          );
          expect(engine.sources, isEmpty);
        },
      );
    });
  }
  for (final migrated in [false, true]) {
    test(
      'real ${migrated ? 'workspace' : 'legacy'} project mount inspects the pinned revision without a run copy',
      () async {
        TestWidgetsFlutterBinding.ensureInitialized();
        final root = Directory.systemTemp.createTempSync(
          'project-inspection-mount-',
        );
        addTearDown(() => root.delete(recursive: true));
        final previous = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _Paths(p.join(root.path, 'support'));
        AppDirectories.clearCache();
        addTearDown(() {
          PathProviderPlatform.instance = previous;
          AppDirectories.clearCache();
        });
        final db = createTestDatabase();
        addTearDown(db.close);
        await db.customStatement(
          "INSERT INTO conversations (id,title) VALUES (1,'chat')",
        );
        final paths = WorkspaceStoragePaths(
          Directory(p.join(root.path, 'workspace')),
        );
        final projects = ProjectRepository(
          db,
          workspaceStorage: () async => paths,
        );
        final project = await projects.createProject(name: 'Project');
        final runs = AgentRunRepository(db);
        final run = await runs.createRun(
          conversationId: 1,
          query: 'inspect',
          title: 'inspect',
          metadata: {
            'attachedProjectId': project.id,
            agentPermissionsMetadataKey: agentPermissionStateForAutonomy(
              AgentAutonomyMode.fullyAutonomous,
            ).toJson(),
          },
        );
        final files = _Store(
          DriftWorkspaceFileStore(
            db,
            paths,
            legacyProjects: LegacyProjectMountBackend(projects),
          ),
        );
        final path = WorkspacePath.parse('/project/private.png');
        final scope = WorkspaceScopeBinding(
          conversationId: 1,
          projectId: project.id,
        );
        if (migrated) {
          await db.customStatement(
            "INSERT INTO app_data_migrations (migration_key,status) VALUES ('workspace_project_files_v1','completed')",
          );
          await files.delegate!.writeBytes(
            scope,
            path,
            Uint8List.fromList([2, 2, 2]),
            mimeType: 'image/png',
            actor: WorkspaceActor.agent,
          );
        } else {
          await projects.writeBinaryFile(
            projectId: project.id,
            fileName: 'private.png',
            bytes: [2, 2, 2],
            mimeType: 'image/png',
          );
        }
        final contexts = InMemoryRuntimeRunContextRegistry();
        final turn = _Turn(run, scope);
        contexts.bind(run.id, turn);
        final engine = _Engine();
        final kernel = AgentCapabilityKernel(
          [
            AgentProjectExtractOcrCapability(
              projects,
              engine,
              workspaceFiles: () async => files,
              contexts: contexts,
            ),
            AgentProjectAnnotateUiScreenshotCapability(
              projects,
              engine,
              workspaceFiles: () async => files,
              contexts: contexts,
            ),
          ],
          runRepository: runs,
          permissionService: AgentPermissionService(runs),
        );
        final invoker = _Invoker(
          (name, args) => kernel.execute(
            AgentCapabilityCall(
              run: run,
              name: name,
              arguments: args.cast<String, dynamic>(),
              executionScope: AgentCapabilityExecutionScope(
                runtimeTier: AgentCapabilityTier.agent,
                advertisedCapabilityNames: {name},
              ),
              modelId: 'test',
              modelSupportsVision: true,
            ),
          ),
        );
        final runFiles = AgentWorkspaceRepository(db);
        for (final tool in ['ocr_extract', 'ui_annotate']) {
          final outcome =
              await DocumentInspectToolAdapter(
                tool,
                () => files,
                runFiles,
              ).execute(
                ToolInvocationContext(
                  toolCallId: tool,
                  toolName: tool,
                  arguments: {'path': path.display},
                  rawArguments: '{}',
                  turn: turn,
                  kernel: invoker,
                  state: _State(),
                ),
              );
          expect(outcome.content, isNot(contains('error')));
        }
        expect(engine.sources.map((source) => source.bytes), [
          [2, 2, 2],
          [2, 2, 2],
        ]);
        expect(await runFiles.getFiles(run.id), isEmpty);
      },
    );
  }
}
