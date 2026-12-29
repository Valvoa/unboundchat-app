// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent.dart';
import 'package:unboundchat/services/privacy/ai_transfer_consent_store.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/privacy/ai_transfer_operation.dart';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_capabilities.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/services/cost/generation_cost_recorder.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

class _MockOpenRouterService extends Mock implements OpenRouterService {}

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

class _MockGenerationCostRecorder extends Mock
    implements GenerationCostRecorder {}

void main() {
  setUpAll(() {
    registerFallbackValue(<ChatMessage>[]);
    registerFallbackValue(const GenerationCostMetadata());
  });

  test(
    'OCR requests reach the provider only inside the paid boundary',
    () async {
      final openRouter = _MockOpenRouterService();
      final recorder = _MockGenerationCostRecorder();
      final attempts = <PaidGenerationAttempt>[];
      var insideBoundary = false;
      final sentInside = <bool>[];
      when(() => openRouter.isFreeTier).thenReturn(false);
      when(
        () => openRouter.streamMessage(
          transferPurpose: AiTransferPurpose.ocr,
          transferOperation: any(named: 'transferOperation'),
          modelId: any(named: 'modelId'),
          messages: any(named: 'messages'),
        ),
      ).thenAnswer((_) {
        sentInside.add(insideBoundary);
        return Stream.value(
          const StreamingChunk(content: '{}', generationId: 'gen-ocr'),
        );
      });
      when(
        () => recorder.runPaid<void>(
          modelId: 'openrouter/test',
          service: openRouter,
          free: false,
          request: any(named: 'request'),
        ),
      ).thenAnswer((call) async {
        final attempt = PaidGenerationAttempt();
        attempts.add(attempt);
        insideBoundary = true;
        try {
          await (call.namedArguments[#request]
              as Future<void> Function(PaidGenerationAttempt))(attempt);
        } finally {
          insideBoundary = false;
        }
      });
      final engine = OpenRouterAgentOcrEngine(
        openRouter,
        costRecorder: recorder,
      );
      const source = AgentOcrSource(
        bytes: [1, 2, 3],
        mimeType: 'image/png',
        fileName: 'screen.png',
        kind: AgentOcrSourceKind.image,
      );

      await engine.extractText(
        modelId: 'openrouter/test',
        source: source,
        maxTextChars: 100,
        maxTables: 1,
        maxTableRows: 1,
        maxCharts: 1,
        maxChartSeries: 1,
        maxChartPoints: 1,
      );
      await engine.annotateUiScreenshot(
        modelId: 'openrouter/test',
        source: source,
        maxElements: 1,
        maxIssues: 1,
      );

      expect(sentInside, [true, true]);
      expect(attempts.map((attempt) => attempt.generationId), [
        'gen-ocr',
        'gen-ocr',
      ]);
      verifyNever(
        () => recorder.recordOpenRouter(
          modelId: any(named: 'modelId'),
          metadata: any(named: 'metadata'),
          service: any(named: 'service'),
        ),
      );
    },
  );

  for (final field in ['headers', 'rows']) {
    for (final overflow in ['columns', 'cell']) {
      for (final clipped in [false, true]) {
        test(
          'OCR reports clipped $field $overflow, clipped=$clipped',
          () async {
            final openRouter = _MockOpenRouterService();
            final cells = overflow == 'columns'
                ? List.filled(clipped ? 41 : 40, 'cell')
                : ['x' * (clipped ? 1001 : 1000)];
            when(
              () => openRouter.streamMessage(
                transferPurpose: AiTransferPurpose.ocr,
                transferOperation: any(named: 'transferOperation'),
                modelId: any(named: 'modelId'),
                messages: any(named: 'messages'),
              ),
            ).thenAnswer(
              (_) => Stream.value(
                StreamingChunk(
                  content: jsonEncode({
                    'tables': [
                      {
                        field: field == 'rows' ? [cells] : cells,
                      },
                    ],
                  }),
                ),
              ),
            );
            final result = await OpenRouterAgentOcrEngine(openRouter)
                .extractText(
                  modelId: 'openrouter/test',
                  source: const AgentOcrSource(
                    bytes: [1],
                    mimeType: 'image/png',
                    fileName: 'test.png',
                    kind: AgentOcrSourceKind.image,
                  ),
                  maxTextChars: 100,
                  maxTables: 1,
                  maxTableRows: 1,
                  maxCharts: 0,
                  maxChartSeries: 0,
                  maxChartPoints: 0,
                );
            final table = result.tables.single;
            final values = field == 'rows' ? table.rows.single : table.headers;
            expect(values.length, overflow == 'columns' ? 40 : 1);
            expect(values.first.length, overflow == 'cell' ? 1000 : 4);
            expect(table.fidelity, agentOcrDefaultTableFidelity);
            expect(table.limitations, contains(agentOcrDefaultTableLimitation));
            expect(result.truncated, clipped);
          },
        );
      }
    }
  }
  group('OpenRouter UI annotation parsing', () {
    test(
      'drops invalid coordinates while preserving bounded annotations',
      () async {
        final openRouter = _MockOpenRouterService();
        when(
          () => openRouter.streamMessage(
            transferPurpose: AiTransferPurpose.ocr,
            transferOperation: any(named: 'transferOperation'),
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
          ),
        ).thenAnswer(
          (_) => Stream.fromIterable([
            const StreamingChunk(
              content: '''
```json
{
  "elements": [
    {
      "id": "hero_cta",
      "type": "button",
      "label": "Start",
      "bounds": {"x": 10, "y": 20, "width": 30, "height": 10},
      "confidence": "82%"
    },
    {
      "id": "bad",
      "type": "input",
      "label": "Email",
      "bounds": {"x": 0.9, "y": 0.9, "width": 0.4, "height": 0.2}
    },
    {"id": "truncated", "type": "text"}
  ],
  "issues": [
    {
      "id": "i1",
      "severity": "medium",
      "summary": "Text is cramped",
      "element_id": "hero_cta",
      "bounds": [0.1, 0.2, 0.3, 0.1],
      "confidence": 0.7
    }
  ],
  "limitations": ["Coordinate estimates are approximate"]
}
```
''',
            ),
          ]),
        );
        final engine = OpenRouterAgentOcrEngine(openRouter);

        final result = await engine.annotateUiScreenshot(
          modelId: 'openrouter/test',
          source: const AgentOcrSource(
            bytes: [1, 2, 3],
            mimeType: 'image/png',
            fileName: 'screen.png',
            kind: AgentOcrSourceKind.image,
          ),
          maxElements: 2,
          maxIssues: 2,
          purpose: 'find layout bugs',
        );

        expect(result.elements, hasLength(2));
        expect(result.issues, hasLength(1));
        expect(result.elements.first.bounds!.x, 0.1);
        expect(result.elements.first.confidence, 0.82);
        expect(result.elements.last.bounds, isNull);
        expect(result.issues.single.bounds, isNotNull);
        expect(result.coordinateCount, 2);
        expect(result.coordinateStatus, AgentUiCoordinateStatus.partial);
        expect(result.truncated, isTrue);
        final messages =
            verify(
                  () => openRouter.streamMessage(
                    transferPurpose: AiTransferPurpose.ocr,
                    transferOperation: any(named: 'transferOperation'),
                    modelId: 'openrouter/test',
                    messages: captureAny(named: 'messages'),
                  ),
                ).captured.single
                as List<ChatMessage>;
        expect(messages.last.images.single.mimeType, 'image/png');
        expect(messages.last.files, isEmpty);
      },
    );
  });

  group('UI screenshot annotation capabilities', () {
    late Directory tempRoot;
    late AppDatabase db;
    late AgentRunRepository runRepository;
    late AgentWorkspaceRepository workspaceRepository;
    late ProjectRepository projectRepository;
    late AgentPermissionService permissionService;
    late _FakeUiAnnotationEngine annotationEngine;
    late AgentCapabilityKernel kernel;
    late Project project;
    late AgentRun run;

    setUp(() async {
      TestWidgetsFlutterBinding.ensureInitialized();
      tempRoot = Directory.systemTemp.createTempSync(
        'agent_ui_annotation_capability_test_',
      );
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
      db = createTestDatabase();
      runRepository = AgentRunRepository(db);
      workspaceRepository = AgentWorkspaceRepository(db);
      projectRepository = ProjectRepository(
        db,
        workspaceStorage: () async => WorkspaceStoragePaths(
          Directory(p.join(tempRoot.path, 'workspace_v2')),
        ),
      );
      permissionService = AgentPermissionService(runRepository);
      annotationEngine = _FakeUiAnnotationEngine();
      kernel = AgentCapabilityKernel(
        [
          AgentWorkspaceAnnotateUiScreenshotCapability(
            workspaceRepository,
            annotationEngine,
          ),
          AgentProjectAnnotateUiScreenshotCapability(
            projectRepository,
            annotationEngine,
          ),
          AgentWriteJsonArtifactCapability(workspaceRepository),
          AgentWriteMarkdownArtifactCapability(workspaceRepository),
        ],
        runRepository: runRepository,
        permissionService: permissionService,
      );
      project = await projectRepository.createProject(name: 'Screens');
      run = await runRepository.createRun(
        query: 'annotate ui',
        title: 'agent run',
        metadata: {'attachedProjectId': project.id},
      );
    });

    tearDown(() async {
      AppDirectories.clearCache();
      AppLogger.instance.clearSessionSink();
      await db.close();
      if (tempRoot.existsSync()) {
        tempRoot.deleteSync(recursive: true);
      }
    });

    Future<void> grant(AgentPermissionCategory category) async {
      await permissionService.allowOnceForRun(
        runId: run.id,
        category: category,
      );
    }

    AgentCapabilityCall call(
      String name,
      Map<String, dynamic> arguments, {
      bool modelSupportsVision = true,
      bool zdrEnabled = false,
      bool supportsZdr = false,
      bool Function()? requestIsCurrent,
    }) {
      return AgentCapabilityCall(
        run: run,
        name: name,
        arguments: arguments,
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
        modelId: 'openrouter/test-model',
        modelSupportsVision: modelSupportsVision,
        zdrEnabled: zdrEnabled,
      );
    }

    for (final failure in ['parse', 'provider', 'parent']) {
      test('annotation real engine classifies $failure failure', () async {
        final service = _MockOpenRouterService();
        when(() => service.isFreeTier).thenReturn(false);
        if (failure == 'parent') {
          when(() => service.consentAdmission).thenReturn(
            AiTransferClientAdmission(
              service: AiTransferConsentService(
                identity: LocalDataIdentity.authenticated('synthetic'),
                store: AiTransferConsentStore(
                  AppleAiTransferConsentPersistence(),
                ),
                identityIsCurrent: () => true,
              ),
              authorityIsCurrent: () async => true,
            ),
          );
        }
        when(
          () => service.streamMessage(
            transferPurpose: AiTransferPurpose.ocr,
            transferOperation: any(named: 'transferOperation'),
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
          ),
        ).thenAnswer(
          (_) => failure == 'provider'
              ? Stream.error(
                  OpenRouterException(
                    'PRIVATE_PROVIDER',
                    code: ApiErrorCode.freeTierBusy,
                  ),
                )
              : Stream.value(
                  const StreamingChunk(content: 'INVALID_PRIVATE_JSON'),
                ),
        );
        final capability = AgentWorkspaceAnnotateUiScreenshotCapability(
          workspaceRepository,
          OpenRouterAgentOcrEngine(service),
        );
        final file = await workspaceRepository.createBinaryArtifact(
          run: run,
          fileName: 'source.png',
          bytes: [1, 2],
          mimeType: 'image/png',
        );
        final request = call('agent_workspace_annotate_ui_screenshot', {
          'file_id': file.syncId,
        });
        if (failure == 'parent') {
          // Invoke directly so the missing authority reaches the shared engine helper.
          final result = await capability.execute(request);
          expect(
            result.error,
            contains('parent transfer authority unavailable'),
          );
          expect(result.data['error_code'], 'permission_denied');
        }
        await grant(AgentPermissionCategory.ocrImageExtraction);
        await grant(AgentPermissionCategory.workspaceContentRead);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        final realKernel = AgentCapabilityKernel(
          [capability],
          runRepository: runRepository,
          permissionService: permissionService,
        );
        final result = await realKernel.execute(request);
        final expected = switch (failure) {
          'parse' => 'parse_failed',
          'provider' => 'rate_limited',
          _ => 'permission_denied',
        };
        expect(result.faultCode, expected);
        expect(logs.join('\n'), contains('reason=$expected'));
        expect(logs.join('\n'), isNot(contains('PRIVATE')));
      });
    }

    test(
      'annotates workspace screenshot without persisting private UI text',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grant(AgentPermissionCategory.ocrImageExtraction);
        await grant(AgentPermissionCategory.workspaceContentRead);
        const privateLabel = 'PRIVATE_VISIBLE_ACCOUNT_LABEL';
        const privateIssue = 'PRIVATE_UI_ISSUE_SUMMARY';
        annotationEngine.enqueue(
          const AgentUiAnnotationResult(
            elements: [
              AgentUiElementCandidate(
                id: 'primary_button',
                type: 'button',
                label: privateLabel,
                description: 'Primary action',
                bounds: AgentUiBounds(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
                confidence: 0.86,
              ),
            ],
            issues: [
              AgentUiIssueCandidate(
                id: 'issue_1',
                severity: 'high',
                summary: privateIssue,
                elementId: 'primary_button',
                recommendation: 'Increase contrast',
                bounds: AgentUiBounds(x: 0.1, y: 0.2, width: 0.3, height: 0.1),
                confidence: 0.75,
              ),
            ],
            coordinateStatus: AgentUiCoordinateStatus.available,
            truncated: false,
          ),
        );
        final source = File(p.join(tempRoot.path, 'screen.png'));
        final imageBytes = [0x89, 0x50, 0x4E, 0x47];
        await source.writeAsBytes(imageBytes);
        final file = await workspaceRepository.addFileFromPath(
          run: run,
          sourcePath: source.path,
          fileName: 'screen.png',
          kind: AgentWorkspaceFileKind.image,
          mimeType: 'image/png',
          extractText: false,
        );

        final result = await kernel.execute(
          call('agent_workspace_annotate_ui_screenshot', {
            'file_id': file.syncId,
            'max_elements': 10,
            'max_issues': 5,
            'purpose': 'layout QA',
          }, zdrEnabled: true),
        );

        expect(result.hasError, isFalse);
        expect(result.data['ui_annotation_status'], 'annotated');
        expect(result.data['element_count'], 1);
        expect(result.data['issue_count'], 1);
        expect(result.data['coordinate_count'], 2);
        expect(result.data['coordinate_status'], 'available');
        expect(result.data['source_kind'], 'image');
        final element = (result.data['elements'] as List).single as Map;
        final issue = (result.data['issues'] as List).single as Map;
        expect(element['label'], privateLabel);
        expect(issue['summary'], privateIssue);
        expect(annotationEngine.calls, hasLength(1));
        expect(annotationEngine.calls.single.source.bytes, imageBytes);
        expect(annotationEngine.calls.single.maxElements, 10);
        expect(annotationEngine.calls.single.maxIssues, 5);
        expect(annotationEngine.calls.single.zdrEnabled, isTrue);

        final files = await workspaceRepository.getFiles(run.id);
        expect(
          files.where((file) => file.kind == AgentWorkspaceFileKind.artifact),
          isEmpty,
        );
        final persisted = _encodedSteps(await runRepository.getSteps(run.id));
        expect(persisted, contains('ui_annotation_status'));
        expect(persisted, contains('element_count'));
        expect(persisted, contains('issue_count'));
        expect(persisted, contains('coordinate_status'));
        expect(persisted, contains('coordinate_count'));
        expect(persisted, contains('max_elements'));
        expect(persisted, contains('max_issues'));
        final logs = logLines.join('\n');
        for (final sensitive in [
          privateLabel,
          privateIssue,
          base64Encode(imageBytes),
          source.path,
          file.filePath,
        ]) {
          expect(persisted, isNot(contains(sensitive)));
          expect(logs, isNot(contains(sensitive)));
        }
      },
    );

    test(
      'recovers when project screenshot coordinates are unavailable',
      () async {
        await grant(AgentPermissionCategory.ocrImageExtraction);
        annotationEngine.enqueue(
          const AgentUiAnnotationResult(
            elements: [
              AgentUiElementCandidate(
                id: 'toolbar',
                type: 'navigation',
                label: 'Toolbar',
              ),
            ],
            issues: [
              AgentUiIssueCandidate(
                id: 'issue_1',
                severity: 'medium',
                summary: 'Spacing may be too tight',
              ),
            ],
            coordinateStatus: AgentUiCoordinateStatus.unavailable,
            truncated: false,
          ),
        );
        final file = await projectRepository.writeBinaryFile(
          projectId: project.id,
          fileName: 'project_screen.jpg',
          bytes: [0xFF, 0xD8, 0xFF, 0xD9],
          mimeType: 'image/jpeg',
          createdBy: 'user',
        );

        final result = await kernel.execute(
          call('agent_project_annotate_ui_screenshot', {
            'file_id': file.syncId,
          }),
        );

        expect(result.hasError, isFalse);
        expect(result.data['coordinate_count'], 0);
        expect(result.data['coordinate_status'], 'unavailable');
        expect(result.data['current_revision'], 1);
        final element = (result.data['elements'] as List).single as Map;
        expect(element.containsKey('bounds'), isFalse);
        expect(annotationEngine.calls.single.source.mimeType, 'image/jpeg');
      },
    );

    test(
      'rejects no-vision models, non-images, and oversized screenshots',
      () async {
        await grant(AgentPermissionCategory.ocrImageExtraction);
        await grant(AgentPermissionCategory.workspaceContentRead);
        final image = File(p.join(tempRoot.path, 'screen.png'));
        await image.writeAsBytes([1, 2, 3, 4]);
        final imageFile = await workspaceRepository.addFileFromPath(
          run: run,
          sourcePath: image.path,
          fileName: 'screen.png',
          kind: AgentWorkspaceFileKind.image,
          mimeType: 'image/png',
          extractText: false,
        );
        final text = File(p.join(tempRoot.path, 'notes.txt'));
        await text.writeAsString('not a screenshot');
        final textFile = await workspaceRepository.addFileFromPath(
          run: run,
          sourcePath: text.path,
          fileName: 'notes.txt',
          kind: AgentWorkspaceFileKind.document,
          mimeType: 'text/plain',
          extractText: false,
        );
        final huge = File(p.join(tempRoot.path, 'huge.png'));
        await huge.writeAsBytes(List<int>.filled(10 * 1024 * 1024 + 1, 0));
        final hugeFile = await workspaceRepository.addFileFromPath(
          run: run,
          sourcePath: huge.path,
          fileName: 'huge.png',
          kind: AgentWorkspaceFileKind.image,
          mimeType: 'image/png',
          extractText: false,
        );

        final projectUnsupported = await projectRepository.writeBinaryFile(
          projectId: project.id,
          fileName: 'unsupported.txt',
          bytes: [1],
          mimeType: 'text/plain',
          createdBy: 'user',
        );
        for (final (executor, name, fileId)
            in <(AgentCapabilityExecutor, String, String)>[
              (
                AgentWorkspaceAnnotateUiScreenshotCapability(
                  workspaceRepository,
                  annotationEngine,
                ),
                'agent_workspace_annotate_ui_screenshot',
                textFile.syncId!,
              ),
              (
                AgentProjectAnnotateUiScreenshotCapability(
                  projectRepository,
                  annotationEngine,
                ),
                'agent_project_annotate_ui_screenshot',
                projectUnsupported.syncId!,
              ),
            ]) {
          final result = await executor.execute(
            call(name, {'file_id': fileId}),
          );
          expect(result.data['error_code'], 'unsupported_format');
          expect(
            AgentFaultClassifier.capability(result, name)!.code,
            'unsupported_format',
          );
        }

        final noVision = await kernel.execute(
          call('agent_workspace_annotate_ui_screenshot', {
            'file_id': imageFile.syncId,
          }, modelSupportsVision: false),
        );
        final unsupported = await kernel.execute(
          call('agent_workspace_annotate_ui_screenshot', {
            'file_id': textFile.syncId,
          }),
        );
        final oversized = await kernel.execute(
          call('agent_workspace_annotate_ui_screenshot', {
            'file_id': hugeFile.syncId,
          }),
        );

        expect(noVision.hasError, isTrue);
        expect(noVision.error, contains('does not support UI screenshot'));
        expect(unsupported.faultCode, 'unsupported_format');
        expect(unsupported.hasError, isTrue);
        expect(unsupported.error, contains('not a supported UI screenshot'));
        expect(oversized.hasError, isTrue);
        expect(oversized.error, contains('too large for UI annotation'));
        expect(annotationEngine.calls, isEmpty);
      },
    );

    test('tool schemas and permissions expose annotation inputs and gates', () {
      final definitions = {
        for (final definition in kernel.definitions)
          definition.name: definition,
      };
      final workspace = definitions['agent_workspace_annotate_ui_screenshot']!;
      final project = definitions['agent_project_annotate_ui_screenshot']!;

      expect(workspace.requiredPermissionCategories, [
        AgentPermissionCategory.ocrImageExtraction,
        AgentPermissionCategory.workspaceContentRead,
      ]);
      expect(project.requiredPermissionCategories, [
        AgentPermissionCategory.ocrImageExtraction,
        AgentPermissionCategory.projectVaultRead,
      ]);
      final workspaceProperties = (workspace.parameters['properties'] as Map)
          .keys
          .toSet();
      expect(workspaceProperties, contains('file_id'));
      expect(workspaceProperties, contains('file_name'));
      expect(workspaceProperties, contains('max_elements'));
      expect(workspaceProperties, contains('max_issues'));
      expect(
        ((workspace.parameters['properties'] as Map)['max_elements'] as Map),
        containsPair('maximum', 100),
      );
      expect(
        ((workspace.parameters['properties'] as Map)['max_issues'] as Map),
        containsPair('maximum', 50),
      );
      final toolNames = kernel.toolDefinitions
          .map((tool) => tool['function']?['name'])
          .toSet();
      expect(toolNames, contains('agent_workspace_annotate_ui_screenshot'));
      expect(toolNames, contains('agent_project_annotate_ui_screenshot'));
    });

    test(
      'explicit JSON and Markdown writers persist annotation artifacts',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grant(AgentPermissionCategory.ocrImageExtraction);
        await grant(AgentPermissionCategory.workspaceContentRead);
        await grant(AgentPermissionCategory.workspaceArtifactWrite);
        const privateLabel = 'PRIVATE_ARTIFACT_UI_LABEL';
        const privateIssue = 'PRIVATE_ARTIFACT_UI_ISSUE';
        annotationEngine.enqueue(
          const AgentUiAnnotationResult(
            elements: [
              AgentUiElementCandidate(id: 'button_1', label: privateLabel),
            ],
            issues: [
              AgentUiIssueCandidate(id: 'issue_1', summary: privateIssue),
            ],
            coordinateStatus: AgentUiCoordinateStatus.unavailable,
            truncated: false,
          ),
        );
        final source = File(p.join(tempRoot.path, 'artifact_screen.png'));
        await source.writeAsBytes([1, 2, 3, 4]);
        final file = await workspaceRepository.addFileFromPath(
          run: run,
          sourcePath: source.path,
          fileName: 'artifact_screen.png',
          kind: AgentWorkspaceFileKind.image,
          mimeType: 'image/png',
          extractText: false,
        );

        final annotated = await kernel.execute(
          call('agent_workspace_annotate_ui_screenshot', {
            'file_id': file.syncId,
          }),
        );
        expect(annotated.hasError, isFalse);
        expect(
          (await workspaceRepository.getFiles(
            run.id,
          )).where((file) => file.kind == AgentWorkspaceFileKind.artifact),
          isEmpty,
        );

        final jsonArtifact = await kernel.execute(
          call('agent_workspace_write_json_artifact', {
            'file_name': 'ui_annotation',
            'content': jsonEncode({
              'elements': annotated.data['elements'],
              'issues': annotated.data['issues'],
            }),
          }),
        );
        final markdownArtifact = await kernel.execute(
          call('agent_workspace_write_markdown_artifact', {
            'file_name': 'ui_annotation',
            'content': '# UI annotation\n\n- $privateLabel\n- $privateIssue',
          }),
        );

        expect(jsonArtifact.hasError, isFalse);
        expect(jsonArtifact.data['file_name'], 'ui_annotation.json');
        expect(markdownArtifact.hasError, isFalse);
        expect(markdownArtifact.data['file_name'], 'ui_annotation.md');
        final artifacts = (await workspaceRepository.getFiles(run.id))
            .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
            .toList();
        expect(artifacts, hasLength(2));
        final artifactText = (await Future.wait(
          artifacts.map((artifact) async {
            final bytes = await workspaceRepository.readStoredFileBytes(
              runId: run.id,
              fileId: artifact.id,
            );
            return utf8.decode(bytes ?? const <int>[]);
          }),
        )).join('\n');
        expect(artifactText, contains(privateLabel));
        expect(artifactText, contains(privateIssue));

        final persisted = _encodedSteps(await runRepository.getSteps(run.id));
        final logs = logLines.join('\n');
        for (final sensitive in const [privateLabel, privateIssue]) {
          expect(persisted, isNot(contains(sensitive)));
          expect(logs, isNot(contains(sensitive)));
        }
      },
    );
  });
}

String _encodedSteps(List<AgentRunStep> steps) {
  return steps
      .map((step) => '${step.inputJson ?? ''}${step.outputJson ?? ''}')
      .join('\n');
}

class _FakeUiAnnotationEngine implements AgentUiAnnotationEngine {
  final _results = Queue<AgentUiAnnotationResult>();
  final calls = <_UiAnnotationCall>[];

  void enqueue(AgentUiAnnotationResult result) => _results.add(result);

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
    calls.add(
      _UiAnnotationCall(
        modelId: modelId,
        source: source,
        maxElements: maxElements,
        maxIssues: maxIssues,
        purpose: purpose,
        zdrEnabled: zdrEnabled,
      ),
    );
    if (_results.isEmpty) {
      return const AgentUiAnnotationResult(
        elements: [],
        issues: [],
        coordinateStatus: AgentUiCoordinateStatus.unavailable,
        truncated: false,
      );
    }
    return _results.removeFirst();
  }
}

class _UiAnnotationCall {
  const _UiAnnotationCall({
    required this.modelId,
    required this.source,
    required this.maxElements,
    required this.maxIssues,
    required this.purpose,
    required this.zdrEnabled,
  });

  final String modelId;
  final AgentOcrSource source;
  final int maxElements;
  final int maxIssues;
  final bool zdrEnabled;
  final String? purpose;
}
