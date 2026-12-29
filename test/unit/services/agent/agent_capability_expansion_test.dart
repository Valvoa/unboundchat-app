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
import 'package:unboundchat/features/agent/domain/agent_agenda_summary.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_email_follow_up_suggestions.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_calendar_read_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_contacts_search_client.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_search_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/agent/agent_table_transform.dart';
import 'package:unboundchat/services/document/agent_document_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/fake_connector_secure_account_store.dart';
import '../../../helpers/test_database.dart';

class _FakeGmailSearchClient implements GoogleGmailSearchClient {
  @override
  Future<GoogleGmailSearchResult> search(
    GoogleGmailSearchRequest request,
  ) async {
    return const GoogleGmailSearchResult(items: [], hasMore: false);
  }
}

class _FakeCalendarReadClient implements GoogleCalendarReadClient {
  @override
  Future<GoogleCalendarReadResult> listEvents(
    GoogleCalendarReadRequest request,
  ) async {
    return const GoogleCalendarReadResult(
      calendars: [],
      events: [],
      hasMore: false,
    );
  }

  @override
  Future<GoogleCalendarBusyResult> listBusy(
    GoogleCalendarBusyRequest request,
  ) async {
    return const GoogleCalendarBusyResult(
      calendars: [],
      intervals: [],
      hasMore: false,
    );
  }
}

class _FakeContactsSearchClient implements GoogleContactsSearchClient {
  @override
  Future<GoogleContactsSearchResult> search(
    GoogleContactsSearchRequest request,
  ) async {
    return const GoogleContactsSearchResult(contacts: [], hasMore: false);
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
  late ConnectorRepositoryImpl connectorRepository;
  late ConnectorContentFetchService contentFetchService;
  late AgentPermissionService permissionService;
  late AgentCapabilityKernel kernel;
  late AgentRun run;

  setUp(() async {
    TestWidgetsFlutterBinding.ensureInitialized();
    tempRoot = Directory.systemTemp.createTempSync(
      'agent_capability_expansion_test_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    db = createTestDatabase();
    runRepository = AgentRunRepository(db);
    workspaceRepository = AgentWorkspaceRepository(db);
    projectRepository = ProjectRepository(db);
    final connectorMetadataRepository = ConnectorMetadataRepository(db);
    connectorRepository = ConnectorRepositoryImpl(
      db,
      metadata: connectorMetadataRepository,
      secureAccountStore: FakeConnectorSecureAccountStore(),
    );
    contentFetchService = ConnectorContentFetchService(
      metadataRepository: connectorMetadataRepository,
      clients: const [],
    );
    final connectorMetadataItemUpserter = ConnectorMetadataItemUpserter(
      metadataRepository: connectorMetadataRepository,
    );
    permissionService = AgentPermissionService(runRepository);
    const documentService = AgentDocumentService();
    kernel = AgentCapabilityKernel(
      [
        AgentListWorkspaceFilesCapability(workspaceRepository),
        AgentReadWorkspaceFileCapability(workspaceRepository),
        AgentRenameWorkspaceFileCapability(workspaceRepository),
        AgentCopyWorkspaceFileCapability(workspaceRepository),
        AgentMoveWorkspaceFileCapability(workspaceRepository),
        AgentExtractDocumentCapability(workspaceRepository),
        AgentSummarizeDocumentCapability(workspaceRepository),
        AgentParseCsvCapability(workspaceRepository),
        AgentProfileTableCapability(workspaceRepository),
        AgentQueryTableCapability(workspaceRepository, documentService),
        AgentTransformTableCapability(workspaceRepository, documentService),
        AgentParseJsonCapability(workspaceRepository),
        AgentCreateArtifactCapability(workspaceRepository),
        AgentWriteMarkdownArtifactCapability(workspaceRepository),
        AgentWriteTextArtifactCapability(workspaceRepository),
        AgentWriteJsonArtifactCapability(workspaceRepository),
        AgentWriteCsvArtifactCapability(workspaceRepository),
        AgentWriteDocxArtifactCapability(workspaceRepository, documentService),
        AgentWriteXlsxArtifactCapability(workspaceRepository, documentService),
        AgentWritePptxArtifactCapability(workspaceRepository, documentService),
        AgentWritePdfArtifactCapability(workspaceRepository, documentService),
        AgentWriteNoteCapability(workspaceRepository),
        AgentCreateEmailDraftCapability(workspaceRepository),
        AgentCreateCalendarEventDraftCapability(workspaceRepository),
        AgentCreateAgendaSummaryCapability(workspaceRepository),
        AgentCreateEmailFollowUpSuggestionsCapability(workspaceRepository),
        AgentCopyProjectFileCapability(projectRepository),
        AgentMoveProjectFileCapability(projectRepository),
        AgentDeleteProjectFileCapability(runRepository, projectRepository),
        AgentExecuteProjectFileDeleteCapability(
          runRepository,
          projectRepository,
        ),
        AgentSearchDriveMetadataCapability(connectorRepository),
        AgentListGmailInboxCapability(
          connectorRepository,
          connectorMetadataRepository,
        ),
        AgentSearchGmailCapability(
          metadataRepository: connectorMetadataRepository,
          metadataItemUpserter: connectorMetadataItemUpserter,
          gmailSearchClient: _FakeGmailSearchClient(),
        ),
        AgentResolveContactRecipientsCapability(
          GoogleContactRecipientResolver(
            metadataRepository: connectorMetadataRepository,
            metadataItemUpserter: connectorMetadataItemUpserter,
            contactsSearchClient: _FakeContactsSearchClient(),
          ),
        ),
        AgentListCalendarEventsCapability(
          metadataRepository: connectorMetadataRepository,
          metadataItemUpserter: connectorMetadataItemUpserter,
          calendarReadClient: _FakeCalendarReadClient(),
        ),
        AgentFindCalendarAvailabilityCapability(
          metadataRepository: connectorMetadataRepository,
          calendarReadClient: _FakeCalendarReadClient(),
        ),
        AgentImportDriveFileToWorkspaceCapability(
          contentFetchService,
          workspaceRepository,
        ),
        AgentImportDriveFileToProjectCapability(
          contentFetchService,
          projectRepository,
        ),
      ],
      runRepository: runRepository,
      permissionService: permissionService,
    );
    run = await runRepository.createRun(query: 'query', title: 'title');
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

  // These categories auto-allow by default now, so pin them to ask-first via
  // run metadata to exercise the per-category blocking behavior under test.
  Future<void> pinAskFirst(List<AgentPermissionCategory> categories) async {
    await runRepository.updateRun(
      id: run.id,
      metadata: {
        agentPermissionsMetadataKey: AgentChatSettings(
          permissionModes: {
            for (final category in categories)
              category: AgentPermissionMode.askFirst,
          },
        ).toPermissionState().toJson(),
      },
    );
    run = await runRepository.getRun(run.id);
  }

  AgentCapabilityCall capabilityCall(
    String name,
    Map<String, dynamic> arguments, {
    String modelId = 'test-model',
    bool zdrEnabled = false,
  }) {
    return AgentCapabilityCall(
      run: run,
      name: name,
      arguments: arguments,
      executionScope: AgentCapabilityExecutionScope(
        runtimeTier: AgentCapabilityTier.agent,
        advertisedCapabilityNames: {name},
      ),
      modelId: modelId,
      zdrEnabled: zdrEnabled,
    );
  }

  test('new capabilities appear in tool definitions', () {
    final names = kernel.toolDefinitions
        .map((tool) => tool['function']?['name'])
        .toSet();

    expect(names, contains('agent_workspace_extract_document'));
    expect(names, contains('agent_workspace_summarize_document'));
    expect(names, contains('agent_workspace_profile_table'));
    expect(names, contains('agent_workspace_query_table'));
    expect(names, contains('agent_workspace_transform_table'));
    expect(names, contains('agent_workspace_write_markdown_artifact'));
    expect(names, contains('agent_workspace_write_text_artifact'));
    expect(names, contains('agent_workspace_write_json_artifact'));
    expect(names, contains('agent_workspace_write_csv_artifact'));
    expect(names, contains('agent_workspace_write_docx_artifact'));
    expect(names, contains('agent_workspace_write_xlsx_artifact'));
    expect(names, contains('agent_workspace_write_pptx_artifact'));
    expect(names, contains('agent_workspace_write_pdf_artifact'));
    expect(names, contains('agent_workspace_write_note'));
    expect(names, contains('agent_workspace_rename_file'));
    expect(names, contains('agent_workspace_copy_file'));
    expect(names, contains('agent_workspace_move_file'));
    expect(names, contains('agent_workspace_create_email_draft'));
    expect(names, contains('agent_workspace_create_calendar_event_draft'));
    expect(names, contains('agent_workspace_create_agenda_summary'));
    expect(
      names,
      contains('agent_workspace_create_email_follow_up_suggestions'),
    );
    expect(names, contains('agent_connector_search_drive_metadata'));
    expect(names, contains('agent_connector_list_gmail_inbox'));
    expect(names, contains('agent_connector_search_gmail'));
    expect(names, contains('agent_connector_resolve_recipients'));
    expect(names, contains('agent_connector_list_calendar_events'));
    expect(names, contains('agent_connector_find_calendar_availability'));
    expect(names, contains('agent_connector_import_drive_file_to_workspace'));
    expect(names, contains('agent_connector_import_drive_file_to_project'));
    expect(names, contains('agent_project_copy_file'));
    expect(names, contains('agent_project_move_file'));
    expect(names, contains('agent_project_delete_file'));
    expect(names, contains('agent_project_execute_delete_file'));
  });

  test('tool definitions use provider-friendly JSON schema shapes', () {
    for (final tool in kernel.toolDefinitions) {
      final function = tool['function'] as Map<String, dynamic>;
      expect(function['name'], isA<String>());
      expect(function['description'], isA<String>());
      final parameters = function['parameters'];
      expect(parameters, isA<Map<String, dynamic>>());
      _expectProviderFriendlySchema(
        parameters as Map<String, dynamic>,
        path: function['name'] as String,
      );
    }
  });

  group('pure table transforms', () {
    test('filters rows', () {
      final result = _transformFixture([
        {
          'op': 'filter',
          'filters': [
            {'column': 'Status', 'op': 'eq', 'value': 'open'},
          ],
        },
      ]);

      expect(result.table.rowCount, 4);
      expect(
        (result.summary['operations'] as List).single,
        containsPair('removed_row_count', 1),
      );
    });

    test('sorts rows', () {
      final result = _transformFixture([
        {'op': 'sort', 'column': 'Amount', 'direction': 'desc'},
      ]);

      expect(result.table.rows.first['Amount'], '20');
    });

    test('selects columns', () {
      final result = _transformFixture([
        {
          'op': 'select_columns',
          'columns': ['Name', 'Amount'],
        },
      ]);

      expect(result.table.columns, ['Name', 'Amount']);
      expect(result.table.rows.first.keys, ['Name', 'Amount']);
    });

    test('groups rows with aggregates', () {
      final result = _transformFixture([
        {
          'op': 'group_by',
          'column': 'Status',
          'aggregations': [
            {'op': 'count'},
            {'op': 'sum', 'column': 'Amount', 'as': 'amount_sum'},
            {'op': 'avg', 'column': 'Amount', 'as': 'amount_avg'},
            {'op': 'min', 'column': 'Amount', 'as': 'amount_min'},
            {'op': 'max', 'column': 'Amount', 'as': 'amount_max'},
          ],
        },
      ]);

      expect(result.table.columns, [
        'Status',
        'count',
        'amount_sum',
        'amount_avg',
        'amount_min',
        'amount_max',
      ]);
      final closed = result.table.rows.singleWhere(
        (row) => row['Status'] == 'closed',
      );
      expect(closed['count'], '1');
      expect(closed['amount_sum'], '20.0');
    });

    test('dedupes rows', () {
      final result = _transformFixture([
        {'op': 'dedupe'},
      ]);

      expect(result.table.rowCount, 4);
      expect(
        (result.summary['operations'] as List).single,
        containsPair('deduped_row_count', 1),
      );
    });

    test('trims whitespace', () {
      final result = _transformFixture([
        {'op': 'trim_whitespace'},
      ]);

      expect(result.table.rows.first['Name'], 'Alice Private');
      expect(
        (result.summary['operations'] as List).single,
        containsPair('trimmed_cell_count', greaterThan(0)),
      );
    });

    test('normalizes headers', () {
      final result = _transformFixture([
        {'op': 'normalize_headers'},
      ]);

      expect(result.table.columns, ['name', 'amount', 'status']);
    });

    test('fills missing cells', () {
      final result = _transformFixture([
        {'op': 'fill_missing', 'column': 'Amount', 'value': '0'},
      ]);

      final filled = result.table.rows.singleWhere(
        (row) => row['Name'] == 'Cara Private',
      );
      expect(filled['Amount'], '0');
      expect(
        (result.summary['operations'] as List).single,
        containsPair('filled_cell_count', 1),
      );
    });

    test('drops missing rows', () {
      final result = _transformFixture([
        {'op': 'drop_missing', 'column': 'Amount'},
      ]);

      expect(result.table.rowCount, 4);
      expect(
        (result.summary['operations'] as List).single,
        containsPair('dropped_row_count', 1),
      );
    });

    test('rejects invalid transform operators', () {
      final table = _transformFixtureTable();
      final parsed = parseAgentTableTransformRequest({
        'operations': [
          {'op': 'explode'},
        ],
      }, table.columns);

      expect(parsed.request, isNull);
      expect(parsed.error, 'Unsupported transform operation.');
    });
  });

  test(
    'extracts and summarizes workspace documents without raw step output',
    () async {
      await grant(AgentPermissionCategory.workspaceContentRead);
      final source = File(p.join(tempRoot.path, 'notes.md'));
      await source.writeAsString(
        '# Plan\n\n${'Private document body with enough words for counting. ' * 40}',
      );
      final stored = await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'notes.md',
        kind: AgentWorkspaceFileKind.document,
        mimeType: 'text/markdown',
      );

      final extract = await kernel.execute(
        capabilityCall('agent_workspace_extract_document', {
          'file_id': stored.syncId,
          'max_chars': 1000,
        }),
      );
      final summary = await kernel.execute(
        capabilityCall('agent_workspace_summarize_document', {
          'file_name': 'notes.md',
        }),
      );

      expect(extract.hasError, isFalse);
      expect((extract.data['content'] as String).length, 1000);
      expect(extract.data['content'], startsWith('# Plan'));
      expect(extract.data['truncated'], isTrue);
      expect(summary.hasError, isFalse);
      expect(summary.data['summary'], isA<Map<String, dynamic>>());
      expect(
        (summary.data['summary'] as Map<String, dynamic>)['headings'],
        contains('Plan'),
      );
      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains('Private document body')));
      expect(persisted, isNot(contains(stored.filePath)));
    },
  );

  test('profiles and queries CSV tables with bounded summaries', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);
    final source = File(p.join(tempRoot.path, 'sales.csv'));
    await source.writeAsString(
      'region,amount,status\n'
      'west,10,open\n'
      'west,20,closed\n'
      'east,,open\n'
      'east,5,open\n',
    );
    await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'sales.csv',
      kind: AgentWorkspaceFileKind.data,
      mimeType: 'text/csv',
    );

    final profile = await kernel.execute(
      capabilityCall('agent_workspace_profile_table', {
        'file_name': 'sales.csv',
      }),
    );
    final query = await kernel.execute(
      capabilityCall('agent_workspace_query_table', {
        'file_name': 'sales.csv',
        'filters': [
          {'column': 'status', 'op': 'eq', 'value': 'open'},
        ],
        'group_by': 'region',
        'aggregations': [
          {'op': 'count'},
          {'op': 'sum', 'column': 'amount', 'as': 'amount_sum'},
        ],
      }),
    );

    expect(profile.hasError, isFalse);
    expect(profile.data['row_count'], 4);
    expect(profile.data['column_count'], 3);
    expect(
      (profile.data['missing_counts'] as Map<String, dynamic>)['amount'],
      1,
    );
    expect(
      (profile.data['numeric_summary'] as Map<String, dynamic>)['amount'],
      containsPair('median', 10),
    );
    expect(query.hasError, isFalse);
    expect(query.data['matched_row_count'], 3);
    expect(query.data['groups'], isA<List<dynamic>>());
  });

  test('queries selected XLSX sheets with cached cell values', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);
    final source = File(p.join(tempRoot.path, 'multi.xlsx'));
    await source.writeAsBytes(_multiSheetXlsxBytes());
    await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'multi.xlsx',
      kind: AgentWorkspaceFileKind.data,
      mimeType: agentDocumentXlsxMimeType,
    );

    final result = await kernel.execute(
      capabilityCall('agent_workspace_query_table', {
        'file_name': 'multi.xlsx',
        'sheet_name': 'Revenue',
        'filters': [
          {'column': 'Region', 'op': 'eq', 'value': 'West'},
        ],
        'select_columns': ['Amount', 'Cached Total'],
      }),
    );

    expect(result.hasError, isFalse);
    expect(result.data['format'], 'xlsx');
    expect(result.data['sheet_name'], 'Revenue');
    expect(result.data['matched_row_count'], 1);
    expect(result.data['records'], [
      {'Amount': '10', 'Cached Total': '15'},
    ]);
    expect(jsonEncode(result.data), isNot(contains('B2+5')));
  });

  test('transforms CSV tables into derived CSV artifacts', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);
    await grant(AgentPermissionCategory.workspaceArtifactWrite);
    final source = File(p.join(tempRoot.path, 'sales-transform.csv'));
    await source.writeAsString(
      'region,amount,status\n'
      'west,10,open\n'
      'west,20,closed\n'
      'east,5,open\n',
    );
    await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'sales-transform.csv',
      kind: AgentWorkspaceFileKind.data,
      mimeType: 'text/csv',
    );

    final result = await kernel.execute(
      capabilityCall('agent_workspace_transform_table', {
        'file_name': 'sales-transform.csv',
        'output_file_name': 'open-sales.csv',
        'output_format': 'csv',
        'operations': [
          {
            'op': 'filter',
            'filters': [
              {'column': 'status', 'op': 'eq', 'value': 'open'},
            ],
          },
          {'op': 'sort', 'column': 'amount', 'direction': 'desc'},
          {
            'op': 'select_columns',
            'columns': ['region', 'amount'],
          },
        ],
      }),
    );

    expect(result.hasError, isFalse);
    expect(result.data['artifact_type'], 'table_transform');
    expect(result.data['format'], 'csv');
    expect(result.data['source_row_count'], 3);
    expect(result.data['output_row_count'], 2);
    expect(result.data['operation_count'], 3);
    final files = await workspaceRepository.getFiles(run.id);
    final artifact = files.singleWhere(
      (file) => file.fileName == 'open-sales.csv',
    );
    expect(artifact.kind, AgentWorkspaceFileKind.artifact);
    expect(artifact.extractedText, 'region,amount\nwest,10\neast,5');
    expect(
      files.where((file) => file.fileName == 'sales-transform.csv'),
      isNotEmpty,
    );
  });

  test('transforms selected XLSX sheets into derived XLSX artifacts', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);
    await grant(AgentPermissionCategory.workspaceArtifactWrite);
    const documentService = AgentDocumentService();
    final source = File(p.join(tempRoot.path, 'multi-transform.xlsx'));
    await source.writeAsBytes(_multiSheetXlsxBytes());
    await workspaceRepository.addFileFromPath(
      run: run,
      sourcePath: source.path,
      fileName: 'multi-transform.xlsx',
      kind: AgentWorkspaceFileKind.data,
      mimeType: agentDocumentXlsxMimeType,
    );

    final result = await kernel.execute(
      capabilityCall('agent_workspace_transform_table', {
        'file_name': 'multi-transform.xlsx',
        'sheet_index': 1,
        'output_file_name': 'owners-open.xlsx',
        'output_format': 'xlsx',
        'operations': [
          {
            'op': 'filter',
            'filters': [
              {'column': 'Status', 'op': 'eq', 'value': 'Open'},
            ],
          },
          {
            'op': 'select_columns',
            'columns': ['Owner'],
          },
        ],
      }),
    );

    expect(result.hasError, isFalse);
    expect(result.data['format'], 'xlsx');
    expect(result.data['source_format'], 'xlsx');
    expect(result.data['sheet_name'], 'Owners');
    expect(result.data['output_row_count'], 1);
    final files = await workspaceRepository.getFiles(run.id);
    final artifact = files.singleWhere(
      (file) => file.fileName == 'owners-open.xlsx',
    );
    final bytes = await workspaceRepository.readStoredFileBytes(
      runId: run.id,
      fileId: artifact.id,
    );
    final artifactBytes = bytes!;
    final archive = ZipDecoder().decodeBytes(artifactBytes, verify: false);
    expect(archive.findFile('xl/styles.xml'), isNotNull);
    final sheetXml = _zipText(archive, 'xl/worksheets/sheet1.xml');
    expect(sheetXml, contains('<dimension ref="A1:A2"'));
    expect(sheetXml, contains('<pane'));
    expect(sheetXml, contains('<autoFilter ref="A1:A2"'));
    expect(sheetXml, contains(' s="1"'));
    final tables = await documentService.readWorkbookTables(
      bytes: artifactBytes,
      fileName: artifact.fileName,
      mimeType: artifact.mimeType,
      maxRows: 10,
      maxColumns: 10,
      maxCellChars: 80,
    );
    expect(tables.supported, isTrue);
    expect(tables.sheets.single.rawHeaders, ['Owner']);
    expect(tables.sheets.single.rows, [
      ['Mina'],
    ]);
  });

  test(
    'transform table requires workspace artifact write permission',
    () async {
      await pinAskFirst([AgentPermissionCategory.workspaceArtifactWrite]);
      await grant(AgentPermissionCategory.workspaceContentRead);
      final source = File(p.join(tempRoot.path, 'permission.csv'));
      await source.writeAsString('name,amount\nPrivate Row,10\n');
      await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'permission.csv',
        kind: AgentWorkspaceFileKind.data,
        mimeType: 'text/csv',
      );

      final result = await kernel.execute(
        capabilityCall('agent_workspace_transform_table', {
          'file_name': 'permission.csv',
          'output_file_name': 'permission-output.csv',
          'output_format': 'csv',
          'select_columns': ['amount'],
        }),
      );

      expect(result.hasError, isTrue);
      expect(
        result.error,
        contains(AgentPermissionCategory.workspaceArtifactWrite.jsonName),
      );
      final files = await workspaceRepository.getFiles(run.id);
      expect(
        files.where((file) => file.fileName == 'permission-output.csv'),
        isEmpty,
      );
    },
  );

  test(
    'transform table keeps raw row values out of logs and audit summaries',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grant(AgentPermissionCategory.workspaceContentRead);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      const sensitiveName = 'PRIVATE_ROW_VALUE_SHOULD_NOT_PERSIST';
      final source = File(p.join(tempRoot.path, 'private-transform.csv'));
      await source.writeAsString(
        'name,amount,status\n'
        '$sensitiveName,10,open\n'
        'Other Private,20,closed\n',
      );
      await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'private-transform.csv',
        kind: AgentWorkspaceFileKind.data,
        mimeType: 'text/csv',
      );

      final result = await kernel.execute(
        capabilityCall('agent_workspace_transform_table', {
          'file_name': 'private-transform.csv',
          'output_file_name': 'private-output.csv',
          'output_format': 'csv',
          'filters': [
            {'column': 'status', 'op': 'eq', 'value': 'open'},
          ],
        }),
      );

      expect(result.hasError, isFalse);
      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      final logs = logLines.join('\n');
      expect(persisted, contains('output_row_count'));
      expect(persisted, contains('operation_count'));
      expect(persisted, isNot(contains(sensitiveName)));
      expect(persisted, isNot(contains('Other Private')));
      expect(logs, isNot(contains(sensitiveName)));
      expect(logs, isNot(contains('Other Private')));
    },
  );

  test(
    'profiles messy CSV data with plan-only cleaning guidance and private audit',
    () async {
      await grant(AgentPermissionCategory.workspaceContentRead);
      final source = File(p.join(tempRoot.path, 'messy.csv'));
      await source.writeAsString(
        ' Name ,Amount,Start Date,Amount\n'
        'Alice Private,10,2026-06-01,10\n'
        'Bob Private,11,2026-06-02,11\n'
        'Bob Private,11,2026-06-02,11\n'
        'Cara Private,,2026/06/03,12\n'
        'Dan Private,13,06/04/2026,13\n'
        'Eve Private,14,not-date,14\n'
        'Finn Private,100,2026-06-06,100\n',
      );
      await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: 'messy.csv',
        kind: AgentWorkspaceFileKind.data,
        mimeType: 'text/csv',
      );

      final profile = await kernel.execute(
        capabilityCall('agent_workspace_profile_table', {
          'file_name': 'messy.csv',
        }),
      );

      expect(profile.hasError, isFalse);
      expect(profile.data['plan_only'], isTrue);
      expect(profile.data['format'], 'csv');
      expect(profile.data['row_count'], 7);
      expect(profile.data['column_count'], 4);
      expect(
        (profile.data['missing_counts'] as Map<String, dynamic>)['Amount'],
        1,
      );
      expect(
        (profile.data['inferred_types'] as Map<String, dynamic>)['Amount'],
        containsPair('type', 'number'),
      );
      final duplicateRows =
          profile.data['duplicate_rows'] as Map<String, dynamic>;
      expect(duplicateRows['duplicate_row_count'], 1);
      expect(duplicateRows['duplicate_group_count'], 1);
      expect(
        ((duplicateRows['groups'] as List).single
            as Map<String, dynamic>)['row_numbers'],
        [3, 4],
      );
      expect(
        ((profile.data['numeric_summary'] as Map<String, dynamic>)['Amount']
            as Map<String, dynamic>)['outlier_count'],
        1,
      );
      expect(
        (profile.data['date_candidates'] as Map<String, dynamic>),
        contains('Start Date'),
      );
      expect(
        (profile.data['header_issues'] as List).map(
          (issue) => (issue as Map<String, dynamic>)['type'],
        ),
        containsAll(['header_whitespace', 'duplicate_header']),
      );
      expect(
        (profile.data['cleaning_plan'] as List).map(
          (entry) => (entry as Map<String, dynamic>)['operation'],
        ),
        containsAll([
          'review_header_names',
          'handle_missing_values',
          'review_duplicate_rows',
          'parse_dates',
          'review_numeric_outliers',
        ]),
      );

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      for (final sensitive in const [
        'Alice Private',
        'Bob Private',
        'Cara Private',
        'Finn Private',
      ]) {
        expect(persisted, isNot(contains(sensitive)));
      }
    },
  );

  test(
    'profiles XLSX workbook sheets with cached values and private audit',
    () async {
      await grant(AgentPermissionCategory.workspaceContentRead);
      const documentService = AgentDocumentService();
      final generated = await documentService.buildXlsx(
        fileName: 'ledger.xlsx',
        sheetName: 'Ledger',
        rows: const [
          ['Name', 'Amount', 'Start Date'],
          ['Private Alice', '10', '2026-06-01'],
          ['Private Bob', '11', '2026-06-02'],
          ['Private Bob', '11', '2026-06-02'],
          ['Private Cara', '', '2026/06/03'],
          ['Private Dan', '13', '06/04/2026'],
          ['Private Eve', '14', 'not-date'],
          ['Private Finn', '100', '2026-06-06'],
        ],
      );
      final source = File(p.join(tempRoot.path, generated.fileName));
      await source.writeAsBytes(generated.bytes);
      await workspaceRepository.addFileFromPath(
        run: run,
        sourcePath: source.path,
        fileName: generated.fileName,
        kind: AgentWorkspaceFileKind.data,
        mimeType: generated.mimeType,
      );

      final profile = await kernel.execute(
        capabilityCall('agent_workspace_profile_table', {
          'file_name': generated.fileName,
        }),
      );

      expect(profile.hasError, isFalse);
      expect(profile.data['format'], 'xlsx');
      expect(profile.data['plan_only'], isTrue);
      expect(profile.data['sheet_count'], 1);
      expect(profile.data['row_count'], 7);
      final sheet =
          (profile.data['sheets'] as List).single as Map<String, dynamic>;
      expect(sheet['sheet_name'], 'Ledger');
      expect(sheet['row_count'], 7);
      expect((sheet['missing_counts'] as Map<String, dynamic>)['Amount'], 1);
      expect(
        ((sheet['numeric_summary'] as Map<String, dynamic>)['Amount']
            as Map<String, dynamic>)['outlier_count'],
        1,
      );
      expect(
        (sheet['duplicate_rows']
            as Map<String, dynamic>)['duplicate_row_count'],
        1,
      );
      expect(sheet['date_candidates'], contains('Start Date'));
      expect(
        (profile.data['cleaning_plan'] as List).every(
          (entry) => (entry as Map<String, dynamic>)['plan_only'] == true,
        ),
        isTrue,
      );

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      for (final sensitive in const [
        'Private Alice',
        'Private Bob',
        'Private Cara',
        'Private Finn',
      ]) {
        expect(persisted, isNot(contains(sensitive)));
      }
    },
  );

  test(
    'typed artifacts validate inputs and write generated workspace files',
    () async {
      await grant(AgentPermissionCategory.workspaceArtifactWrite);

      final invalid = await kernel.execute(
        capabilityCall('agent_workspace_write_json_artifact', {
          'file_name': 'bad.json',
          'content': '{"no":',
        }),
      );
      final traversal = await kernel.execute(
        capabilityCall('agent_workspace_write_text_artifact', {
          'file_name': r'..\secret.txt',
          'content': 'safe text',
        }),
      );
      final valid = await kernel.execute(
        capabilityCall('agent_workspace_write_json_artifact', {
          'file_name': 'result',
          'content': '{"ok":true}',
        }),
      );
      final note = await kernel.execute(
        capabilityCall('agent_workspace_write_note', {
          'title': 'Meeting note',
          'body': 'Private note body',
          'tags': ['planning', 'safe_tag'],
        }),
      );

      expect(invalid.hasError, isTrue);
      expect(traversal.hasError, isTrue);
      expect(valid.hasError, isFalse);
      expect(valid.data['file_name'], 'result.json');
      expect(note.hasError, isFalse);
      expect(note.data['artifact_type'], 'note');
      final emailDraft = await kernel.execute(
        capabilityCall('agent_workspace_create_email_draft', {
          'to': ['private.recipient@example.com'],
          'subject': 'Private Draft Subject',
          'body': 'Private draft body',
          'reply_thread_id': 'thread_item_uuid',
          'status': 'ready',
        }),
      );

      expect(emailDraft.hasError, isFalse);
      expect(emailDraft.data['artifact_type'], 'email_draft');
      expect(emailDraft.data['recipient_count'], 1);
      final calendarDraft = await kernel.execute(
        capabilityCall('agent_workspace_create_calendar_event_draft', {
          'title': 'Private Calendar Subject',
          'start_time': '2026-06-30T09:00:00+02:00',
          'end_time': '2026-06-30T09:30:00+02:00',
          'timezone': 'Europe/Warsaw',
          'attendees': ['private.attendee@example.com'],
          'description': 'Private calendar agenda',
          'source_thread_id': 'thread_item_uuid',
          'status': 'ready',
        }),
      );

      expect(calendarDraft.hasError, isFalse);
      expect(calendarDraft.data['artifact_type'], 'calendar_event_draft');
      expect(calendarDraft.data['attendee_count'], 1);

      final files = await workspaceRepository.getFiles(run.id);
      expect(
        files.where((file) => file.kind == AgentWorkspaceFileKind.artifact),
        hasLength(4),
      );
      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(persisted, isNot(contains('Private note body')));
      for (final sensitive in const [
        'private.recipient@example.com',
        'Private Draft Subject',
        'Private draft body',
        'private.attendee@example.com',
        'Private Calendar Subject',
        'Private calendar agenda',
      ]) {
        expect(jsonEncode(emailDraft.data), isNot(contains(sensitive)));
        expect(jsonEncode(calendarDraft.data), isNot(contains(sensitive)));
        expect(persisted, isNot(contains(sensitive)));
      }
    },
  );

  test(
    'email draft capability keeps draft contents out of audit logs',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);

      final result = await kernel.execute(
        capabilityCall('agent_workspace_create_email_draft', {
          'to': ['audit.recipient@example.com'],
          'subject': 'Audit Draft Subject',
          'body': 'Audit draft body',
          'status': 'ready',
        }),
      );

      expect(result.hasError, isFalse);
      final files = await workspaceRepository.getFiles(run.id);
      final draftFile = files.singleWhere(
        (file) => file.fileName == 'email_draft.json',
      );
      expect(draftFile.extractedText, contains('Audit draft body'));

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      final logs = logLines.join('\n');
      for (final sensitive in const [
        'audit.recipient@example.com',
        'Audit Draft Subject',
        'Audit draft body',
      ]) {
        expect(jsonEncode(result.data), isNot(contains(sensitive)));
        expect(persisted, isNot(contains(sensitive)));
        expect(logs, isNot(contains(sensitive)));
      }
      expect(persisted, contains('argumentKeys'));
      expect(persisted, contains('recipient_count'));
    },
  );

  test(
    'calendar event draft capability keeps draft contents out of audit logs',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);

      final result = await kernel.execute(
        capabilityCall('agent_workspace_create_calendar_event_draft', {
          'title': 'Audit Calendar Subject',
          'start_time': '2026-06-30T09:00:00+02:00',
          'end_time': '2026-06-30T09:45:00+02:00',
          'timezone': 'Europe/Warsaw',
          'attendees': ['audit.attendee@example.com'],
          'location': 'Audit room',
          'description': 'Audit calendar agenda',
          'status': 'ready',
        }),
      );

      expect(result.hasError, isFalse);
      final files = await workspaceRepository.getFiles(run.id);
      final draftFile = files.singleWhere(
        (file) => file.fileName == 'calendar_event_draft.json',
      );
      expect(draftFile.extractedText, contains('Audit calendar agenda'));

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      final logs = logLines.join('\n');
      for (final sensitive in const [
        'audit.attendee@example.com',
        'Audit Calendar Subject',
        'Audit room',
        'Audit calendar agenda',
      ]) {
        expect(jsonEncode(result.data), isNot(contains(sensitive)));
        expect(persisted, isNot(contains(sensitive)));
        expect(logs, isNot(contains(sensitive)));
      }
      expect(persisted, contains('argumentKeys'));
      expect(persisted, contains('attendee_count'));
    },
  );

  test(
    'agenda summary requires connector context and omits raw event and mail bodies',
    () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      const rawEventDescription =
          'RAW_PRIVATE_EVENT_DESCRIPTION_SHOULD_NOT_PERSIST';
      const rawThreadBody = 'RAW_PRIVATE_GMAIL_THREAD_BODY_SHOULD_NOT_PERSIST';
      const derivedEventTitle = 'Review renewal timeline';

      await pinAskFirst([
        AgentPermissionCategory.connectorMetadataRead,
        AgentPermissionCategory.workspaceArtifactWrite,
      ]);
      final unconfirmed = await kernel.execute(
        capabilityCall('agent_workspace_create_agenda_summary', {
          'overview': 'Derived meeting prep summary.',
          'events': [
            {
              'title': derivedEventTitle,
              'summary': 'Confirm owners and timing.',
              'description': rawEventDescription,
              'source_event_id': 'event_item_uuid',
            },
          ],
          'thread_body': rawThreadBody,
          'source_event_ids': ['event_item_uuid'],
          'source_thread_ids': ['thread_item_uuid'],
        }),
      );

      expect(unconfirmed.hasError, isTrue);
      expect(
        unconfirmed.error,
        contains(AgentPermissionCategory.connectorMetadataRead.jsonName),
      );
      expect(await workspaceRepository.getFiles(run.id), isEmpty);

      await grant(AgentPermissionCategory.connectorMetadataRead);
      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      final result = await kernel.execute(
        capabilityCall('agent_workspace_create_agenda_summary', {
          'overview': 'Derived meeting prep summary.',
          'events': [
            {
              'title': derivedEventTitle,
              'summary': 'Confirm owners and timing.',
              'description': rawEventDescription,
              'source_event_id': 'event_item_uuid',
            },
          ],
          'follow_ups': [
            {
              'title': 'Send summary draft',
              'source_thread_id': 'thread_item_uuid',
            },
          ],
          'raw_provider_event_id': 'evt_private_provider_id',
          'thread_body': rawThreadBody,
          'messages': [
            {'body': 'PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST'},
          ],
          'source_event_ids': ['event_item_uuid'],
          'source_thread_ids': ['thread_item_uuid'],
        }),
      );

      expect(result.hasError, isFalse);
      expect(result.data['artifact_type'], agentAgendaSummaryArtifactType);
      expect(result.data['event_count'], 1);
      expect(result.data['follow_up_count'], 1);
      expect(result.data['has_source_context'], isTrue);

      final files = await workspaceRepository.getFiles(run.id);
      final artifact = files.singleWhere(
        (file) => file.fileName == 'agenda_summary.json',
      );
      expect(artifact.mimeType, agentAgendaSummaryMimeType);
      expect(artifact.extractedText, contains(derivedEventTitle));
      expect(artifact.extractedText, isNot(contains(rawEventDescription)));
      expect(artifact.extractedText, isNot(contains(rawThreadBody)));
      expect(
        artifact.extractedText,
        isNot(contains('PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST')),
      );
      expect(
        artifact.extractedText,
        isNot(contains('evt_private_provider_id')),
      );

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      final logs = logLines.join('\n');
      for (final sensitive in const [
        'Review renewal timeline',
        'RAW_PRIVATE_EVENT_DESCRIPTION_SHOULD_NOT_PERSIST',
        'RAW_PRIVATE_GMAIL_THREAD_BODY_SHOULD_NOT_PERSIST',
        'PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST',
        'evt_private_provider_id',
      ]) {
        expect(jsonEncode(result.data), isNot(contains(sensitive)));
        expect(persisted, isNot(contains(sensitive)));
        expect(logs, isNot(contains(sensitive)));
      }
      expect(persisted, contains('agenda_item_count'));
      expect(persisted, contains('follow_up_count'));
    },
  );

  test(
    'email follow-up suggestions require confirmation and omit raw thread body',
    () async {
      const rawThreadBody = 'RAW_PRIVATE_GMAIL_THREAD_BODY_SHOULD_NOT_PERSIST';
      const suggestionTitle = 'Send procurement summary';

      await pinAskFirst([AgentPermissionCategory.workspaceArtifactWrite]);
      final unconfirmed = await kernel.execute(
        capabilityCall('agent_workspace_create_email_follow_up_suggestions', {
          'source_thread_id': 'thread_item_uuid',
          'source_message_count': 2,
          'thread_body': rawThreadBody,
          'tasks': [
            {
              'title': suggestionTitle,
              'details': 'Summarize the vendor decision for review.',
            },
          ],
          'decisions': [
            {'title': 'Use the updated vendor quote'},
          ],
          'agenda_items': [
            {'title': 'Review budget owner next steps'},
          ],
          'reply_draft_ideas': [
            {'title': 'Ask for preferred delivery window'},
          ],
        }),
      );

      expect(unconfirmed.hasError, isTrue);
      expect(
        unconfirmed.error,
        contains(AgentPermissionCategory.workspaceArtifactWrite.jsonName),
      );
      expect(await workspaceRepository.getFiles(run.id), isEmpty);

      await grant(AgentPermissionCategory.workspaceArtifactWrite);
      final result = await kernel.execute(
        capabilityCall('agent_workspace_create_email_follow_up_suggestions', {
          'source_thread_id': 'thread_item_uuid',
          'source_message_count': 2,
          'thread_body': rawThreadBody,
          'messages': [
            {'body': 'PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST'},
          ],
          'tasks': [
            {
              'title': suggestionTitle,
              'details': 'Summarize the vendor decision for review.',
            },
          ],
          'decisions': [
            {'title': 'Use the updated vendor quote'},
          ],
          'agenda_items': [
            {'title': 'Review budget owner next steps'},
          ],
          'reply_draft_ideas': [
            {'title': 'Ask for preferred delivery window'},
          ],
        }),
      );

      expect(result.hasError, isFalse);
      expect(
        result.data['artifact_type'],
        agentEmailFollowUpSuggestionsArtifactType,
      );
      expect(result.data['suggestion_count'], 4);
      expect(result.data['task_count'], 1);

      final files = await workspaceRepository.getFiles(run.id);
      final artifact = files.singleWhere(
        (file) => file.fileName == 'gmail_follow_ups.json',
      );
      expect(artifact.mimeType, agentEmailFollowUpSuggestionsMimeType);
      expect(artifact.extractedText, contains(suggestionTitle));
      expect(artifact.extractedText, isNot(contains(rawThreadBody)));
      expect(
        artifact.extractedText,
        isNot(contains('PRIVATE_MESSAGE_BODY_SHOULD_NOT_PERSIST')),
      );

      final persisted = _encodedSteps(await runRepository.getSteps(run.id));
      expect(jsonEncode(result.data), isNot(contains(suggestionTitle)));
      expect(persisted, isNot(contains(suggestionTitle)));
      expect(persisted, isNot(contains(rawThreadBody)));
      expect(persisted, contains('suggestion_count'));
    },
  );

  test('path-like file names are rejected safely', () async {
    await grant(AgentPermissionCategory.workspaceContentRead);

    final result = await kernel.execute(
      capabilityCall('agent_workspace_extract_document', {
        'file_name': r'..\notes.txt',
      }),
    );

    expect(result.hasError, isTrue);
    expect(result.error, 'Invalid workspace file name.');
  });
}

void _expectProviderFriendlySchema(Object? schema, {required String path}) {
  if (schema is Map) {
    final type = schema['type'];
    if (type == 'array') {
      expect(
        schema.containsKey('items'),
        isTrue,
        reason: '$path array schemas must declare items',
      );
    }
    for (final entry in schema.entries) {
      _expectProviderFriendlySchema(entry.value, path: '$path.${entry.key}');
    }
  } else if (schema is Iterable) {
    var index = 0;
    for (final item in schema) {
      _expectProviderFriendlySchema(item, path: '$path[$index]');
      index += 1;
    }
  }
}

String _encodedSteps(List<AgentRunStep> steps) {
  return steps
      .map((step) => '${step.inputJson ?? ''}${step.outputJson ?? ''}')
      .join('\n');
}

AgentTableTransformResult _transformFixture(
  List<Map<String, dynamic>> operations,
) {
  final table = _transformFixtureTable();
  final parsed = parseAgentTableTransformRequest({
    'operations': operations,
  }, table.columns);
  expect(parsed.error, isNull);
  return transformAgentTable(table, parsed.request!);
}

AgentTableData _transformFixtureTable() {
  return parseAgentCsvTable(
    ' Name ,Amount,Status\n'
    ' Alice Private ,10,open\n'
    'Bob Private,20,closed\n'
    'Cara Private,,open\n'
    'Dan Private,5,open\n'
    'Dan Private,5,open\n',
  );
}

List<int> _zipBytes(Map<String, String> files) {
  final archive = Archive();
  for (final entry in files.entries) {
    archive.addFile(ArchiveFile.string(entry.key, entry.value));
  }
  return ZipEncoder().encode(archive);
}

String _zipText(Archive archive, String name) {
  final file = archive.findFile(name);
  expect(file, isNotNull);
  final content = file!.readBytes();
  expect(content, isNotNull);
  return utf8.decode(content!, allowMalformed: true);
}

List<int> _multiSheetXlsxBytes() {
  return _zipBytes({
    'xl/workbook.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<workbook xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main"
          xmlns:r="http://schemas.openxmlformats.org/officeDocument/2006/relationships">
  <sheets>
    <sheet name="Revenue" sheetId="1" r:id="rId1"/>
    <sheet name="Owners" sheetId="2" r:id="rId2"/>
  </sheets>
</workbook>
''',
    'xl/_rels/workbook.xml.rels': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<Relationships xmlns="http://schemas.openxmlformats.org/package/2006/relationships">
  <Relationship Id="rId1"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="worksheets/sheet1.xml"/>
  <Relationship Id="rId2"
                Type="http://schemas.openxmlformats.org/officeDocument/2006/relationships/worksheet"
                Target="/xl/worksheets/sheet2.xml"/>
</Relationships>
''',
    'xl/sharedStrings.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<sst xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <si><t>Region</t></si>
  <si><t>West</t></si>
  <si><t>East</t></si>
  <si><r><t>Cached </t></r><r><t>Total</t></r></si>
</sst>
''',
    'xl/worksheets/sheet1.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:C3"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="s"><v>0</v></c>
      <c r="B1" t="inlineStr"><is><t>Amount</t></is></c>
      <c r="C1" t="s"><v>3</v></c>
    </row>
    <row r="2">
      <c r="A2" t="s"><v>1</v></c>
      <c r="B2"><v>10</v></c>
      <c r="C2"><f>B2+5</f><v>15</v></c>
    </row>
    <row r="3">
      <c r="A3" t="s"><v>2</v></c>
      <c r="B3"><v>12</v></c>
      <c r="C3"><f>B3+6</f><v>18</v></c>
    </row>
  </sheetData>
</worksheet>
''',
    'xl/worksheets/sheet2.xml': '''
<?xml version="1.0" encoding="UTF-8" standalone="yes"?>
<worksheet xmlns="http://schemas.openxmlformats.org/spreadsheetml/2006/main">
  <dimension ref="A1:B2"/>
  <sheetData>
    <row r="1">
      <c r="A1" t="inlineStr"><is><t>Owner</t></is></c>
      <c r="B1" t="inlineStr"><is><t>Status</t></is></c>
    </row>
    <row r="2">
      <c r="A2" t="inlineStr"><is><t>Mina</t></is></c>
      <c r="B2" t="str"><v>Open</v></c>
    </row>
  </sheetData>
</worksheet>
''',
  });
}
