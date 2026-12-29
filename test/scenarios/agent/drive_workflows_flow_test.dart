// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_workspace_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_chat_settings.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_models.dart';
import 'package:unboundchat/features/connectors/data/content/connector_content_fetch_service.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_drive_write_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../helpers/fake_connector_secure_account_store.dart';
import '../../helpers/test_database.dart';

void main() {
  group('Drive-backed agent workflow scenarios', () {
    late _DriveScenarioContext context;

    setUp(() {
      TestWidgetsFlutterBinding.ensureInitialized();
      context = _DriveScenarioContext.create();
    });

    tearDown(() async {
      await context.dispose();
    });

    test(
      'search returns local Drive identifiers without provider handles',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final seeded = await context.seedDriveItem(
          title: 'Drive report',
          providerItemId: _rawProviderId,
        );
        final run = await context.createRun();
        await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
        final kernel = AgentCapabilityKernel(
          [AgentSearchDriveMetadataCapability(context.connectorRepository)],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_connector_search_drive_metadata',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {'query': 'Drive', 'limit': 10},
          ),
        );

        expect(result.hasError, isFalse);
        final results = (result.data['results'] as List).cast<Map>();
        expect(results, hasLength(1));
        expect(results.single['account_id'], seeded.account.id);
        expect(results.single['item_uuid'], seeded.item.itemUuid);
        expect(results.single, isNot(contains('provider_item_id')));
        expect(jsonEncode(result.data), isNot(contains(_rawProviderId)));
        await context.expectAuditAndLogsExclude([
          _rawProviderId,
          'private connector body',
        ], logs);
      },
    );

    test(
      'imports Drive content into workspace with sanitized provenance',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final seeded = await context.seedDriveItem(
          title: 'Drive import',
          providerItemId: _rawProviderId,
        );
        context.contentClient.nextResult = ConnectorBinaryFileContentResult(
          provider: ConnectorProviderType.googleDrive,
          itemKind: ConnectorItemKind.file,
          bytes: Uint8List.fromList(utf8.encode(_privateDriveContent)),
          byteCount: utf8.encode(_privateDriveContent).length,
          totalBytes: utf8.encode(_privateDriveContent).length,
          mimeType: 'text/plain',
          fileName: 'drive-import.txt',
          truncated: false,
        );
        final run = await context.createRun();
        await context.grant(run, AgentPermissionCategory.connectorContentRead);
        await context.grant(
          run,
          AgentPermissionCategory.workspaceArtifactWrite,
        );
        final kernel = AgentCapabilityKernel(
          [
            AgentImportDriveFileToWorkspaceCapability(
              context.contentService,
              context.workspaceRepository,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_connector_import_drive_file_to_workspace',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {
              'account_id': seeded.account.id,
              'item_uuid': seeded.item.itemUuid,
            },
          ),
        );

        expect(result.hasError, isFalse);
        expect(context.contentClient.calls, hasLength(1));
        final files = await context.workspaceRepository.getFiles(run.id);
        expect(files, hasLength(1));
        final metadata = context.workspaceRepository.decodeMetadata(
          files.single.metadata,
        );
        expect(
          metadata['provider'],
          ConnectorProviderType.googleDrive.storageValue,
        );
        expect(metadata['item_uuid'], seeded.item.itemUuid);
        expect(files.single.metadata, isNot(contains(_rawProviderId)));
        expect(files.single.metadata, isNot(contains(context.tempRoot.path)));
        await context.expectAuditAndLogsExclude([
          _rawProviderId,
          _privateDriveContent,
          context.tempRoot.path,
        ], logs);
      },
    );

    test(
      'summarizes imported Drive content without persisted raw audit',
      () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await context.createRun();
        await context.grant(run, AgentPermissionCategory.workspaceContentRead);
        final file = await context.workspaceRepository.addFileFromBytes(
          run: run,
          fileName: 'drive-summary.txt',
          bytes: utf8.encode(_privateDriveContent),
          mimeType: 'text/plain',
          metadata: const {
            'provider': 'drive',
            'import_source': 'connector',
            'import_kind': 'drive_file',
            'content_kind': 'binary_file',
            'item_uuid': 'drive-item-summary',
            'byte_count': 64,
            'truncated': false,
          },
        );
        final kernel = AgentCapabilityKernel(
          [AgentSummarizeDocumentCapability(context.workspaceRepository)],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );

        final result = await kernel.execute(
          AgentCapabilityCall(
            run: run,
            name: 'agent_workspace_summarize_document',
            executionScope: kernel.executionScopeForTier(
              AgentCapabilityTier.agent,
            ),
            arguments: {
              'file_id': file.id.toString(),
              'max_excerpt_chars': 200,
            },
          ),
        );

        expect(result.hasError, isFalse);
        expect(result.data['supported'], isTrue);
        final summary = result.data['summary'] as Map;
        expect(summary['word_count'], greaterThan(0));
        await context.expectAuditAndLogsExclude([
          _privateDriveContent,
          context.tempRoot.path,
        ], logs);
      },
    );

    test('export to Drive creates draft without provider mutation', () async {
      final run = await context.createRun();
      await context.grant(run, AgentPermissionCategory.workspaceContentRead);
      await context.grant(run, AgentPermissionCategory.connectorExternalWrite);
      final artifact = await context.workspaceRepository.createArtifact(
        run: run,
        fileName: 'export.md',
        content: '# Export\n\nReady.',
        mimeType: 'text/markdown',
        metadata: const {'artifactType': 'markdown', 'generatedBy': 'scenario'},
      );
      final kernel = AgentCapabilityKernel(
        [
          AgentDraftDriveUploadCapability(
            context.runRepository,
            context.workspaceRepository,
            context.writeClient,
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );

      final result = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_draft_drive_upload',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {
            'account_id': 1,
            'file_id': artifact.id.toString(),
            'drive_file_name': 'export.md',
          },
        ),
      );

      expect(result.hasError, isFalse);
      expect(result.data['status'], 'pending_confirmation');
      expect(context.writeClient.uploadCalls, 0);
      expect(context.writeClient.validateUploadCalls, 1);
      final updated = await context.runRepository.getRun(run.id);
      expect(updated.metadata, contains('agentExternalActionDrafts'));
    });

    for (final replacement in ['stored_bytes', 'revision', 'unchanged']) {
      test('confirmed Drive upload binds $replacement', () async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final run = await context.runRepository.createRun(
          query: 'export',
          title: 'export',
          metadata: {
            agentPermissionsMetadataKey: AgentChatSettings(
              autonomy: AgentAutonomyMode.semiAutonomous,
            ).toPermissionState().toJson(),
          },
        );
        await context.grant(run, AgentPermissionCategory.workspaceContentRead);
        await context.grant(
          run,
          AgentPermissionCategory.connectorExternalWrite,
        );
        final artifact = await context.workspaceRepository.createArtifact(
          run: run,
          fileName: 'export.txt',
          content: 'public-canary',
          mimeType: 'text/plain',
        );
        final kernel = AgentCapabilityKernel(
          [
            AgentDraftDriveUploadCapability(
              context.runRepository,
              context.workspaceRepository,
              context.writeClient,
            ),
            AgentExecuteDriveUploadCapability(
              context.runRepository,
              context.workspaceRepository,
              context.writeClient,
            ),
          ],
          runRepository: context.runRepository,
          permissionService: context.permissionService,
        );
        final args = <String, dynamic>{
          'account_id': 1,
          'file_id': artifact.id.toString(),
        };
        AgentCapabilityCall call(String name, Map<String, dynamic> arguments) =>
            AgentCapabilityCall(
              run: run,
              name: name,
              arguments: arguments,
              executionScope: kernel.executionScopeForTier(
                AgentCapabilityTier.agent,
              ),
            );
        final draft = await kernel.execute(
          call('agent_connector_draft_drive_upload', args),
        );
        expect(draft.hasError, isFalse);
        final confirmation = await context.runRepository
            .confirmExternalActionDraft(
              runId: run.id,
              draftId: draft.data['draft_id'] as String,
              confirmationToken: draft.data['confirmation_token'] as String,
            );
        expect(confirmation.applied, isTrue);
        if (replacement == 'stored_bytes') {
          // Bypass metadata/revision updates to prove the digest itself fences bytes.
          await File(artifact.filePath).writeAsString('secret-canary');
        } else if (replacement == 'revision') {
          await context.workspaceRepository.updateArtifactContent(
            runId: run.id,
            fileId: artifact.id,
            content: 'public-canary',
          );
        }
        final execute = call('agent_connector_execute_drive_upload', {
          ...args,
          'draft_id': draft.data['draft_id'],
          'confirmation_token': draft.data['confirmation_token'],
        });
        final result = await kernel.execute(execute);
        if (replacement == 'unchanged') {
          expect(result.hasError, isFalse);
          expect(context.writeClient.uploadCalls, 1);
          final replay = await kernel.execute(execute);
          expect(replay.hasError, isTrue);
          expect(context.writeClient.uploadCalls, 1);
        } else {
          expect(result.hasError, isTrue);
          expect(context.writeClient.uploadCalls, 0);
          expect(
            logs.join('\n'),
            contains('event=agent.capability_execution.failed'),
          );
        }
        expect(logs.join('\n'), isNot(contains('secret-canary')));
      });
    }

    test('unconfirmed Drive upload share and delete are blocked', () async {
      final run = await context.createRun();
      await context.grant(run, AgentPermissionCategory.workspaceContentRead);
      await context.grant(run, AgentPermissionCategory.connectorMetadataRead);
      await context.grant(run, AgentPermissionCategory.connectorExternalWrite);
      final artifact = await context.workspaceRepository.createArtifact(
        run: run,
        fileName: 'blocked-export.md',
        content: '# Blocked\n\nPending confirmation.',
        mimeType: 'text/markdown',
        metadata: const {'artifactType': 'markdown', 'generatedBy': 'scenario'},
      );
      final kernel = AgentCapabilityKernel(
        [
          AgentDraftDriveUploadCapability(
            context.runRepository,
            context.workspaceRepository,
            context.writeClient,
          ),
          AgentExecuteDriveUploadCapability(
            context.runRepository,
            context.workspaceRepository,
            context.writeClient,
          ),
          AgentDraftDriveShareCapability(
            context.runRepository,
            context.writeClient,
          ),
          AgentExecuteDriveShareCapability(
            context.runRepository,
            context.writeClient,
          ),
          AgentDraftDriveDeleteCapability(
            context.runRepository,
            context.writeClient,
          ),
          AgentExecuteDriveDeleteCapability(
            context.runRepository,
            context.writeClient,
          ),
        ],
        runRepository: context.runRepository,
        permissionService: context.permissionService,
      );

      final uploadArgs = {
        'account_id': 1,
        'file_id': artifact.id.toString(),
        'drive_file_name': 'blocked-export.md',
      };
      final uploadDraft = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_draft_drive_upload',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: uploadArgs,
        ),
      );
      final blockedUpload = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_execute_drive_upload',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {
            ...uploadArgs,
            'draft_id': uploadDraft.data['draft_id'],
            'confirmation_token': uploadDraft.data['confirmation_token'],
          },
        ),
      );

      final shareArgs = {
        'account_id': 1,
        'item_uuid': 'drive-item-local',
        'share_type': 'user',
        'role': 'reader',
        'recipient_email': 'reviewer@example.test',
        'send_notification_email': false,
      };
      final shareDraft = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_draft_drive_share',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: shareArgs,
        ),
      );
      final blockedShare = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_execute_drive_share',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {
            ...shareArgs,
            'draft_id': shareDraft.data['draft_id'],
            'confirmation_token': shareDraft.data['confirmation_token'],
          },
        ),
      );

      final deleteArgs = {
        'account_id': 1,
        'item_uuid': 'drive-item-local',
        'delete_mode': 'trash',
      };
      final deleteDraft = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_draft_drive_delete',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: deleteArgs,
        ),
      );
      final blockedDelete = await kernel.execute(
        AgentCapabilityCall(
          run: run,
          name: 'agent_connector_execute_drive_delete',
          executionScope: kernel.executionScopeForTier(
            AgentCapabilityTier.agent,
          ),
          arguments: {
            ...deleteArgs,
            'draft_id': deleteDraft.data['draft_id'],
            'confirmation_token': deleteDraft.data['confirmation_token'],
          },
        ),
      );

      expect(blockedUpload.hasError, isTrue);
      expect(blockedShare.hasError, isTrue);
      expect(blockedDelete.hasError, isTrue);
      expect(blockedUpload.data['error_type'], 'external_action_invalidStatus');
      expect(blockedShare.data['error_type'], 'external_action_invalidStatus');
      expect(blockedDelete.data['error_type'], 'external_action_invalidStatus');
      expect(context.writeClient.uploadCalls, 0);
      expect(context.writeClient.shareCalls, 0);
      expect(context.writeClient.deleteCalls, 0);
    });
  });
}

const _rawProviderId = 'raw-drive-provider-secret-id';
const _privateDriveContent = 'PRIVATE DRIVE BODY\n\nDecision alpha\nRisk beta';

class _DriveScenarioContext {
  _DriveScenarioContext._({
    required this.tempRoot,
    required this.db,
    required this.metadataRepository,
    required this.connectorRepository,
    required this.runRepository,
    required this.workspaceRepository,
    required this.permissionService,
    required this.contentClient,
    required this.contentService,
    required this.writeClient,
  });

  final Directory tempRoot;
  final AppDatabase db;
  final ConnectorMetadataRepository metadataRepository;
  final ConnectorRepositoryImpl connectorRepository;
  final AgentRunRepository runRepository;
  final AgentWorkspaceRepository workspaceRepository;
  final AgentPermissionService permissionService;
  final _FakeDriveContentClient contentClient;
  final ConnectorContentFetchService contentService;
  final _RecordingDriveWriteClient writeClient;

  static _DriveScenarioContext create() {
    final tempRoot = Directory.systemTemp.createTempSync(
      'drive_workflow_scenario_',
    );
    AppDirectories.clearCache();
    PathProviderPlatform.instance = _FakePathProviderPlatform(tempRoot.path);
    final db = createTestDatabase();
    final metadataRepository = ConnectorMetadataRepository(db);
    final connectorRepository = ConnectorRepositoryImpl(
      db,
      metadata: metadataRepository,
      secureAccountStore: FakeConnectorSecureAccountStore(),
    );
    final runRepository = AgentRunRepository(db);
    final workspaceRepository = AgentWorkspaceRepository(db);
    final permissionService = AgentPermissionService(runRepository);
    final contentClient = _FakeDriveContentClient();
    final contentService = ConnectorContentFetchService(
      metadataRepository: metadataRepository,
      clients: [contentClient],
    );
    return _DriveScenarioContext._(
      tempRoot: tempRoot,
      db: db,
      metadataRepository: metadataRepository,
      connectorRepository: connectorRepository,
      runRepository: runRepository,
      workspaceRepository: workspaceRepository,
      permissionService: permissionService,
      contentClient: contentClient,
      contentService: contentService,
      writeClient: _RecordingDriveWriteClient(),
    );
  }

  Future<AgentRun> createRun() {
    return runRepository.createRun(
      query: 'Agent request (24 bytes)',
      title: 'Drive workflow',
      runType: 'agent_orchestrator',
    );
  }

  Future<void> grant(AgentRun run, AgentPermissionCategory category) {
    return permissionService.allowOnceForRun(runId: run.id, category: category);
  }

  Future<_SeededDriveItem> seedDriveItem({
    required String title,
    required String providerItemId,
  }) async {
    final account = await metadataRepository.upsertAccount(
      accountUuid: 'drive-account-local',
      provider: ConnectorProviderType.googleDrive.storageValue,
      providerAccountIdHash: 'drive-account-hash',
      displayName: 'Drive account',
      grantedScopes: const ['scope.drive.metadata', 'scope.drive.read'],
    );
    final item = await metadataRepository.upsertItem(
      itemUuid: 'drive-item-local',
      accountId: account.id,
      provider: ConnectorProviderType.googleDrive.storageValue,
      itemType: ConnectorItemKind.file.storageValue,
      providerItemId: providerItemId,
      providerItemIdHash: 'drive-item-hash',
      title: title,
      mimeType: 'text/plain',
      providerUpdatedAt: DateTime.utc(2026, 6, 25, 10),
    );
    return _SeededDriveItem(account: account, item: item);
  }

  Future<void> expectAuditAndLogsExclude(
    List<String> sensitiveValues,
    List<String> logs,
  ) async {
    final steps = await runRepository.getSteps((await _lastRun()).id);
    final persisted = jsonEncode(
      steps
          .map(
            (step) => {
              'input': step.inputJson,
              'output': step.outputJson,
              'error': step.errorMessage,
            },
          )
          .toList(growable: false),
    );
    final logText = logs.join('\n');
    for (final value in sensitiveValues) {
      expect(persisted, isNot(contains(value)));
      expect(logText, isNot(contains(value)));
    }
  }

  Future<AgentRun> _lastRun() async {
    final runs = await db.select(db.agentRuns).get();
    return runs.reduce((left, right) => left.id > right.id ? left : right);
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

class _SeededDriveItem {
  const _SeededDriveItem({required this.account, required this.item});

  final ConnectorAccount account;
  final ConnectorItem item;
}

class _FakeDriveContentClient implements ConnectorContentProviderClient {
  ConnectorContentFetchResult? nextResult;
  final calls = <ConnectorContentProviderRequest>[];

  @override
  ConnectorProviderType get provider => ConnectorProviderType.googleDrive;

  @override
  Set<ConnectorItemKind> get supportedItemKinds => const {
    ConnectorItemKind.file,
    ConnectorItemKind.document,
  };

  @override
  Future<ConnectorContentFetchResult> fetchContent(
    ConnectorContentProviderRequest request,
  ) async {
    calls.add(request);
    final result = nextResult;
    if (result != null) return result;
    return const ConnectorTextContentResult(
      provider: ConnectorProviderType.googleDrive,
      itemKind: ConnectorItemKind.file,
      text: 'private connector body',
      byteCount: 22,
      returnedChars: 22,
      totalChars: 22,
      truncated: false,
      mimeType: 'text/plain',
    );
  }
}

class _RecordingDriveWriteClient implements DriveWriteClient {
  int validateUploadCalls = 0;
  int uploadCalls = 0;
  int shareCalls = 0;
  int deleteCalls = 0;

  @override
  Future<DriveWriteValidationResult> validateUpload(
    DriveUploadRequest request,
  ) async {
    validateUploadCalls += 1;
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> upload(
    DriveUploadRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    uploadCalls += 1;
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_upload',
    });
  }

  @override
  Future<DriveWriteValidationResult> validateShare(
    DriveShareRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> share(
    DriveShareRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    shareCalls += 1;
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_share',
    });
  }

  @override
  Future<DriveWriteValidationResult> validateMove(
    DriveMoveRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> move(
    DriveMoveRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_move',
    });
  }

  @override
  Future<DriveWriteValidationResult> validateDelete(
    DriveDeleteRequest request,
  ) async {
    return const DriveWriteValidationResult.ok();
  }

  @override
  Future<DriveWriteResult> delete(
    DriveDeleteRequest request, {
    bool Function()? isCancelled,
    Future<void>? cancellationSignal,
  }) async {
    deleteCalls += 1;
    return DriveWriteResult.ok(const {
      'status': 'executed',
      'action_type': 'drive_trash',
    });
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
