// SPDX-License-Identifier: MIT
import 'package:unboundchat/core/privacy/ai_transfer_operation.dart';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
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
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_database.dart';

void main() {
  group('OCR agent workflow scenarios', () {
    late _OcrWorkflowScenarioContext context;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      context = _OcrWorkflowScenarioContext.create();
    });

    tearDown(() async {
      await context.dispose();
    });

    test(
      'extracts receipt OCR from a synthetic workspace image safely',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await context.createRun(title: 'Receipt OCR scenario');
        await context.grant(run, AgentPermissionCategory.ocrImageExtraction);
        await context.grant(run, AgentPermissionCategory.workspaceContentRead);
        context.ocrEngine.enqueue(
          const AgentOcrResult(
            text: _privateReceiptText,
            tables: [
              AgentOcrTableCandidate(
                title: 'Synthetic receipt totals',
                headers: ['Line', 'Amount'],
                rows: [
                  [_privateReceiptLine, '12.34'],
                  ['Synthetic total', '12.34'],
                ],
                confidence: 0.88,
              ),
            ],
            totalTextChars: _privateReceiptText.length,
            truncated: false,
          ),
        );
        final receiptBytes = _syntheticPngBytes();
        final file = await context.workspaceRepository.addFileFromBytes(
          run: run,
          fileName: 'synthetic_receipt.png',
          bytes: receiptBytes,
          mimeType: 'image/png',
          extractText: false,
        );

        final result = await context
            .execute(run, 'agent_workspace_extract_ocr', const {
              'file_name': 'synthetic_receipt.png',
              'max_text_chars': 500,
              'max_tables': 1,
              'max_table_rows': 3,
              'max_charts': 0,
              'purpose': 'synthetic receipt totals',
            });

        expect(result.hasError, isFalse);
        expect(result.data['ocr_status'], 'extracted');
        expect(result.data['source_kind'], 'image');
        expect(result.data['table_count'], 1);
        expect(result.data['csv_preview_count'], 1);
        expect(result.data['chart_count'], 0);
        expect(result.data['text'], _privateReceiptText);
        final table = (result.data['tables'] as List).single as Map;
        expect(table['fidelity'], agentOcrDefaultTableFidelity);
        expect(table['limitations'], contains(agentOcrDefaultTableLimitation));
        expect(table['csv_preview'], contains(_privateReceiptLine));
        expect(context.ocrEngine.calls, hasLength(1));
        expect(
          context.ocrEngine.calls.single.source.kind,
          AgentOcrSourceKind.image,
        );
        expect(context.ocrEngine.calls.single.source.mimeType, 'image/png');
        expect(context.ocrEngine.calls.single.source.bytes, receiptBytes);
        expect(context.ocrEngine.calls.single.maxTextChars, 500);
        expect(context.ocrEngine.calls.single.maxTables, 1);
        expect(context.ocrEngine.calls.single.maxTableRows, 3);
        expect(context.ocrEngine.calls.single.maxCharts, 0);
        expect(await context.artifactFiles(run), isEmpty);

        await context.expectAuditMetadataAndLogsExclude(run, logs, [
          _privateReceiptText,
          _privateReceiptLine,
          base64Encode(receiptBytes),
          context.tempRoot.path,
          file.filePath,
        ]);
      },
    );

    test(
      'extracts project form fields and saves only via explicit JSON artifact',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final project = await context.projectRepository.createProject(
          name: 'Synthetic OCR',
        );
        final run = await context.createRun(
          title: 'Form OCR scenario',
          project: project,
        );
        await context.grant(run, AgentPermissionCategory.ocrImageExtraction);
        await context.grant(
          run,
          AgentPermissionCategory.workspaceArtifactWrite,
        );
        context.ocrEngine.enqueue(
          const AgentOcrResult(
            text: _privateFormText,
            tables: [
              AgentOcrTableCandidate(
                title: 'Synthetic form fields',
                headers: ['Field', 'Value'],
                rows: [
                  [_privateFormField, _privateFormValue],
                  ['Checkbox A', 'selected'],
                ],
                confidence: 0.79,
              ),
            ],
            totalTextChars: _privateFormText.length,
            truncated: false,
          ),
        );
        final pdfBytes = _syntheticPdfBytes();
        final file = await context.projectRepository.writeBinaryFile(
          projectId: project.id,
          fileName: 'synthetic_form.pdf',
          bytes: pdfBytes,
          mimeType: 'application/pdf',
          createdBy: 'user',
        );

        final extracted = await context.execute(
          run,
          'agent_project_extract_ocr',
          {'file_id': file.syncId, 'max_tables': 2, 'max_table_rows': 5},
          modelSupportsFiles: true,
        );

        expect(extracted.hasError, isFalse);
        expect(extracted.data['source_kind'], 'pdf');
        expect(extracted.data['mime_type'], 'application/pdf');
        expect(extracted.data['current_revision'], 1);
        expect(extracted.data['table_count'], 1);
        expect(extracted.data['text'], _privateFormText);
        final table = (extracted.data['tables'] as List).single as Map;
        expect(table['rows'].toString(), contains(_privateFormValue));
        expect(
          context.ocrEngine.calls.single.source.kind,
          AgentOcrSourceKind.pdf,
        );
        expect(context.ocrEngine.calls.single.source.bytes, pdfBytes);
        expect(await context.artifactFiles(run), isEmpty);

        final artifact = await context.execute(
          run,
          'agent_workspace_write_json_artifact',
          {
            'file_name': 'synthetic_form_fields',
            'content': jsonEncode({
              'text': extracted.data['text'],
              'tables': extracted.data['tables'],
            }),
          },
        );

        expect(artifact.hasError, isFalse);
        expect(artifact.data['file_name'], 'synthetic_form_fields.json');
        final artifacts = await context.artifactFiles(run);
        expect(artifacts, hasLength(1));
        final artifactText = await context.readWorkspaceText(
          run,
          artifacts.single,
        );
        expect(artifactText, contains(_privateFormText));
        expect(artifactText, contains(_privateFormValue));

        await context.expectAuditMetadataAndLogsExclude(run, logs, [
          _privateFormText,
          _privateFormField,
          _privateFormValue,
          base64Encode(pdfBytes),
          context.tempRoot.path,
          file.filePath,
        ]);
      },
    );

    test('extracts approximate chart values from a synthetic image', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final run = await context.createRun(title: 'Chart OCR scenario');
      await context.grant(run, AgentPermissionCategory.ocrImageExtraction);
      await context.grant(run, AgentPermissionCategory.workspaceContentRead);
      context.ocrEngine.enqueue(
        const AgentOcrResult(
          text: _privateChartText,
          tables: [],
          charts: [
            AgentOcrChartCandidate(
              title: _privateChartTitle,
              chartType: 'bar',
              xAxis: 'Synthetic period',
              yAxis: 'Synthetic count',
              series: [_privateChartSeries],
              approxValues: [
                {'x': 'Q1', 'series': _privateChartSeries, 'value': 10},
                {
                  'x': _privateChartPoint,
                  'series': _privateChartSeries,
                  'value': 18,
                },
              ],
              confidence: 0.63,
            ),
          ],
          totalTextChars: _privateChartText.length,
          truncated: false,
        ),
      );
      final chartBytes = _syntheticPngBytes();
      final file = await context.workspaceRepository.addFileFromBytes(
        run: run,
        fileName: 'synthetic_chart.png',
        bytes: chartBytes,
        mimeType: 'image/png',
        extractText: false,
      );

      final result = await context
          .execute(run, 'agent_workspace_extract_ocr', const {
            'file_id': 'missing-is-overridden-by-name',
            'file_name': 'synthetic_chart.png',
            'max_tables': 0,
            'max_charts': 20,
            'max_chart_series': 20,
            'max_chart_points': 200,
          });

      expect(result.hasError, isFalse);
      expect(result.data['chart_count'], 1);
      expect(result.data['table_count'], 0);
      expect(result.data['max_charts'], 20);
      expect(result.data['max_chart_series'], 20);
      expect(result.data['max_chart_points'], 200);
      final chart = (result.data['charts'] as List).single as Map;
      expect(chart['title'], _privateChartTitle);
      expect(chart['chart_type'], 'bar');
      expect(chart['series'], contains(_privateChartSeries));
      expect(chart['approx_values'].toString(), contains(_privateChartPoint));
      expect(chart['fidelity'], agentOcrDefaultChartFidelity);
      expect(chart['limitations'], contains(agentOcrDefaultChartLimitation));
      expect((chart['limitations'] as List).join(' '), contains('approximate'));
      expect(context.ocrEngine.calls.single.maxCharts, 20);
      expect(context.ocrEngine.calls.single.maxChartSeries, 20);
      expect(context.ocrEngine.calls.single.maxChartPoints, 200);
      expect(await context.artifactFiles(run), isEmpty);

      await context.expectAuditMetadataAndLogsExclude(run, logs, [
        _privateChartText,
        _privateChartTitle,
        _privateChartSeries,
        _privateChartPoint,
        base64Encode(chartBytes),
        context.tempRoot.path,
        file.filePath,
      ]);
    });

    test(
      'annotates a synthetic UI screenshot and saves only explicit Markdown',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await context.createRun(title: 'UI screenshot scenario');
        await context.grant(run, AgentPermissionCategory.ocrImageExtraction);
        await context.grant(run, AgentPermissionCategory.workspaceContentRead);
        await context.grant(
          run,
          AgentPermissionCategory.workspaceArtifactWrite,
        );
        context.uiEngine.enqueue(
          const AgentUiAnnotationResult(
            elements: [
              AgentUiElementCandidate(
                id: 'primary_action',
                type: 'button',
                label: _privateUiLabel,
                bounds: AgentUiBounds(
                  x: 0.10,
                  y: 0.20,
                  width: 0.30,
                  height: 0.10,
                ),
                confidence: 0.84,
              ),
              AgentUiElementCandidate(
                id: 'secondary_panel',
                type: 'panel',
                description: 'Synthetic secondary panel',
              ),
            ],
            issues: [
              AgentUiIssueCandidate(
                id: 'issue_1',
                severity: 'high',
                summary: _privateUiIssue,
                recommendation: _privateUiRecommendation,
                elementId: 'primary_action',
                bounds: AgentUiBounds(
                  x: 0.10,
                  y: 0.20,
                  width: 0.30,
                  height: 0.10,
                ),
                confidence: 0.72,
              ),
            ],
            coordinateStatus: AgentUiCoordinateStatus.partial,
            truncated: false,
          ),
        );
        final screenshotBytes = _syntheticPngBytes();
        final file = await context.workspaceRepository.addFileFromBytes(
          run: run,
          fileName: 'synthetic_ui_bug.png',
          bytes: screenshotBytes,
          mimeType: 'image/png',
          extractText: false,
        );

        final annotated = await context
            .execute(run, 'agent_workspace_annotate_ui_screenshot', const {
              'file_name': 'synthetic_ui_bug.png',
              'max_elements': 6,
              'max_issues': 4,
              'purpose': 'synthetic UI bug analysis',
            });

        expect(annotated.hasError, isFalse);
        expect(annotated.data['ui_annotation_status'], 'annotated');
        expect(annotated.data['element_count'], 2);
        expect(annotated.data['issue_count'], 1);
        expect(annotated.data['coordinate_count'], 2);
        expect(annotated.data['coordinate_status'], 'partial');
        final element = (annotated.data['elements'] as List).first as Map;
        final issue = (annotated.data['issues'] as List).single as Map;
        expect(element['label'], _privateUiLabel);
        expect(issue['summary'], _privateUiIssue);
        expect(issue['recommendation'], _privateUiRecommendation);
        expect(context.uiEngine.calls.single.maxElements, 6);
        expect(context.uiEngine.calls.single.maxIssues, 4);
        expect(await context.artifactFiles(run), isEmpty);

        final saved = await context
            .execute(run, 'agent_workspace_write_markdown_artifact', const {
              'file_name': 'synthetic_ui_bug_notes',
              'content':
                  '# Synthetic UI Bug Notes\n\n'
                  '- $_privateUiIssue\n'
                  '- $_privateUiRecommendation\n',
            });

        expect(saved.hasError, isFalse);
        expect(saved.data['file_name'], 'synthetic_ui_bug_notes.md');
        final artifactText = await context.readWorkspaceText(
          run,
          (await context.artifactFiles(run)).single,
        );
        expect(artifactText, contains(_privateUiIssue));
        expect(artifactText, contains(_privateUiRecommendation));

        await context.expectAuditMetadataAndLogsExclude(run, logs, [
          _privateUiLabel,
          _privateUiIssue,
          _privateUiRecommendation,
          base64Encode(screenshotBytes),
          context.tempRoot.path,
          file.filePath,
        ]);
      },
    );

    test(
      'recovers from unsupported OCR source without weakening checks',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await context.createRun(title: 'Unsupported OCR recovery');
        await context.grant(run, AgentPermissionCategory.ocrImageExtraction);
        await context.grant(run, AgentPermissionCategory.workspaceContentRead);
        final unsupportedBytes = utf8.encode(
          'synthetic unsupported text fixture',
        );
        final unsupported = await context.workspaceRepository.addFileFromBytes(
          run: run,
          fileName: 'synthetic_notes.txt',
          bytes: unsupportedBytes,
          mimeType: 'text/plain',
          extractText: false,
        );

        final failed = await context.execute(
          run,
          'agent_workspace_extract_ocr',
          {'file_id': unsupported.syncId},
        );

        expect(failed.hasError, isTrue);
        expect(failed.error, contains('not a supported OCR image or PDF'));
        expect(failed.error, isNot(contains(unsupported.filePath)));
        expect(failed.error, isNot(contains(context.tempRoot.path)));
        expect(context.ocrEngine.calls, isEmpty);
        expect(await context.artifactFiles(run), isEmpty);

        context.ocrEngine.enqueue(
          const AgentOcrResult(
            text: _privateRecoveryText,
            tables: [],
            totalTextChars: _privateRecoveryText.length,
            truncated: false,
          ),
        );
        final supportedBytes = _syntheticJpegBytes();
        final supported = await context.workspaceRepository.addFileFromBytes(
          run: run,
          fileName: 'synthetic_recovery.jpg',
          bytes: supportedBytes,
          mimeType: 'image/jpeg',
          extractText: false,
        );

        final recovered = await context.execute(
          run,
          'agent_workspace_extract_ocr',
          {'file_id': supported.syncId},
        );

        expect(recovered.hasError, isFalse);
        expect(recovered.data['ocr_status'], 'extracted');
        expect(recovered.data['text'], _privateRecoveryText);
        expect(context.ocrEngine.calls, hasLength(1));
        expect(context.ocrEngine.calls.single.source.mimeType, 'image/jpeg');
        expect(await context.artifactFiles(run), isEmpty);

        await context.expectAuditMetadataAndLogsExclude(run, logs, [
          _privateRecoveryText,
          base64Encode(unsupportedBytes),
          base64Encode(supportedBytes),
          context.tempRoot.path,
          unsupported.filePath,
          supported.filePath,
        ]);
      },
    );
  });
}

const _privateReceiptText = 'PRIVATE_RECEIPT_OCR_TEXT_SHOULD_NOT_PERSIST';
const _privateReceiptLine = 'PRIVATE_RECEIPT_LINE_SHOULD_NOT_PERSIST';
const _privateFormText = 'PRIVATE_FORM_OCR_TEXT_SHOULD_NOT_PERSIST';
const _privateFormField = 'PRIVATE_FORM_FIELD_SHOULD_NOT_PERSIST';
const _privateFormValue = 'PRIVATE_FORM_VALUE_SHOULD_NOT_PERSIST';
const _privateChartText = 'PRIVATE_CHART_OCR_TEXT_SHOULD_NOT_PERSIST';
const _privateChartTitle = 'PRIVATE_CHART_TITLE_SHOULD_NOT_PERSIST';
const _privateChartSeries = 'PRIVATE_CHART_SERIES_SHOULD_NOT_PERSIST';
const _privateChartPoint = 'PRIVATE_CHART_POINT_SHOULD_NOT_PERSIST';
const _privateUiLabel = 'PRIVATE_UI_LABEL_SHOULD_NOT_PERSIST';
const _privateUiIssue = 'PRIVATE_UI_ISSUE_SHOULD_NOT_PERSIST';
const _privateUiRecommendation = 'PRIVATE_UI_FIX_SHOULD_NOT_PERSIST';
const _privateRecoveryText = 'PRIVATE_RECOVERY_OCR_TEXT_SHOULD_NOT_PERSIST';

class _OcrWorkflowScenarioContext {
  _OcrWorkflowScenarioContext._({
    required this.tempRoot,
    required this.db,
    required this.runRepository,
    required this.workspaceRepository,
    required this.projectRepository,
    required this.permissionService,
    required this.ocrEngine,
    required this.uiEngine,
    required this.kernel,
  });

  final Directory tempRoot;
  final AppDatabase db;
  final AgentRunRepository runRepository;
  final AgentWorkspaceRepository workspaceRepository;
  final ProjectRepository projectRepository;
  final AgentPermissionService permissionService;
  final _FakeOcrEngine ocrEngine;
  final _FakeUiAnnotationEngine uiEngine;
  final AgentCapabilityKernel kernel;

  static _OcrWorkflowScenarioContext create() {
    final tempRoot = Directory.systemTemp.createTempSync(
      'ocr_workflow_scenario_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    final db = createTestDatabase();
    final runRepository = AgentRunRepository(db);
    final workspaceRepository = AgentWorkspaceRepository(db);
    final projectRepository = ProjectRepository(
      db,
      // This fixture owns a synthetic root, independently of app admission.
      workspaceStorage: () async =>
          WorkspaceStoragePaths(Directory(p.join(tempRoot.path, 'workspace'))),
    );
    final permissionService = AgentPermissionService(runRepository);
    final ocrEngine = _FakeOcrEngine();
    final uiEngine = _FakeUiAnnotationEngine();
    final kernel = AgentCapabilityKernel(
      [
        AgentListWorkspaceFilesCapability(workspaceRepository),
        AgentWorkspaceExtractOcrCapability(workspaceRepository, ocrEngine),
        AgentProjectExtractOcrCapability(projectRepository, ocrEngine),
        AgentWorkspaceAnnotateUiScreenshotCapability(
          workspaceRepository,
          uiEngine,
        ),
        AgentProjectAnnotateUiScreenshotCapability(projectRepository, uiEngine),
        AgentWriteJsonArtifactCapability(workspaceRepository),
        AgentWriteCsvArtifactCapability(workspaceRepository),
        AgentWriteMarkdownArtifactCapability(workspaceRepository),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    return _OcrWorkflowScenarioContext._(
      tempRoot: tempRoot,
      db: db,
      runRepository: runRepository,
      workspaceRepository: workspaceRepository,
      projectRepository: projectRepository,
      permissionService: permissionService,
      ocrEngine: ocrEngine,
      uiEngine: uiEngine,
      kernel: kernel,
    );
  }

  Future<AgentRun> createRun({required String title, Project? project}) {
    return runRepository.createRun(
      query: 'Synthetic OCR workflow request',
      title: title,
      runType: 'agent_orchestrator',
      metadata: project == null ? null : {'attachedProjectId': project.id},
    );
  }

  Future<void> grant(AgentRun run, AgentPermissionCategory category) {
    return permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  Future<AgentCapabilityResult> execute(
    AgentRun run,
    String name,
    Map<String, dynamic> arguments, {
    bool modelSupportsVision = true,
    bool modelSupportsFiles = false,
  }) {
    return kernel.execute(
      AgentCapabilityCall(
        run: run,
        name: name,
        arguments: arguments,
        executionScope: AgentCapabilityExecutionScope(
          runtimeTier: AgentCapabilityTier.agent,
          advertisedCapabilityNames: {name},
        ),
        modelId: 'scenario-model',
        modelSupportsVision: modelSupportsVision,
        modelSupportsFiles: modelSupportsFiles,
      ),
    );
  }

  Future<List<AgentWorkspaceFile>> artifactFiles(AgentRun run) async {
    return (await workspaceRepository.getFiles(run.id))
        .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
        .toList(growable: false);
  }

  Future<String> readWorkspaceText(
    AgentRun run,
    AgentWorkspaceFile file,
  ) async {
    final bytes = await workspaceRepository.readStoredFileBytes(
      runId: run.id,
      fileId: file.id,
    );
    return utf8.decode(bytes ?? const <int>[]);
  }

  Future<void> expectAuditMetadataAndLogsExclude(
    AgentRun run,
    List<String> logs,
    List<String> sensitiveValues,
  ) async {
    final steps = await runRepository.getSteps(run.id);
    final updatedRun = await runRepository.getRun(run.id);
    final persisted = jsonEncode({
      'steps': steps
          .map(
            (step) => {
              'input': step.inputJson,
              'output': step.outputJson,
              'error': step.errorMessage,
            },
          )
          .toList(growable: false),
      'run_metadata': updatedRun.metadata,
    });
    final logText = logs.join('\n');
    for (final value in sensitiveValues.where((value) => value.isNotEmpty)) {
      expect(persisted, isNot(contains(value)));
      expect(logText, isNot(contains(value)));
    }
  }

  Future<void> dispose() async {
    AppLogger.instance.clearSessionSink();
    AppDirectories.clearCache();
    await db.close();
    if (tempRoot.existsSync()) {
      tempRoot.deleteSync(recursive: true);
    }
  }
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
  final String? purpose;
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
  });

  final String modelId;
  final AgentOcrSource source;
  final int maxElements;
  final int maxIssues;
  final String? purpose;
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

List<int> _syntheticPngBytes() {
  return const [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
}

List<int> _syntheticJpegBytes() {
  return const [0xFF, 0xD8, 0xFF, 0xD9];
}

List<int> _syntheticPdfBytes() {
  return utf8.encode('%PDF-1.4\n1 0 obj\n<<>>\nendobj\n%%EOF\n');
}
