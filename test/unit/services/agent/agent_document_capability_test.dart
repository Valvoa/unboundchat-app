// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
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
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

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
  late AgentWorkspaceRepository workspaceRepository;
  late ProjectRepository projectRepository;
  late AgentPermissionService permissionService;
  late AgentCapabilityKernel kernel;
  late AgentRun run;
  late Project project;

  const documentService = AgentDocumentService();

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_document_capability_test_',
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
        AgentWriteDocxArtifactCapability(workspaceRepository, documentService),
        AgentWriteXlsxArtifactCapability(workspaceRepository, documentService),
        AgentWritePptxArtifactCapability(workspaceRepository, documentService),
        AgentWritePdfArtifactCapability(workspaceRepository, documentService),
        AgentProjectDocumentOutlineCapability(
          projectRepository,
          documentService,
        ),
        AgentProjectRewriteDocumentSectionCapability(
          projectRepository,
          documentService,
        ),
        AgentProjectCompareDocumentVersionsCapability(
          projectRepository,
          documentService,
        ),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    project = await projectRepository.createProject(name: 'Docs');
    run = await runRepository.createRun(
      query: 'query',
      title: 'title',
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

  Future<void> grant(AgentPermissionCategory category) async {
    await permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  AgentCapabilityCall capabilityCall(
    String name,
    Map<String, dynamic> arguments,
  ) {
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
    'rejects PDF paragraphs beyond the renderer bound without publishing',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      for (final separator in ['\n', '\r\n', '\r']) {
        final result = await kernel.execute(
          capabilityCall('agent_workspace_write_pdf_artifact', {
            'file_name': 'overflow',
            'content': List.filled(301, 'private-canary').join(separator),
          }),
        );
        expect(result.hasError, isTrue);
        expect(result.error, 'Document content is too large.');
        expect(await workspaceRepository.getFiles(run.id), isEmpty);
      }
      expect(
        logs.join('\n'),
        contains('event=agent.capability_execution.failed'),
      );
      expect(logs.join('\n'), isNot(contains('private-canary')));
      final content = List.filled(300, 'line').join('\n\n');
      final accepted = await kernel.execute(
        capabilityCall('agent_workspace_write_pdf_artifact', {
          'file_name': 'at-bound',
          'content': content,
        }),
      );
      expect(accepted.hasError, isFalse);
      expect(
        (await workspaceRepository.getFiles(run.id)).single.extractedText,
        content,
      );
    },
  );

  test('creates binary Office and PDF workspace artifacts', () async {
    await grant(AgentPermissionCategory.workspaceArtifactWrite);

    final docx = await kernel.execute(
      capabilityCall('agent_workspace_write_docx_artifact', {
        'file_name': 'brief',
        'content': 'Private DOCX body',
      }),
    );
    final xlsx = await kernel.execute(
      capabilityCall('agent_workspace_write_xlsx_artifact', {
        'file_name': 'table',
        'rows': [
          ['Name', 'Value'],
          ['Private XLSX Cell', '1'],
        ],
      }),
    );
    final pptx = await kernel.execute(
      capabilityCall('agent_workspace_write_pptx_artifact', {
        'file_name': 'deck',
        'slides': [
          {'title': 'Plan', 'body': 'Private slide body'},
        ],
      }),
    );
    final pdf = await kernel.execute(
      capabilityCall('agent_workspace_write_pdf_artifact', {
        'file_name': 'summary',
        'content': 'Private PDF body',
      }),
    );

    expect(docx.hasError, isFalse);
    expect(xlsx.hasError, isFalse);
    expect(pptx.hasError, isFalse);
    expect(pdf.hasError, isFalse);
    expect(docx.data['file_name'], 'brief.docx');
    expect(xlsx.data['file_name'], 'table.xlsx');
    expect(pptx.data['file_name'], 'deck.pptx');
    expect(pdf.data['file_name'], 'summary.pdf');

    final files = await workspaceRepository.getFiles(run.id);
    expect(files, hasLength(4));
    final xlsxArtifact = files.singleWhere(
      (file) => file.fileName == 'table.xlsx',
    );
    final xlsxBytes = await workspaceRepository.readStoredFileBytes(
      runId: run.id,
      fileId: xlsxArtifact.id,
    );
    final xlsxArchive = ZipDecoder().decodeBytes(xlsxBytes!, verify: false);
    expect(xlsxArchive.findFile('xl/styles.xml'), isNotNull);
    final sheetXml = _zipText(xlsxArchive, 'xl/worksheets/sheet1.xml');
    expect(sheetXml, contains('<pane'));
    expect(sheetXml, contains('<autoFilter'));
    final persisted = _encodedSteps(await runRepository.getSteps(run.id));
    expect(persisted, isNot(contains('Private DOCX body')));
    expect(persisted, isNot(contains('Private XLSX Cell')));
    expect(persisted, isNot(contains('Private slide body')));
    expect(persisted, isNot(contains('Private PDF body')));
  });

  test(
    'creates multi-sheet XLSX workspace artifacts without raw audit values',
    () async {
      await grant(AgentPermissionCategory.workspaceArtifactWrite);

      final result = await kernel.execute(
        capabilityCall('agent_workspace_write_xlsx_artifact', {
          'file_name': 'private-workbook',
          'sheets': [
            {
              'sheet_name': 'Private/Sheet*One',
              'rows': [
                ['Name', 'Value'],
                ['PRIVATE_WORKBOOK_VALUE_ONE', '10'],
              ],
            },
            {
              'sheet_name': 'Private Sheet One',
              'rows': [
                ['Owner', 'Status'],
                ['PRIVATE_WORKBOOK_VALUE_TWO', 'Open'],
              ],
            },
          ],
        }),
      );

      expect(result.hasError, isFalse);
      expect(result.data['file_name'], 'private-workbook.xlsx');
      final files = await workspaceRepository.getFiles(run.id);
      final artifact = files.singleWhere(
        (file) => file.fileName == 'private-workbook.xlsx',
      );
      final bytes = await workspaceRepository.readStoredFileBytes(
        runId: run.id,
        fileId: artifact.id,
      );
      final tables = await documentService.readWorkbookTables(
        bytes: bytes!,
        fileName: artifact.fileName,
        mimeType: artifact.mimeType,
        maxRows: 10,
        maxColumns: 10,
        maxCellChars: 80,
      );
      expect(tables.supported, isTrue);
      expect(tables.sheets.map((sheet) => sheet.sheetName), [
        'Private Sheet One',
        'Private Sheet One (2)',
      ]);
      expect(tables.sheets[0].rows, [
        ['PRIVATE_WORKBOOK_VALUE_ONE', '10'],
      ]);
      expect(tables.sheets[1].rows, [
        ['PRIVATE_WORKBOOK_VALUE_TWO', 'Open'],
      ]);

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains('PRIVATE_WORKBOOK_VALUE_ONE')));
      expect(persisted, isNot(contains('PRIVATE_WORKBOOK_VALUE_TWO')));
    },
  );

  test('rewrite catches FormatException from the Office isolate', () async {
    await grant(AgentPermissionCategory.projectVaultWrite);
    final file = await projectRepository.writeBinaryFile(
      projectId: project.id,
      fileName: 'broken.docx',
      bytes: List<int>.filled(256 * 1024, 0),
      mimeType: agentDocumentDocxMimeType,
      createdBy: 'user',
    );
    final result = await kernel.execute(
      capabilityCall('agent_project_rewrite_document_section', {
        'file_id': file.syncId,
        'selector': 'docx:p:0',
        'replacement_text': 'New body',
        'expected_revision': 1,
      }),
    );
    expect(result.hasError, isTrue);
    expect(result.error, 'Malformed DOCX document: invalid ZIP package.');
    final revisions = await projectRepository.getFileRevisions(
      projectId: project.id,
      fileId: file.id,
    );
    expect(revisions.map((revision) => revision.revisionNumber), [1]);
  });

  test(
    'rewrites project document as a new revision and compares versions',
    () async {
      await grant(AgentPermissionCategory.projectVaultWrite);
      final generated = await documentService.buildDocx(
        fileName: 'draft.docx',
        content: 'Title\nOld body',
      );
      final file = await projectRepository.writeBinaryFile(
        projectId: project.id,
        fileName: generated.fileName,
        bytes: generated.bytes,
        mimeType: generated.mimeType,
        createdBy: 'user',
      );

      final outline = await kernel.execute(
        capabilityCall('agent_project_document_outline', {
          'file_id': file.syncId,
        }),
      );
      final rewrite = await kernel.execute(
        capabilityCall('agent_project_rewrite_document_section', {
          'file_id': file.syncId,
          'selector': 'docx:p:1',
          'replacement_text': 'New private body',
          'expected_revision': 1,
        }),
      );
      final compare = await kernel.execute(
        capabilityCall('agent_project_compare_document_versions', {
          'file_id': file.syncId,
          'base_revision': 1,
          'target_revision': 2,
        }),
      );

      expect(outline.hasError, isFalse);
      expect(outline.data['current_revision'], 1);
      expect(rewrite.hasError, isFalse);
      expect(rewrite.data['current_revision'], 2);
      expect(rewrite.data['previous_revision'], 1);
      expect(compare.hasError, isFalse);
      expect(compare.data['changed'], isTrue);
      expect(compare.data['inserted_line_count'], 1);

      final revisions = await projectRepository.getFileRevisions(
        projectId: project.id,
        fileId: file.id,
      );
      expect(revisions.map((revision) => revision.revisionNumber), [1, 2]);
      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains('New private body')));
      expect(persisted, isNot(contains(revisions.last.filePath)));
    },
  );

  test('returns XLSX outline samples without persisting cell values', () async {
    await grant(AgentPermissionCategory.projectVaultRead);
    final generated = await documentService.buildXlsx(
      fileName: 'ledger.xlsx',
      sheetName: 'Ledger',
      rows: const [
        ['Private Header', 'Amount'],
        ['Private Cell Value', '100'],
      ],
    );
    final file = await projectRepository.writeBinaryFile(
      projectId: project.id,
      fileName: generated.fileName,
      bytes: generated.bytes,
      mimeType: generated.mimeType,
      createdBy: 'user',
    );

    final outline = await kernel.execute(
      capabilityCall('agent_project_document_outline', {
        'file_id': file.syncId,
      }),
    );

    expect(outline.hasError, isFalse);
    expect(outline.data['format'], 'xlsx');
    expect(outline.data['section_count'], 1);
    final section = (outline.data['sections'] as List).single as Map;
    expect(section['sheet_name'], 'Ledger');
    expect(section['headers'], ['Private Header', 'Amount']);
    expect(section['sample_rows'], [
      ['Private Cell Value', '100'],
    ]);

    final persisted = _encodedSteps(await runRepository.getSteps(run.id));
    expect(persisted, isNot(contains('Private Header')));
    expect(persisted, isNot(contains('Private Cell Value')));
    expect(persisted, isNot(contains(file.filePath)));
  });

  test(
    'returns XLSX formula samples without persisting formula text',
    () async {
      await grant(AgentPermissionCategory.projectVaultRead);
      final file = await projectRepository.writeBinaryFile(
        projectId: project.id,
        fileName: 'formula-ledger.xlsx',
        bytes: _formulaXlsxBytes(),
        mimeType: agentDocumentXlsxMimeType,
        createdBy: 'user',
      );

      final outline = await kernel.execute(
        capabilityCall('agent_project_document_outline', {
          'file_id': file.syncId,
        }),
      );

      expect(outline.hasError, isFalse);
      final section = (outline.data['sections'] as List).single as Map;
      expect(section['sample_rows'], [
        ['Public', '42'],
      ]);
      expect(section['formula_count'], 1);
      expect(section['formula_samples'], [
        {'cell': 'B2', 'formula_preview': 'SensitiveSheet!A1+10'},
      ]);

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains('SensitiveSheet')));
      expect(persisted, isNot(contains('SensitiveSheet!A1+10')));
      expect(persisted, isNot(contains(file.filePath)));
    },
  );

  test('returns structured PDF fallbacks without leaking content', () async {
    await grant(AgentPermissionCategory.projectVaultRead);
    await grant(AgentPermissionCategory.projectVaultWrite);
    final generated = await documentService.buildPdf(
      fileName: 'source.pdf',
      content: 'Private PDF body',
    );
    final file = await projectRepository.writeBinaryFile(
      projectId: project.id,
      fileName: generated.fileName,
      bytes: generated.bytes,
      mimeType: generated.mimeType,
      createdBy: 'user',
    );

    final outline = await kernel.execute(
      capabilityCall('agent_project_document_outline', {
        'file_id': file.syncId,
      }),
    );
    final rewrite = await kernel.execute(
      capabilityCall('agent_project_rewrite_document_section', {
        'file_id': file.syncId,
        'selector': 'pdf:page:1',
        'replacement_text': 'New private PDF text',
      }),
    );

    expect(outline.hasError, isFalse);
    expect(outline.data['format'], 'pdf');
    expect(outline.data['supported'], isFalse);
    expect(outline.data['text_extraction_supported'], isFalse);
    expect(outline.data['direct_edit_supported'], isFalse);
    expect(outline.data['new_pdf_artifact_supported'], isTrue);
    expect(outline.data['fallback_option_count'], 4);
    expect(
      (outline.data['fallback_options'] as List).map(
        (option) => (option as Map)['code'],
      ),
      containsAll([
        'create_editable_text_artifact',
        'create_editable_docx_artifact',
        'create_annotation_pdf',
        'export_original_pdf',
      ]),
    );

    expect(rewrite.hasError, isTrue);
    expect(rewrite.error, agentDocumentPdfRewriteUnsupportedMessage);
    expect(rewrite.data['fallback_options'], isA<List>());

    final persisted = _encodedSteps(await runRepository.getSteps(run.id));
    expect(persisted, isNot(contains('Private PDF body')));
    expect(persisted, isNot(contains('New private PDF text')));
    expect(persisted, isNot(contains(file.filePath)));
  });
}

String _encodedSteps(List<AgentRunStep> steps) {
  return steps
      .map((step) => '${step.inputJson ?? ''}${step.outputJson ?? ''}')
      .join('\n');
}

String _zipText(Archive archive, String name) {
  final file = archive.findFile(name);
  expect(file, isNotNull);
  final content = file!.readBytes();
  expect(content, isNotNull);
  return utf8.decode(content!, allowMalformed: true);
}

List<int> _formulaXlsxBytes() {
  final archive = Archive();
  void add(String name, String content) {
    archive.addFile(ArchiveFile.string(name, content));
  }

  add('xl/workbook.xml', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Formula" sheetId="1" r:id="rId1"/>
  </sheets>
</workbook>
''');
  add('xl/_rels/workbook.xml.rels', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
</Relationships>
''');
  add('xl/worksheets/sheet1.xml', '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:B2"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Label</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Cached</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>Public</t></is></c>
      <c r="B2"><f>SensitiveSheet!A1+10</f><v>42</v></c>
    </row>
  </sheetData>
</worksheet>
''');
  return ZipEncoder().encode(archive);
}
