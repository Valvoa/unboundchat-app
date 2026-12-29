// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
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
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/test_database.dart';

void main() {
  group('Spreadsheet agent workflow scenarios', () {
    late _SpreadsheetScenarioContext context;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      context = _SpreadsheetScenarioContext.create();
    });

    tearDown(() async {
      await context.dispose();
    });

    test(
      'inspects, profiles, transforms, and exports XLSX data safely',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await context.createRun();
        await context.grant(run, AgentPermissionCategory.workspaceContentRead);
        await context.grant(
          run,
          AgentPermissionCategory.workspaceArtifactWrite,
        );
        final fixtureBytes = _syntheticWorkbookBytes();
        final sourcePath = p.join(context.tempRoot.path, 'source-private.xlsx');
        final sourceFile = File(sourcePath)..writeAsBytesSync(fixtureBytes);
        final source = await context.workspaceRepository.addFileFromPath(
          run: run,
          sourcePath: sourceFile.path,
          fileName: 'messy-workbook.xlsx',
          kind: AgentWorkspaceFileKind.data,
          mimeType: agentDocumentXlsxMimeType,
        );
        final sourceBefore = await context.workspaceRepository
            .readStoredFileBytes(runId: run.id, fileId: source.id);

        final listed = await context.execute(
          run,
          'agent_workspace_list_files',
          const {},
        );
        final profiled = await context.execute(
          run,
          'agent_workspace_profile_table',
          const {'file_name': 'messy-workbook.xlsx', 'max_preview_rows': 3},
        );
        final queried = await context.execute(
          run,
          'agent_workspace_query_table',
          const {
            'file_name': 'messy-workbook.xlsx',
            'sheet_name': 'Messy Data',
            'filters': [
              {'column': 'Status', 'op': 'contains', 'value': 'open'},
            ],
            'select_columns': ['Amount', 'Cached Total'],
            'limit': 2,
          },
        );
        final report = await context.execute(
          run,
          'agent_workspace_write_markdown_artifact',
          const {
            'file_name': 'workbook-inspection.md',
            'content':
                '# Workbook inspection\n\nSheets inspected: 2\nOutput is derived.',
          },
        );
        final transformed = await context.execute(
          run,
          'agent_workspace_transform_table',
          const {
            'file_name': 'messy-workbook.xlsx',
            'sheet_name': 'Messy Data',
            'output_file_name': 'cleaned-workbook.xlsx',
            'output_format': 'xlsx',
            'output_sheet_name': 'Cleaned',
            'operations': [
              {'op': 'trim_whitespace'},
              {'op': 'normalize_headers'},
              {'op': 'drop_missing', 'column': 'amount'},
              {
                'op': 'filter',
                'filters': [
                  {'column': 'status', 'op': 'eq', 'value': 'open'},
                ],
              },
              {
                'op': 'dedupe',
                'columns': [
                  'customer_name',
                  'amount',
                  'status',
                  'cached_total',
                ],
              },
              {
                'op': 'select_columns',
                'columns': ['customer_name', 'amount', 'cached_total'],
              },
            ],
          },
        );

        expect(listed.hasError, isFalse);
        expect(jsonEncode(listed.data), contains('messy-workbook.xlsx'));
        expect(profiled.hasError, isFalse);
        expect(profiled.data['format'], 'xlsx');
        expect(profiled.data['sheet_count'], 2);
        expect(profiled.data['row_count'], 5);
        expect(queried.hasError, isFalse);
        expect(queried.data['format'], 'xlsx');
        expect(queried.data['sheet_name'], 'Messy Data');
        expect(queried.data['records'], [
          {'Amount': '120', 'Cached Total': '450'},
          {'Amount': '', 'Cached Total': '0'},
        ]);
        expect(jsonEncode(queried.data), isNot(contains(_privateFormula)));
        expect(report.hasError, isFalse);
        expect(transformed.hasError, isFalse);
        expect(transformed.data['format'], 'xlsx');
        expect(transformed.data['source_format'], 'xlsx');
        expect(transformed.data['output_row_count'], 1);

        final sourceAfter = await context.workspaceRepository
            .readStoredFileBytes(runId: run.id, fileId: source.id);
        expect(sourceAfter, sourceBefore);
        expect(sourceFile.readAsBytesSync(), fixtureBytes);

        final files = await context.workspaceRepository.getFiles(run.id);
        final derived = files.singleWhere(
          (file) => file.fileName == 'cleaned-workbook.xlsx',
        );
        final derivedBytes = await context.workspaceRepository
            .readStoredFileBytes(runId: run.id, fileId: derived.id);
        final derivedTables = await context.documentService.readWorkbookTables(
          bytes: derivedBytes!,
          fileName: derived.fileName,
          mimeType: derived.mimeType,
          maxRows: 20,
          maxColumns: 20,
          maxCellChars: 200,
        );
        expect(derivedTables.supported, isTrue);
        expect(derivedTables.sheets.single.sheetName, 'Cleaned');
        expect(derivedTables.sheets.single.rawHeaders, [
          'customer_name',
          'amount',
          'cached_total',
        ]);
        expect(derivedTables.sheets.single.rows, [
          [_privateCustomer, '120', '450'],
        ]);

        final exported = await context.execute(
          run,
          'agent_workspace_write_xlsx_artifact',
          {
            'file_name': 'exported-cleaned-workbook',
            'sheets': [
              {
                'sheet_name': 'Cleaned Export',
                'rows': [
                  derivedTables.sheets.single.rawHeaders,
                  ...derivedTables.sheets.single.rows,
                ],
              },
              {
                'sheet_name': 'Summary',
                'rows': [
                  ['Metric', 'Value'],
                  ['Output rows', '${derivedTables.sheets.single.rows.length}'],
                ],
              },
            ],
          },
        );

        expect(exported.hasError, isFalse);
        expect(exported.data['file_name'], 'exported-cleaned-workbook.xlsx');
        final exportedFile =
            (await context.workspaceRepository.getFiles(run.id)).singleWhere(
              (file) => file.fileName == 'exported-cleaned-workbook.xlsx',
            );
        final exportedBytes = await context.workspaceRepository
            .readStoredFileBytes(runId: run.id, fileId: exportedFile.id);
        final exportedTables = await context.documentService.readWorkbookTables(
          bytes: exportedBytes!,
          fileName: exportedFile.fileName,
          mimeType: exportedFile.mimeType,
          maxRows: 20,
          maxColumns: 20,
          maxCellChars: 200,
        );
        expect(exportedTables.supported, isTrue);
        expect(exportedTables.sheets.map((sheet) => sheet.sheetName), [
          'Cleaned Export',
          'Summary',
        ]);
        expect(exportedTables.sheets.first.rows, [
          [_privateCustomer, '120', '450'],
        ]);

        await context.expectAuditMetadataAndLogsExclude(run, [
          _privateCustomer,
          _privateMissingCustomer,
          _privateOwner,
          _privateFormula,
          context.tempRoot.path,
          sourcePath,
          source.filePath,
        ], logs);
      },
    );
  });
}

const _privateCustomer = 'PRIVATE_CELL_VALUE_SHOULD_NOT_PERSIST';
const _privateMissingCustomer = 'PRIVATE_MISSING_ROW_SHOULD_NOT_PERSIST';
const _privateOwner = 'PRIVATE_OWNER_VALUE_SHOULD_NOT_PERSIST';
const _privateFormula = 'PRIVATE_FORMULA_SHOULD_NOT_PERSIST';

class _SpreadsheetScenarioContext {
  _SpreadsheetScenarioContext._({
    required this.tempRoot,
    required this.db,
    required this.runRepository,
    required this.workspaceRepository,
    required this.permissionService,
    required this.documentService,
    required this.kernel,
  });

  final Directory tempRoot;
  final AppDatabase db;
  final AgentRunRepository runRepository;
  final AgentWorkspaceRepository workspaceRepository;
  final AgentPermissionService permissionService;
  final AgentDocumentService documentService;
  final AgentCapabilityKernel kernel;

  static _SpreadsheetScenarioContext create() {
    final tempRoot = Directory.systemTemp.createTempSync(
      'spreadsheet_workflow_scenario_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    final db = createTestDatabase();
    final runRepository = AgentRunRepository(db);
    final workspaceRepository = AgentWorkspaceRepository(db);
    final permissionService = AgentPermissionService(runRepository);
    const documentService = AgentDocumentService();
    final kernel = AgentCapabilityKernel(
      [
        AgentListWorkspaceFilesCapability(workspaceRepository),
        AgentProfileTableCapability(workspaceRepository, documentService),
        AgentQueryTableCapability(workspaceRepository, documentService),
        AgentTransformTableCapability(workspaceRepository, documentService),
        AgentWriteMarkdownArtifactCapability(workspaceRepository),
        AgentWriteXlsxArtifactCapability(workspaceRepository, documentService),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    return _SpreadsheetScenarioContext._(
      tempRoot: tempRoot,
      db: db,
      runRepository: runRepository,
      workspaceRepository: workspaceRepository,
      permissionService: permissionService,
      documentService: documentService,
      kernel: kernel,
    );
  }

  Future<AgentRun> createRun() {
    return runRepository.createRun(
      query: 'Synthetic spreadsheet workflow request',
      title: 'Spreadsheet workflow',
      runType: 'agent_orchestrator',
    );
  }

  Future<void> grant(AgentRun run, AgentPermissionCategory category) {
    return permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  Future<AgentCapabilityResult> execute(
    AgentRun run,
    String name,
    Map<String, dynamic> arguments,
  ) {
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

  Future<void> expectAuditMetadataAndLogsExclude(
    AgentRun run,
    List<String> sensitiveValues,
    List<String> logs,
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
    for (final value in sensitiveValues) {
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

List<int> _syntheticWorkbookBytes() {
  final archive = Archive();
  void add(String name, String content) {
    archive.addFile(ArchiveFile.string(name, content));
  }

  add('xl/workbook.xml', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Messy Data" sheetId="1" r:id="rId1"/>
    <sheet name="Owners" sheetId="2" r:id="rId2"/>
  </sheets>
</workbook>
''');
  add('xl/_rels/workbook.xml.rels', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="/xl/worksheets/sheet2.xml"/>
</Relationships>
''');
  add('xl/worksheets/sheet1.xml', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:D5"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t> Customer Name </t></is></c>
      <c r="B1" t="inlineStr"><is><t>Amount</t></is></c>
      <c r="C1" t="inlineStr"><is><t>Status</t></is></c>
      <c r="D1" t="inlineStr"><is><t>Cached Total</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t> $_privateCustomer </t></is></c>
      <c r="B2" t="inlineStr"><is><t> 120 </t></is></c>
      <c r="C2" t="inlineStr"><is><t> open </t></is></c>
      <c r="D2"><f>$_privateFormula+1</f><v>450</v></c>
    </row>
    <row r="3">
      <c r="A3" t="inlineStr"><is><t>$_privateMissingCustomer</t></is></c>
      <c r="B3" t="inlineStr"><is><t></t></is></c>
      <c r="C3" t="inlineStr"><is><t>open</t></is></c>
      <c r="D3"><v>0</v></c>
    </row>
    <row r="4">
      <c r="A4" t="inlineStr"><is><t>$_privateCustomer</t></is></c>
      <c r="B4"><v>120</v></c>
      <c r="C4" t="inlineStr"><is><t>open</t></is></c>
      <c r="D4"><v>450</v></c>
    </row>
    <row r="5">
      <c r="A5" t="inlineStr"><is><t>Public Example</t></is></c>
      <c r="B5"><v>20</v></c>
      <c r="C5" t="inlineStr"><is><t>closed</t></is></c>
      <c r="D5"><v>25</v></c>
    </row>
  </sheetData>
</worksheet>
''');
  add('xl/worksheets/sheet2.xml', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:B2"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Owner</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Status</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>$_privateOwner</t></is></c>
      <c r="B2" t="inlineStr"><is><t>Review</t></is></c>
    </row>
  </sheetData>
</worksheet>
''');
  return ZipEncoder().encode(archive);
}
