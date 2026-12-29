// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/agent/trace/agent_fault_classifier.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/api/openrouter_service.dart';
import 'package:unboundchat/services/api/streaming_chunk.dart';
import 'package:unboundchat/core/privacy/ai_transfer_operation.dart';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:drift/drift.dart' show Value;
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/agent/domain/agent_private_context.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/features/workspace/domain/workspace_file_store.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_capabilities.dart';
import 'package:unboundchat/services/agent/ocr/agent_ocr_engine.dart';

import '../../../helpers/test_database.dart';
import '../../../helpers/mock_services.dart' show MockOpenRouterService;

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
  setUpAll(() => registerFallbackValue(<ChatMessage>[]));

  late Directory tempRoot;
  late AppDatabase db;
  late AgentRunRepository runRepository;
  late AgentWorkspaceRepository workspaceRepository;
  late ProjectRepository projectRepository;
  late AgentPermissionService permissionService;
  late _FakeOcrEngine ocrEngine;
  late AgentCapabilityKernel kernel;
  late Project project;
  late AgentRun run;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_ocr_capability_test_',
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
    ocrEngine = _FakeOcrEngine();
    kernel = AgentCapabilityKernel(
      [
        AgentWorkspaceExtractOcrCapability(workspaceRepository, ocrEngine),
        AgentProjectExtractOcrCapability(projectRepository, ocrEngine),
        AgentWriteCsvArtifactCapability(workspaceRepository),
        AgentWriteJsonArtifactCapability(workspaceRepository),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    project = await projectRepository.createProject(name: 'OCR');
    run = await runRepository.createRun(
      query: 'ocr',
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
    await permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  AgentCapabilityCall call(
    String name,
    Map<String, dynamic> arguments, {
    bool modelSupportsVision = true,
    bool modelSupportsFiles = false,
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
      modelSupportsFiles: modelSupportsFiles,
      zdrEnabled: zdrEnabled,
    );
  }

  for (final providerFailure in [false, true]) {
    test(
      'OCR real engine classifies ${providerFailure ? 'escaped provider' : 'invalid model JSON'}',
      () async {
        final service = MockOpenRouterService();
        when(() => service.isFreeTier).thenReturn(false);
        when(
          () => service.streamMessage(
            transferPurpose: AiTransferPurpose.ocr,
            transferOperation: any(named: 'transferOperation'),
            modelId: any(named: 'modelId'),
            messages: any(named: 'messages'),
          ),
        ).thenAnswer(
          (_) => providerFailure
              ? Stream.error(
                  OpenRouterException(
                    'PRIVATE_PROVIDER',
                    code: ApiErrorCode.contextLength,
                  ),
                )
              : Stream.value(
                  const StreamingChunk(content: 'INVALID_PRIVATE_JSON'),
                ),
        );
        final engine = OpenRouterAgentOcrEngine(service);
        final realKernel = AgentCapabilityKernel(
          [AgentWorkspaceExtractOcrCapability(workspaceRepository, engine)],
          runRepository: runRepository,
          permissionService: permissionService,
        );
        await grant(AgentPermissionCategory.ocrImageExtraction);
        await grant(AgentPermissionCategory.workspaceContentRead);
        final file = await workspaceRepository.createBinaryArtifact(
          run: run,
          fileName: 'source.png',
          bytes: [1, 2],
          mimeType: 'image/png',
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        final result = await realKernel.execute(
          call('agent_workspace_extract_ocr', {'file_id': file.syncId}),
        );
        expect(
          AgentFaultClassifier.capability(
            result,
            'agent_workspace_extract_ocr',
          )!.producerCode,
          providerFailure ? 'provider_context_length_exceeded' : 'parse_failed',
        );
        expect(
          logs.where(
            (line) => line.contains('event=agent.capability_execution.failed'),
          ),
          hasLength(1),
        );
        final expected = providerFailure
            ? 'model_context_overflow'
            : 'parse_failed';
        expect(result.faultCode, expected);
        expect(
          logs.join('\n'),
          contains('event=agent.capability_execution.failed'),
        );
        expect(logs.join('\n'), contains('reason=$expected'));
        expect(logs.join('\n'), isNot(contains('PRIVATE')));
      },
    );
  }

  test(
    'OCR preparation rejects unsupported and declared oversized sources before I/O',
    () async {
      final capability = AgentWorkspaceExtractOcrCapability(
        workspaceRepository,
        ocrEngine,
      );
      for (final unsupported in [true, false]) {
        final file = await workspaceRepository.createBinaryArtifact(
          run: run,
          fileName: unsupported ? 'source.txt' : 'source.png',
          bytes: [1],
          mimeType: unsupported ? 'text/plain' : 'image/png',
        );
        if (!unsupported) {
          await (db.update(
            db.agentWorkspaceFiles,
          )..where((t) => t.id.equals(file.id))).write(
            const AgentWorkspaceFilesCompanion(fileSize: Value(10485761)),
          );
        }
        // Any attempt to open the rejected source fails, proving zero source reads.
        await File(file.filePath).delete();
        expect(
          await capability.prepareEgress(
            call('agent_workspace_extract_ocr', {'file_id': file.syncId}),
          ),
          isNull,
        );
      }
      expect(ocrEngine.calls, isEmpty);
    },
  );

  test(
    'OCR preparation bounds actual bytes despite stale declared size',
    () async {
      final file = await workspaceRepository.createBinaryArtifact(
        run: run,
        fileName: 'grown.png',
        bytes: [1],
        mimeType: 'image/png',
      );
      final descriptor = await File(file.filePath).open(mode: FileMode.append);
      await descriptor.truncate(10485761);
      await descriptor.close();
      final capability = AgentWorkspaceExtractOcrCapability(
        workspaceRepository,
        ocrEngine,
      );
      expect(
        await capability.prepareEgress(
          call('agent_workspace_extract_ocr', {'file_id': file.syncId}),
        ),
        isNull,
      );
      await grant(AgentPermissionCategory.workspaceContentRead);
      await grant(AgentPermissionCategory.ocrImageExtraction);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await kernel.execute(
        call('agent_workspace_extract_ocr', {'file_id': file.syncId}),
      );
      expect(result.hasError, isTrue);
      expect(result.error, contains('too large'));
      expect(ocrEngine.calls, isEmpty);
      expect(
        logs.join('\n'),
        contains('event=agent.capability_execution.failed'),
      );
    },
  );

  test(
    'OCR approval bytes remain immutable after the source changes',
    () async {
      final file = await workspaceRepository.createBinaryArtifact(
        run: run,
        fileName: 'small.png',
        bytes: [1, 2],
        mimeType: 'image/png',
      );
      final prepared =
          await AgentWorkspaceExtractOcrCapability(
            workspaceRepository,
            ocrEngine,
          ).prepareEgress(
            call('agent_workspace_extract_ocr', {'file_id': file.syncId}),
          );
      await File(file.filePath).writeAsBytes([3, 4]);
      expect(prepared!.$2, [1, 2]);
      expect(() => prepared.$2[0] = 9, throwsUnsupportedError);
    },
  );

  for (final annotation in [false, true]) {
    test(
      'project ${annotation ? 'annotation' : 'OCR'} preparation bounds actual bytes',
      () async {
        final file = await projectRepository.writeBinaryFile(
          projectId: project.id,
          fileName: 'grown.png',
          bytes: [1],
          mimeType: 'image/png',
          createdBy: 'user',
        );
        final path = await projectRepository.validatedProjectFilePath(
          file.filePath,
        );
        final descriptor = await File(path).open(mode: FileMode.append);
        await descriptor.truncate(10 * 1024 * 1024 + 1);
        await descriptor.close();
        final AgentOcrEgressPreparation capability = annotation
            ? AgentProjectAnnotateUiScreenshotCapability(
                projectRepository,
                null,
              )
            : AgentProjectExtractOcrCapability(projectRepository, ocrEngine);
        final name = annotation
            ? 'agent_project_annotate_ui_screenshot'
            : 'agent_project_extract_ocr';
        final request = call(name, {'file_id': file.syncId});
        await expectLater(
          capability.prepareEgress(request),
          throwsA(
            isA<WorkspaceException>().having(
              (error) => error.errorCode,
              'errorCode',
              AppErrorCode.workspaceTooLarge,
            ),
          ),
        );
        expect(ocrEngine.calls, isEmpty);
      },
    );
  }

  test('private OCR file name resolves bytes before approval', () async {
    await grant(AgentPermissionCategory.ocrImageExtraction);
    await grant(AgentPermissionCategory.workspaceContentRead);
    final source = File(p.join(tempRoot.path, 'private.png'));
    await source.writeAsBytes([1, 2, 3, 4]);
    await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'private.png',
      kind: AgentWorkspaceFileKind.image,
      mimeType: 'image/png',
      extractText: false,
    );
    await runRepository.recordPrivateContextTaint(
      id: run.id,
      sources: {AgentPrivateContextSource.history},
      sinceStepIndex: 0,
    );
    final request = call('agent_workspace_extract_ocr', {
      'file_name': 'private.png',
    });
    final waiting = await kernel.execute(request);
    expect(waiting.hasError, isTrue);
    expect(ocrEngine.calls, isEmpty);
    final pending = AgentPermissionState.fromRunMetadata(
      runRepository.decodeMetadata(
        (await runRepository.getRun(run.id)).metadata,
      ),
    ).pendingRequests.single;
    expect(pending.scope, matches(RegExp(r'^[0-9a-f]{64}$')));
    await permissionService.allowOnceForRun(
      runId: run.id,
      category: pending.category,
      scope: pending.scope,
    );
    ocrEngine.enqueue(
      const AgentOcrResult(
        text: 'text',
        tables: [],
        totalTextChars: 4,
        truncated: false,
      ),
    );
    final result = await kernel.execute(request);
    expect(result.hasError, isFalse);
    expect(ocrEngine.calls.single.source.bytes, [1, 2, 3, 4]);
  });

  test(
    'extracts OCR tables and charts from workspace image without persistence leaks',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grant(AgentPermissionCategory.ocrImageExtraction);
      await grant(AgentPermissionCategory.workspaceContentRead);
      const privateText = 'PRIVATE_OCR_TEXT_SHOULD_STAY_IN_MEMORY';
      const privateCell = 'PRIVATE_TABLE_CELL_SHOULD_NOT_PERSIST';
      const privateChartTitle = 'PRIVATE_CHART_TITLE_SHOULD_NOT_PERSIST';
      const privateChartSeries = 'PRIVATE_SERIES_SHOULD_NOT_PERSIST';
      const privateChartPoint = 'PRIVATE_POINT_SHOULD_NOT_PERSIST';
      ocrEngine.enqueue(
        const AgentOcrResult(
          text: privateText,
          tables: [
            AgentOcrTableCandidate(
              headers: ['Private header'],
              rows: [
                [privateCell],
              ],
              confidence: 0.82,
            ),
          ],
          charts: [
            AgentOcrChartCandidate(
              title: privateChartTitle,
              chartType: 'line',
              xAxis: 'Private month',
              yAxis: 'Private revenue',
              series: [privateChartSeries],
              approxValues: [
                {
                  'x': privateChartPoint,
                  'series': privateChartSeries,
                  'value': 42,
                },
              ],
              confidence: 0.61,
            ),
          ],
          totalTextChars: privateText.length,
          truncated: false,
        ),
      );
      final source = File(p.join(tempRoot.path, 'receipt.jpg'));
      final imageBytes = [0xFF, 0xD8, 0xFF, 0xD9];
      await source.writeAsBytes(imageBytes);
      final file = await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'receipt.jpg',
        kind: AgentWorkspaceFileKind.image,
        mimeType: 'image/jpeg',
        extractText: false,
      );

      final result = await kernel.execute(
        call('agent_workspace_extract_ocr', {
          'file_id': file.syncId,
          'max_text_chars': 1000,
          'max_tables': 2,
          'max_table_rows': 10,
          'max_charts': 3,
          'max_chart_series': 4,
          'max_chart_points': 5,
          'purpose': 'receipt totals',
        }, zdrEnabled: true),
      );

      expect(result.hasError, isFalse);
      expect(result.data['text'], privateText);
      expect(result.data['returned_chars'], privateText.length);
      expect(result.data['table_count'], 1);
      expect(result.data['chart_count'], 1);
      expect(result.data['csv_preview_count'], 1);
      expect(ocrEngine.calls.single.zdrEnabled, isTrue);
      expect(result.data['source_kind'], 'image');
      final table = (result.data['tables'] as List).single as Map;
      expect(table['confidence'], 0.82);
      expect(table['fidelity'], agentOcrDefaultTableFidelity);
      expect(table['limitations'], contains(agentOcrDefaultTableLimitation));
      expect(table['csv_preview'], contains(privateCell));
      final chart = (result.data['charts'] as List).single as Map;
      expect(chart['title'], privateChartTitle);
      expect(chart['chart_type'], 'line');
      expect(chart['series'], contains(privateChartSeries));
      expect(chart['approx_values'].toString(), contains(privateChartPoint));
      expect(chart['confidence'], 0.61);
      expect(chart['fidelity'], agentOcrDefaultChartFidelity);
      expect(chart['limitations'], contains(agentOcrDefaultChartLimitation));
      expect(ocrEngine.calls, hasLength(1));
      expect(ocrEngine.calls.single.source.mimeType, 'image/jpeg');
      expect(ocrEngine.calls.single.source.bytes, imageBytes);
      expect(ocrEngine.calls.single.maxTextChars, 1000);
      expect(ocrEngine.calls.single.maxCharts, 3);
      expect(ocrEngine.calls.single.maxChartSeries, 4);
      expect(ocrEngine.calls.single.maxChartPoints, 5);

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, contains('ocr_status'));
      expect(persisted, contains('table_count'));
      expect(persisted, contains('chart_count'));
      expect(persisted, contains('csv_preview_count'));
      for (final sensitive in [
        privateText,
        privateCell,
        privateChartTitle,
        privateChartSeries,
        privateChartPoint,
        base64Encode(imageBytes),
        source.path,
        file.filePath,
      ]) {
        expect(persisted, isNot(contains(sensitive)));
      }
      final logs = logLines.join('\n');
      expect(logs, contains('agent_workspace_extract_ocr'));
      for (final sensitive in const [
        privateText,
        privateCell,
        privateChartTitle,
        privateChartSeries,
        privateChartPoint,
      ]) {
        expect(logs, isNot(contains(sensitive)));
      }
      final files = await workspaceRepository.getFiles(run.id);
      expect(
        files.where((file) => file.kind == AgentWorkspaceFileKind.artifact),
        isEmpty,
      );
    },
  );

  test(
    'explicit CSV and JSON writers persist OCR previews without audit leaks',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grant(AgentPermissionCategory.ocrImageExtraction);
      await grant(AgentPermissionCategory.workspaceContentRead);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      const privateCell = 'PRIVATE_EXPLICIT_ARTIFACT_CELL';
      const privateChartLabel = 'PRIVATE_EXPLICIT_CHART_LABEL';
      ocrEngine.enqueue(
        const AgentOcrResult(
          text: 'summary',
          tables: [
            AgentOcrTableCandidate(
              headers: ['Name', 'Amount'],
              rows: [
                [privateCell, '12.5'],
              ],
            ),
          ],
          charts: [
            AgentOcrChartCandidate(
              chartType: 'bar',
              series: ['Amount'],
              approxValues: [
                {'x': privateChartLabel, 'value': 12.5},
              ],
            ),
          ],
          totalTextChars: 7,
          truncated: false,
        ),
      );
      final source = File(p.join(tempRoot.path, 'table.png'));
      await source.writeAsBytes([1, 2, 3, 4]);
      final file = await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'table.png',
        kind: AgentWorkspaceFileKind.image,
        mimeType: 'image/png',
        extractText: false,
      );

      final extracted = await kernel.execute(
        call('agent_workspace_extract_ocr', {'file_id': file.syncId}),
      );

      expect(extracted.hasError, isFalse);
      expect(
        (await workspaceRepository.getFiles(
          run.id,
        )).where((file) => file.kind == AgentWorkspaceFileKind.artifact),
        isEmpty,
      );
      final table = (extracted.data['tables'] as List).single as Map;
      final csvPreview = table['csv_preview'] as String;
      final jsonPreview = jsonEncode({
        'tables': extracted.data['tables'],
        'charts': extracted.data['charts'],
      });

      final csvArtifact = await kernel.execute(
        call('agent_workspace_write_csv_artifact', {
          'file_name': 'ocr_table',
          'content': csvPreview,
        }),
      );
      final jsonArtifact = await kernel.execute(
        call('agent_workspace_write_json_artifact', {
          'file_name': 'ocr_summary',
          'content': jsonPreview,
        }),
      );

      expect(csvArtifact.hasError, isFalse);
      expect(csvArtifact.data['file_name'], 'ocr_table.csv');
      expect(jsonArtifact.hasError, isFalse);
      expect(jsonArtifact.data['file_name'], 'ocr_summary.json');
      final artifacts = (await workspaceRepository.getFiles(
        run.id,
      )).where((file) => file.kind == AgentWorkspaceFileKind.artifact).toList();
      expect(artifacts, hasLength(2));
      final artifactBytes = <int>[
        for (final artifact in artifacts)
          ...(await workspaceRepository.readStoredFileBytes(
                runId: run.id,
                fileId: artifact.id,
              ) ??
              const <int>[]),
      ];
      final artifactText = utf8.decode(artifactBytes);
      expect(artifactText, contains(privateCell));
      expect(artifactText, contains(privateChartLabel));

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      final logs = logLines.join('\n');
      for (final sensitive in const [privateCell, privateChartLabel]) {
        expect(persisted, isNot(contains(sensitive)));
        expect(logs, isNot(contains(sensitive)));
      }
    },
  );

  test('extracts OCR from project PDF when model supports files', () async {
    await grant(AgentPermissionCategory.ocrImageExtraction);
    ocrEngine.enqueue(
      const AgentOcrResult(
        text: 'PROJECT_PDF_OCR_TEXT',
        tables: [],
        totalTextChars: 20,
        truncated: false,
      ),
    );
    final file = await projectRepository.writeBinaryFile(
      projectId: project.id,
      fileName: 'scan.pdf',
      bytes: utf8.encode('%PDF-1.4\nscanned private pdf\n%%EOF'),
      mimeType: 'application/pdf',
      createdBy: 'user',
    );

    final result = await kernel.execute(
      call('agent_project_extract_ocr', {
        'file_id': file.syncId,
      }, modelSupportsFiles: true),
    );

    expect(result.hasError, isFalse);
    expect(result.data['source_kind'], 'pdf');
    expect(result.data['mime_type'], 'application/pdf');
    expect(result.data['current_revision'], 1);
    expect(result.data['text'], 'PROJECT_PDF_OCR_TEXT');
    expect(ocrEngine.calls.single.source.kind, AgentOcrSourceKind.pdf);
  });

  test('rejects image OCR when selected model lacks vision', () async {
    await grant(AgentPermissionCategory.ocrImageExtraction);
    await grant(AgentPermissionCategory.workspaceContentRead);
    final source = File(p.join(tempRoot.path, 'photo.png'));
    await source.writeAsBytes([1, 2, 3, 4]);
    final file = await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'photo.png',
      kind: AgentWorkspaceFileKind.image,
      mimeType: 'image/png',
      extractText: false,
    );

    final result = await kernel.execute(
      call('agent_workspace_extract_ocr', {
        'file_id': file.syncId,
      }, modelSupportsVision: false),
    );

    expect(result.hasError, isTrue);
    expect(result.error, contains('does not support image OCR'));
    expect(ocrEngine.calls, isEmpty);
  });

  test(
    'PDF OCR accepts a non-vision model without native file support',
    () async {
      await grant(AgentPermissionCategory.ocrImageExtraction);
      final file = await projectRepository.writeBinaryFile(
        projectId: project.id,
        fileName: 'form.pdf',
        bytes: utf8.encode('%PDF-1.4\nprivate form\n%%EOF'),
        mimeType: 'application/pdf',
        createdBy: 'user',
      );
      ocrEngine.enqueue(
        const AgentOcrResult(
          text: 'Alpha Beta Gamma',
          tables: [],
          totalTextChars: 16,
          truncated: false,
        ),
      );
      final result = await kernel.execute(
        call(
          'agent_project_extract_ocr',
          {'file_id': file.syncId},
          modelSupportsVision: false,
          modelSupportsFiles: false,
        ),
      );
      expect(result.hasError, isFalse, reason: result.error);
      expect(result.data['text'], 'Alpha Beta Gamma');
      expect(ocrEngine.calls.single.source.kind, AgentOcrSourceKind.pdf);
    },
  );

  test('rejects unsupported OCR source types and oversized files', () async {
    await grant(AgentPermissionCategory.ocrImageExtraction);
    await grant(AgentPermissionCategory.workspaceContentRead);
    final notes = File(p.join(tempRoot.path, 'notes.txt'));
    await notes.writeAsString('not an OCR source');
    final textFile = await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: notes.path,
      fileName: 'notes.txt',
      kind: AgentWorkspaceFileKind.document,
      mimeType: 'text/plain',
      extractText: false,
    );
    final tiff = File(p.join(tempRoot.path, 'scan.tiff'));
    await tiff.writeAsBytes([1, 2, 3, 4]);
    final tiffFile = await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: tiff.path,
      fileName: 'scan.tiff',
      kind: AgentWorkspaceFileKind.image,
      mimeType: 'image/tiff',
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
            AgentWorkspaceExtractOcrCapability(workspaceRepository, ocrEngine),
            'agent_workspace_extract_ocr',
            textFile.syncId!,
          ),
          (
            AgentProjectExtractOcrCapability(projectRepository, ocrEngine),
            'agent_project_extract_ocr',
            projectUnsupported.syncId!,
          ),
        ]) {
      final result = await executor.execute(call(name, {'file_id': fileId}));
      expect(result.data['error_code'], 'unsupported_format');
      expect(
        AgentFaultClassifier.capability(result, name)!.code,
        'unsupported_format',
      );
    }

    final unsupported = await kernel.execute(
      call('agent_workspace_extract_ocr', {'file_id': textFile.syncId}),
    );
    final unsupportedMime = await kernel.execute(
      call('agent_workspace_extract_ocr', {'file_id': tiffFile.syncId}),
    );
    final oversized = await kernel.execute(
      call('agent_workspace_extract_ocr', {'file_id': hugeFile.syncId}),
    );

    expect(unsupported.faultCode, 'unsupported_format');
    expect(unsupportedMime.faultCode, 'unsupported_format');
    expect(unsupported.hasError, isTrue);
    expect(unsupported.error, contains('not a supported OCR image or PDF'));
    expect(unsupportedMime.hasError, isTrue);
    expect(unsupportedMime.error, contains('not a supported OCR image or PDF'));
    expect(oversized.hasError, isTrue);
    expect(oversized.error, contains('too large for OCR'));
    expect(ocrEngine.calls, isEmpty);
  });

  test('tool schemas and permissions expose OCR inputs and gates', () {
    final definitions = {
      for (final definition in kernel.definitions) definition.name: definition,
    };
    final workspace = definitions['agent_workspace_extract_ocr']!;
    final project = definitions['agent_project_extract_ocr']!;

    expect(workspace.requiredPermissionCategories, [
      AgentPermissionCategory.ocrImageExtraction,
      AgentPermissionCategory.workspaceContentRead,
    ]);
    expect(project.requiredPermissionCategories, [
      AgentPermissionCategory.ocrImageExtraction,
      AgentPermissionCategory.projectVaultRead,
    ]);

    final workspaceProperties = (workspace.parameters['properties'] as Map).keys
        .toSet();
    expect(workspaceProperties, contains('file_id'));
    expect(workspaceProperties, contains('file_name'));
    expect(workspaceProperties, contains('max_text_chars'));
    expect(workspaceProperties, contains('max_tables'));
    expect(workspaceProperties, contains('max_table_rows'));
    expect(workspaceProperties, contains('max_charts'));
    expect(workspaceProperties, contains('max_chart_series'));
    expect(workspaceProperties, contains('max_chart_points'));
    expect(
      ((workspace.parameters['properties'] as Map)['max_text_chars'] as Map),
      containsPair('maximum', 50000),
    );
    expect(
      ((workspace.parameters['properties'] as Map)['max_chart_points'] as Map),
      containsPair('maximum', 200),
    );
    final toolNames = kernel.toolDefinitions
        .map((tool) => tool['function']?['name'])
        .toSet();
    expect(toolNames, contains('agent_workspace_extract_ocr'));
    expect(toolNames, contains('agent_project_extract_ocr'));
  });
}

String _encodedSteps(List<AgentRunStep> steps) {
  return steps
      .map((step) => '${step.inputJson ?? ''}${step.outputJson ?? ''}')
      .join('\n');
}

class _FakeOcrEngine implements AgentOcrEngine {
  final _results = Queue<AgentOcrResult>();
  final calls = <_OcrCall>[];

  void enqueue(AgentOcrResult result) => _results.add(result);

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
    calls.add(
      _OcrCall(
        modelId: modelId,
        source: source,
        maxTextChars: maxTextChars,
        maxTables: maxTables,
        maxTableRows: maxTableRows,
        maxCharts: maxCharts,
        maxChartSeries: maxChartSeries,
        maxChartPoints: maxChartPoints,
        zdrEnabled: zdrEnabled,
        purpose: purpose,
      ),
    );
    if (_results.isEmpty) {
      return const AgentOcrResult(
        text: '',
        tables: [],
        charts: [],
        totalTextChars: 0,
        truncated: false,
      );
    }
    return _results.removeFirst();
  }
}

class _OcrCall {
  const _OcrCall({
    required this.modelId,
    required this.source,
    required this.maxTextChars,
    required this.maxTables,
    required this.maxTableRows,
    required this.maxCharts,
    required this.maxChartSeries,
    required this.maxChartPoints,
    required this.zdrEnabled,
    required this.purpose,
  });

  final String modelId;
  final AgentOcrSource source;
  final int maxTextChars;
  final int maxTables;
  final int maxTableRows;
  final int maxCharts;
  final int maxChartSeries;
  final int maxChartPoints;
  final bool zdrEnabled;
  final String? purpose;
}
