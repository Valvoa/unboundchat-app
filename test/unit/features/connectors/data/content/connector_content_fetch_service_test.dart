// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_models.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_contacts_search_client.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/projects/data/repositories/project_repository.dart';
import 'package:unboundchat/features/workspace/data/workspace_storage_paths.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../../helpers/test_database.dart';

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
  group('ConnectorContentFetchService', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late _FakeContentClient fakeClient;
    late ConnectorContentFetchService service;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      fakeClient = _FakeContentClient();
      service = ConnectorContentFetchService(
        metadataRepository: metadataRepository,
        clients: [fakeClient],
      );
    });

    tearDown(() async {
      await db.close();
    });

    test(
      'fetches text through local handles without persisting body',
      () async {
        const body =
            'Full connector body visible only to the active agent loop.';
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
          kind: ConnectorItemKind.message,
          mimeType: 'message/rfc822',
        );
        fakeClient.nextResult = ConnectorMailThreadContentResult(
          provider: ConnectorProviderType.gmail,
          body: body,
          messageCount: 1,
          byteCount: utf8.encode(body).length,
          returnedChars: body.length,
          totalChars: body.length,
          truncated: false,
        );

        final result = await service.fetchContent(
          ConnectorContentFetchRequest(
            connectorContentReadGranted: true,
            accountId: seeded.account.id,
            itemUuid: seeded.item.itemUuid,
          ),
        );

        expect(fakeClient.calls, hasLength(1));
        expect(fakeClient.calls.single.providerItemId, 'provider-message-1');
        expect(result.toAgentData()['content'], body);
        final connectorRows = await db.select(db.connectorItems).get();
        expect(jsonEncode(connectorRows), isNot(contains(body)));
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );

    test(
      'fetches persisted contact search MIME including cached rows',
      () async {
        const contact = GoogleContactMetadata(
          providerContactId: 'people/contact-1',
          displayName: 'Contact',
          emailAddresses: ['contact@example.test'],
          phoneCount: 0,
        );
        final discovered = contact.toSyncItem();
        fakeClient
          ..providerOverride = ConnectorProviderType.googleContacts
          ..supportedKindsOverride = const {ConnectorItemKind.contact}
          ..nextResult = const ConnectorContactDetailsContentResult(
            provider: ConnectorProviderType.googleContacts,
            details: 'Full contact',
            fieldCount: 1,
            byteCount: 12,
            returnedChars: 12,
            totalChars: 12,
            truncated: false,
          );
        service = ConnectorContentFetchService(
          metadataRepository: metadataRepository,
          clients: [fakeClient],
        );
        for (final mime in [
          discovered.mimeType!,
          'application/vnd.google.people.contact',
          'text/vcard',
        ]) {
          final seeded = await _seedConnectorItem(
            metadataRepository,
            provider: ConnectorProviderType.googleContacts,
            kind: ConnectorItemKind.contact,
            mimeType: mime,
          );
          expect(
            classifyConnectorMimeSupport(
              provider: ConnectorProviderType.googleContacts,
              kind: ConnectorItemKind.contact,
              mimeType: mime,
            ).fetchable,
            isTrue,
          );
          final result = await service.fetchContent(
            ConnectorContentFetchRequest(
              accountId: seeded.account.id,
              itemUuid: seeded.item.itemUuid,
              connectorContentReadGranted: true,
            ),
          );
          expect(result.toAgentData()['content'], 'Full contact');
          expect(
            fakeClient.calls.last.providerItemId,
            discovered.providerItemId,
          );
        }
      },
    );

    test('refuses to fetch without a permission attestation', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'message/rfc822',
      );

      await expectLater(
        service.fetchContent(
          ConnectorContentFetchRequest(
            connectorContentReadGranted: false,
            accountId: seeded.account.id,
            itemUuid: seeded.item.itemUuid,
          ),
        ),
        throwsA(
          isA<ConnectorContentFetchException>().having(
            (e) => e.type,
            'type',
            ConnectorContentFetchErrorType.permissionNotConfirmed,
          ),
        ),
      );
      expect(fakeClient.calls, isEmpty);
    });

    test('enforces char limits on provider results', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'message/rfc822',
      );
      fakeClient.nextResult = const ConnectorMailThreadContentResult(
        provider: ConnectorProviderType.gmail,
        body: '1234567890',
        messageCount: 1,
        byteCount: 10,
        returnedChars: 10,
        totalChars: 10,
        truncated: false,
      );

      final result = await service.fetchContent(
        ConnectorContentFetchRequest(
          connectorContentReadGranted: true,
          accountId: seeded.account.id,
          itemUuid: seeded.item.itemUuid,
          maxChars: 4,
        ),
      );

      expect(result.toAgentData()['content'], '1234');
      expect(result.truncated, isTrue);
      expect(result.returnedChars, 4);
    });

    test(
      'allows Gmail thread items through the existing content path',
      () async {
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
          kind: ConnectorItemKind.thread,
          mimeType: 'application/vnd.google.gmail.thread',
          providerItemId: 'provider-thread-1',
        );
        fakeClient.supportedKindsOverride = const {
          ConnectorItemKind.message,
          ConnectorItemKind.thread,
        };
        fakeClient.nextResult = const ConnectorMailThreadContentResult(
          provider: ConnectorProviderType.gmail,
          itemKind: ConnectorItemKind.thread,
          body: 'thread body',
          messageCount: 2,
          byteCount: 11,
          returnedChars: 11,
          totalChars: 11,
          truncated: false,
          mimeType: 'application/vnd.google.gmail.thread',
        );

        final result = await service.fetchContent(
          ConnectorContentFetchRequest(
            connectorContentReadGranted: true,
            accountId: seeded.account.id,
            itemUuid: seeded.item.itemUuid,
          ),
        );

        expect(fakeClient.calls, hasLength(1));
        expect(fakeClient.calls.single.itemKind, ConnectorItemKind.thread);
        expect(fakeClient.calls.single.providerItemId, 'provider-thread-1');
        expect(result.toAgentData()['item_kind'], 'thread');
        expect(result.toAgentData()['content'], 'thread body');
      },
    );

    test('rejects unsupported MIME before provider call', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'application/x-msdownload',
      );

      await expectLater(
        service.fetchContent(
          ConnectorContentFetchRequest(
            connectorContentReadGranted: true,
            accountId: seeded.account.id,
            itemUuid: seeded.item.itemUuid,
          ),
        ),
        throwsA(
          isA<ConnectorContentFetchException>().having(
            (error) => error.type,
            'type',
            ConnectorContentFetchErrorType.unsupportedMimeType,
          ),
        ),
      );
      expect(fakeClient.calls, isEmpty);
    });

    test('cancels before provider call', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'message/rfc822',
      );

      await expectLater(
        service.fetchContent(
          ConnectorContentFetchRequest(
            connectorContentReadGranted: true,
            accountId: seeded.account.id,
            itemUuid: seeded.item.itemUuid,
            isCancelled: () => true,
          ),
        ),
        throwsA(
          isA<ConnectorContentFetchException>().having(
            (error) => error.type,
            'type',
            ConnectorContentFetchErrorType.cancelled,
          ),
        ),
      );
      expect(fakeClient.calls, isEmpty);
    });

    test('cancels during provider fetch', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'message/rfc822',
      );
      var cancelled = false;
      fakeClient.onFetch = (request) {
        cancelled = true;
        request.cancellationToken.throwIfCancelled();
      };

      await expectLater(
        service.fetchContent(
          ConnectorContentFetchRequest(
            connectorContentReadGranted: true,
            accountId: seeded.account.id,
            itemUuid: seeded.item.itemUuid,
            isCancelled: () => cancelled,
          ),
        ),
        throwsA(
          isA<ConnectorContentFetchException>().having(
            (error) => error.type,
            'type',
            ConnectorContentFetchErrorType.cancelled,
          ),
        ),
      );
      expect(fakeClient.calls, hasLength(1));
    });

    test('returns bounded binary stream results', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.googleDrive,
        kind: ConnectorItemKind.file,
        mimeType: 'application/pdf',
      );
      final driveClient = _FakeContentClient()
        ..providerOverride = ConnectorProviderType.googleDrive
        ..supportedKindsOverride = const {ConnectorItemKind.file}
        ..nextResult = ConnectorBinaryFileContentResult(
          provider: ConnectorProviderType.googleDrive,
          itemKind: ConnectorItemKind.file,
          bytes: Uint8List.fromList([1, 2, 3, 4, 5, 6]),
          byteCount: 6,
          totalBytes: 6,
          mimeType: 'application/pdf',
          truncated: false,
        );
      final driveService = ConnectorContentFetchService(
        metadataRepository: metadataRepository,
        clients: [driveClient],
      );

      final result = await driveService.fetchContent(
        ConnectorContentFetchRequest(
          connectorContentReadGranted: true,
          accountId: seeded.account.id,
          itemUuid: seeded.item.itemUuid,
          maxBytes: 4,
        ),
      );

      expect(result, isA<ConnectorBinaryFileContentResult>());
      final binary = result as ConnectorBinaryFileContentResult;
      expect(binary.bytes, [1, 2, 3, 4]);
      expect(binary.truncated, isTrue);
      expect(await binary.openByteStream().expand((chunk) => chunk).toList(), [
        1,
        2,
        3,
        4,
      ]);
    });
  });

  group('Agent connector content capability', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late AgentRunRepository runRepository;
    late AgentPermissionService permissionService;
    late _FakeContentClient fakeClient;
    late ConnectorContentFetchService service;
    late AgentCapabilityKernel kernel;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      runRepository = AgentRunRepository(db);
      permissionService = AgentPermissionService(runRepository);
      fakeClient = _FakeContentClient();
      service = ConnectorContentFetchService(
        metadataRepository: metadataRepository,
        clients: [fakeClient],
      );
      kernel = AgentCapabilityKernel(
        [AgentFetchConnectorContentCapability(service)],
        runRepository: runRepository,
        permissionService: permissionService,
      );
    });

    tearDown(() async {
      await db.close();
    });

    test('permission denied prevents provider call', () async {
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'message/rfc822',
      );
      // connectorContentRead auto-allows by default now; pin it to ask-first
      // so the explicit denial below can apply.
      final run = await _createAskFirstRun(runRepository, const [
        AgentPermissionCategory.connectorContentRead,
      ]);
      await permissionService.denyForRun(
        runId: run.id,
        category: AgentPermissionCategory.connectorContentRead,
      );

      final result = await kernel.execute(
        _capabilityCall(run, seeded.account.id, seeded.item.itemUuid),
      );

      expect(result.hasError, isTrue);
      expect(fakeClient.calls, isEmpty);
      final steps = await runRepository.getSteps(run.id);
      expect(steps.single.status, AgentRunStepStatus.skipped);
    });

    test('allowed fetch does not persist full body in audit or logs', () async {
      const body = 'private connector mail body';
      const attachmentName = 'private-attachment-plan.pdf';
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final seeded = await _seedConnectorItem(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        mimeType: 'message/rfc822',
      );
      fakeClient.nextResult = ConnectorMailThreadContentResult(
        provider: ConnectorProviderType.gmail,
        body: body,
        messageCount: 1,
        byteCount: utf8.encode(body).length,
        returnedChars: body.length,
        totalChars: body.length,
        truncated: false,
        attachmentCount: 1,
        attachments: const [
          ConnectorAttachmentMetadata(
            fileName: attachmentName,
            mimeType: 'application/pdf',
            sizeBytes: 4096,
          ),
        ],
      );
      final run = await runRepository.createRun(query: 'test', title: 'test');
      await permissionService.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.connectorContentRead,
      );

      final result = await kernel.execute(
        _capabilityCall(run, seeded.account.id, seeded.item.itemUuid),
      );

      expect(result.hasError, isFalse);
      expect(result.data['content'], body);
      expect(result.data['attachment_count'], 1);
      expect(result.data['attachments'], [
        {
          'file_name': attachmentName,
          'mime_type': 'application/pdf',
          'size_bytes': 4096,
        },
      ]);
      final steps = await runRepository.getSteps(run.id);
      expect(steps, hasLength(1));
      expect(steps.single.status, AgentRunStepStatus.completed);
      final persistedStep = jsonEncode({
        'input': steps.single.inputJson,
        'output': steps.single.outputJson,
        'error': steps.single.errorMessage,
      });
      expect(persistedStep, isNot(contains(body)));
      expect(persistedStep, isNot(contains(attachmentName)));
      expect(persistedStep, isNot(contains('application/pdf')));
      expect(persistedStep, isNot(contains('provider-message-1')));
      expect(logLines.join('\n'), isNot(contains(body)));
      expect(logLines.join('\n'), isNot(contains(attachmentName)));
      expect(logLines.join('\n'), isNot(contains('application/pdf')));
      expect(logLines.join('\n'), isNot(contains('provider-message-1')));
      expect(await runRepository.getSources(run.id), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });
  });

  group('Agent Drive import capabilities', () {
    late Directory tempRoot;
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late AgentRunRepository runRepository;
    late AgentWorkspaceRepository workspaceRepository;
    late ProjectRepository projectRepository;
    late AgentPermissionService permissionService;
    late _FakeContentClient driveClient;
    late ConnectorContentFetchService service;
    late AgentCapabilityKernel kernel;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      tempRoot = Directory.systemTemp.createTempSync('drive_import_test_');
      AppDirectories.clearCache();
      PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      runRepository = AgentRunRepository(db);
      workspaceRepository = AgentWorkspaceRepository(db);
      projectRepository = ProjectRepository(
        db,
        // This fixture owns a synthetic root, independently of app admission.
        workspaceStorage: () async => WorkspaceStoragePaths(
          Directory(p.join(tempRoot.path, 'workspace')),
        ),
      );
      permissionService = AgentPermissionService(runRepository);
      driveClient = _FakeContentClient()
        ..providerOverride = ConnectorProviderType.googleDrive
        ..supportedKindsOverride = const {
          ConnectorItemKind.file,
          ConnectorItemKind.document,
        };
      service = ConnectorContentFetchService(
        metadataRepository: metadataRepository,
        clients: [driveClient],
      );
      kernel = AgentCapabilityKernel(
        [
          AgentImportDriveFileToWorkspaceCapability(
            service,
            workspaceRepository,
          ),
          AgentImportDriveFileToProjectCapability(service, projectRepository),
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

    Future<void> grant(AgentRun run, AgentPermissionCategory category) {
      return permissionService.allowOnceForRun(
        runId: run.id,
        category: category,
      );
    }

    test('definitions require connector read plus destination write', () {
      final workspace = kernel.definitions.singleWhere(
        (definition) =>
            definition.name == 'agent_connector_import_drive_file_to_workspace',
      );
      final project = kernel.definitions.singleWhere(
        (definition) =>
            definition.name == 'agent_connector_import_drive_file_to_project',
      );

      expect(workspace.requiredPermissionCategories, [
        AgentPermissionCategory.connectorContentRead,
        AgentPermissionCategory.workspaceArtifactWrite,
      ]);
      expect(project.requiredPermissionCategories, [
        AgentPermissionCategory.connectorContentRead,
        AgentPermissionCategory.projectVaultWrite,
      ]);
    });

    test(
      'workspace import blocks fetch when either permission is missing',
      () async {
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
          kind: ConnectorItemKind.file,
          mimeType: 'application/pdf',
          providerItemId: 'drive-provider-secret',
        );
        driveClient.nextResult = ConnectorBinaryFileContentResult(
          provider: ConnectorProviderType.googleDrive,
          itemKind: ConnectorItemKind.file,
          bytes: Uint8List.fromList([1, 2, 3]),
          byteCount: 3,
          totalBytes: 3,
          mimeType: 'application/pdf',
          fileName: 'Report',
          truncated: false,
        );
        // Both categories auto-allow by default now; pin them to ask-first so
        // each single-permission run still misses the other one.
        final writeOnlyRun = await _createAskFirstRun(runRepository, const [
          AgentPermissionCategory.connectorContentRead,
          AgentPermissionCategory.workspaceArtifactWrite,
        ]);
        await grant(
          writeOnlyRun,
          AgentPermissionCategory.workspaceArtifactWrite,
        );

        final writeOnly = await kernel.execute(
          _importWorkspaceCall(
            writeOnlyRun,
            seeded.account.id,
            seeded.item.itemUuid,
          ),
        );

        expect(writeOnly.hasError, isTrue);
        expect(driveClient.calls, isEmpty);
        expect(await workspaceRepository.getFiles(writeOnlyRun.id), isEmpty);

        final readOnlyRun = await _createAskFirstRun(runRepository, const [
          AgentPermissionCategory.connectorContentRead,
          AgentPermissionCategory.workspaceArtifactWrite,
        ]);
        await grant(readOnlyRun, AgentPermissionCategory.connectorContentRead);

        final readOnly = await kernel.execute(
          _importWorkspaceCall(
            readOnlyRun,
            seeded.account.id,
            seeded.item.itemUuid,
          ),
        );

        expect(readOnly.hasError, isTrue);
        expect(driveClient.calls, isEmpty);
        expect(await workspaceRepository.getFiles(readOnlyRun.id), isEmpty);
      },
    );

    test(
      'project import respects explicit project write denial before fetch',
      () async {
        final project = await projectRepository.createProject(name: 'Import');
        // projectVaultWrite auto-allows by default now; pin it to ask-first
        // so the explicit denial below can apply.
        final run = await runRepository.createRun(
          query: 'test',
          title: 'test',
          metadata: {
            'attachedProjectId': project.id,
            agentPermissionsMetadataKey: AgentChatSettings(
              permissionModes: {
                AgentPermissionCategory.projectVaultWrite:
                    AgentPermissionMode.askFirst,
              },
            ).toPermissionState().toJson(),
          },
        );
        await grant(run, AgentPermissionCategory.connectorContentRead);
        await permissionService.denyForRun(
          runId: run.id,
          category: AgentPermissionCategory.projectVaultWrite,
        );
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
          kind: ConnectorItemKind.file,
          mimeType: 'application/pdf',
        );

        final result = await kernel.execute(
          _importProjectCall(run, seeded.account.id, seeded.item.itemUuid),
        );

        expect(result.hasError, isTrue);
        expect(driveClient.calls, isEmpty);
        expect(await projectRepository.getFiles(project.id), isEmpty);
      },
    );

    test(
      'imports Drive binary to workspace without leaking content to audit',
      () async {
        const privateContent = 'raw private drive content';
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await runRepository.createRun(query: 'test', title: 'test');
        await grant(run, AgentPermissionCategory.connectorContentRead);
        await grant(run, AgentPermissionCategory.workspaceArtifactWrite);
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
          kind: ConnectorItemKind.file,
          mimeType: 'application/pdf',
          providerItemId: 'drive-provider-secret',
          title: 'Private Drive Name',
          snippet: 'Drive snippet secret',
        );
        driveClient.nextResult = ConnectorBinaryFileContentResult(
          provider: ConnectorProviderType.googleDrive,
          itemKind: ConnectorItemKind.file,
          bytes: Uint8List.fromList(utf8.encode(privateContent)),
          byteCount: privateContent.length,
          totalBytes: privateContent.length,
          mimeType: 'application/pdf',
          fileName: 'Private Drive Name',
          truncated: false,
        );

        final result = await kernel.execute(
          _importWorkspaceCall(run, seeded.account.id, seeded.item.itemUuid),
        );

        expect(result.hasError, isFalse);
        expect(result.data['file_name'], 'Private Drive Name.pdf');
        final files = await workspaceRepository.getFiles(run.id);
        expect(files, hasLength(1));
        final stored = files.single;
        expect(
          await File(stored.filePath).readAsBytes(),
          utf8.encode(privateContent),
        );
        expect(
          await workspaceRepository.isPathInsideWorkspace(
            await workspaceRepository.workspaceDirectory(run.syncId!),
            stored.filePath,
          ),
          isTrue,
        );
        final metadata = workspaceRepository.decodeMetadata(stored.metadata);
        expect(metadata['provider'], 'drive');
        expect(metadata['account_id'], seeded.account.id);
        expect(metadata['item_uuid'], seeded.item.itemUuid);
        expect(metadata['byte_count'], privateContent.length);
        expect(metadata['truncated'], isFalse);
        expect(stored.metadata, isNot(contains('drive-provider-secret')));
        expect(stored.metadata, isNot(contains('Drive snippet secret')));
        expect(stored.metadata, isNot(contains(tempRoot.path)));

        final steps = await runRepository.getSteps(run.id);
        final persistedStep = jsonEncode({
          'input': steps.single.inputJson,
          'output': steps.single.outputJson,
          'error': steps.single.errorMessage,
        });
        for (final sensitive in const [
          privateContent,
          'drive-provider-secret',
          'Drive snippet secret',
          'https://drive.google.com/file?id=secret',
        ]) {
          expect(persistedStep, isNot(contains(sensitive)));
          expect(logLines.join('\n'), isNot(contains(sensitive)));
        }
        expect(persistedStep, isNot(contains(tempRoot.path)));
      },
    );

    test(
      'imports exported Google sheet bytes to project with CSV name',
      () async {
        final project = await projectRepository.createProject(name: 'Import');
        final run = await runRepository.createRun(
          query: 'test',
          title: 'test',
          metadata: {'attachedProjectId': project.id},
        );
        await grant(run, AgentPermissionCategory.connectorContentRead);
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
          kind: ConnectorItemKind.document,
          mimeType: 'application/vnd.google-apps.spreadsheet',
        );
        driveClient.nextResult = ConnectorBinaryFileContentResult(
          provider: ConnectorProviderType.googleDrive,
          itemKind: ConnectorItemKind.document,
          bytes: Uint8List.fromList(utf8.encode('a,b\n1,2')),
          byteCount: 7,
          totalBytes: 7,
          mimeType: 'text/csv',
          fileName: 'Sheet export',
          truncated: false,
        );

        final result = await kernel.execute(
          _importProjectCall(run, seeded.account.id, seeded.item.itemUuid),
        );

        expect(result.hasError, isFalse);
        expect(result.data['file_name'], 'Sheet export.csv');
        final files = await projectRepository.getFiles(project.id);
        expect(files, hasLength(1));
        final file = files.single;
        expect(file.fileName, 'Sheet export.csv');
        expect(file.mimeType, 'text/csv');
        expect(file.currentRevision, 1);
        expect(file.extractedText, 'a,b\n1,2');
        expect(
          await projectRepository.isPathInside(
            await AppDirectories.getProjectVaultsDirectory(
              identity: const LocalDataIdentity.guest(),
            ),
            file.filePath,
          ),
          isTrue,
        );
        final metadata = projectRepository.decodeMetadata(file.metadata);
        expect(metadata['provider'], 'drive');
        expect(metadata['item_uuid'], seeded.item.itemUuid);
        expect(metadata['mime_type'], 'text/csv');
        expect(metadata['truncated'], isFalse);
        final revisions = await projectRepository.getFileRevisions(
          projectId: project.id,
          fileId: file.id,
        );
        expect(revisions.single.metadata, file.metadata);
      },
    );

    test(
      'truncated Drive import fails without persisted workspace file',
      () async {
        final run = await runRepository.createRun(query: 'test', title: 'test');
        await grant(run, AgentPermissionCategory.connectorContentRead);
        await grant(run, AgentPermissionCategory.workspaceArtifactWrite);
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
          kind: ConnectorItemKind.file,
          mimeType: 'application/pdf',
        );
        driveClient.nextResult = ConnectorBinaryFileContentResult(
          provider: ConnectorProviderType.googleDrive,
          itemKind: ConnectorItemKind.file,
          bytes: Uint8List.fromList([1, 2, 3]),
          byteCount: 3,
          totalBytes: 30,
          mimeType: 'application/pdf',
          fileName: 'Large report.pdf',
          truncated: true,
        );

        final result = await kernel.execute(
          _importWorkspaceCall(run, seeded.account.id, seeded.item.itemUuid),
        );

        expect(result.hasError, isTrue);
        expect(result.data['error_type'], 'truncated_content');
        expect(await workspaceRepository.getFiles(run.id), isEmpty);
      },
    );

    test(
      'unsupported Drive MIME fails clearly without provider call',
      () async {
        final run = await runRepository.createRun(query: 'test', title: 'test');
        await grant(run, AgentPermissionCategory.connectorContentRead);
        await grant(run, AgentPermissionCategory.workspaceArtifactWrite);
        final seeded = await _seedConnectorItem(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
          kind: ConnectorItemKind.document,
          mimeType: 'application/vnd.google-apps.form',
        );

        final result = await kernel.execute(
          _importWorkspaceCall(run, seeded.account.id, seeded.item.itemUuid),
        );

        expect(result.hasError, isTrue);
        expect(result.data['error_type'], 'unsupported_mime_type');
        expect(driveClient.calls, isEmpty);
        expect(await workspaceRepository.getFiles(run.id), isEmpty);
      },
    );
  });
}

AgentCapabilityCall _capabilityCall(
  AgentRun run,
  int accountId,
  String itemUuid,
) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_fetch_content',
    arguments: {'account_id': accountId, 'item_uuid': itemUuid},
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_connector_fetch_content'},
    ),
  );
}

AgentCapabilityCall _importWorkspaceCall(
  AgentRun run,
  int accountId,
  String itemUuid, {
  String? fileName,
}) {
  final arguments = <String, dynamic>{
    'account_id': accountId,
    'item_uuid': itemUuid,
  };
  if (fileName != null) arguments['file_name'] = fileName;
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_import_drive_file_to_workspace',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {
        'agent_connector_import_drive_file_to_workspace',
      },
    ),
  );
}

AgentCapabilityCall _importProjectCall(
  AgentRun run,
  int accountId,
  String itemUuid, {
  String? fileName,
}) {
  final arguments = <String, dynamic>{
    'account_id': accountId,
    'item_uuid': itemUuid,
  };
  if (fileName != null) arguments['file_name'] = fileName;
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_import_drive_file_to_project',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {
        'agent_connector_import_drive_file_to_project',
      },
    ),
  );
}

Future<_SeededConnector> _seedConnectorItem(
  ConnectorMetadataRepository repository, {
  required ConnectorProviderType provider,
  required ConnectorItemKind kind,
  required String mimeType,
  String? itemUuid,
  String? providerItemId,
  String title = 'Connector item',
  String snippet = 'Metadata snippet',
}) async {
  final account = await repository.upsertAccount(
    accountUuid: 'account-${provider.storageValue}',
    provider: provider.storageValue,
    providerAccountIdHash: '${provider.storageValue}_account_hash',
    grantedScopes: const ['scope.read'],
  );
  final item = await repository.upsertItem(
    itemUuid: itemUuid ?? 'item-${provider.storageValue}-${kind.storageValue}',
    accountId: account.id,
    provider: provider.storageValue,
    itemType: kind.storageValue,
    providerItemIdHash: '${provider.storageValue}_${kind.storageValue}_hash',
    providerItemId:
        providerItemId ??
        (provider == ConnectorProviderType.googleContacts
            ? 'people/contact-1'
            : 'provider-${kind.storageValue}-1'),
    threadProviderItemId: kind == ConnectorItemKind.message
        ? 'thread-message-1'
        : null,
    title: title,
    mimeType: mimeType,
    snippet: snippet,
  );
  return _SeededConnector(account: account, item: item);
}

class _SeededConnector {
  const _SeededConnector({required this.account, required this.item});

  final ConnectorAccount account;
  final ConnectorItem item;
}

class _FakeContentClient implements ConnectorContentProviderClient {
  ConnectorProviderType providerOverride = ConnectorProviderType.gmail;
  Set<ConnectorItemKind> supportedKindsOverride = const {
    ConnectorItemKind.message,
  };
  ConnectorContentFetchResult? nextResult;
  void Function(ConnectorContentProviderRequest request)? onFetch;
  final calls = <ConnectorContentProviderRequest>[];

  @override
  ConnectorProviderType get provider => providerOverride;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => supportedKindsOverride;

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) async {
    calls.add(request);
    onFetch?.call(request);
    final result = nextResult;
    if (result != null) return result;
    return const ConnectorMailThreadContentResult(
      provider: ConnectorProviderType.gmail,
      body: 'default body',
      messageCount: 1,
      byteCount: 12,
      returnedChars: 12,
      totalChars: 12,
      truncated: false,
    );
  }
}

/// Creates a run whose metadata pins [categories] to ask-first so tests can
/// exercise denial/confirmation flows now that those categories auto-allow
/// by default.
Future<AgentRun> _createAskFirstRun(
  AgentRunRepository runRepository,
  List<AgentPermissionCategory> categories,
) async {
  final run = await runRepository.createRun(query: 'test', title: 'test');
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
  return runRepository.getRun(run.id);
}
