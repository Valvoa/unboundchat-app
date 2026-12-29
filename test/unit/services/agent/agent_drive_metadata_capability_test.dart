// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/fake_connector_secure_account_store.dart';
import '../../../helpers/test_database.dart';

void main() {
  group('AgentSearchDriveMetadataCapability', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late ConnectorRepositoryImpl connectorRepository;
    late AgentRunRepository runRepository;
    late AgentPermissionService permissionService;
    late AgentCapabilityKernel kernel;
    late AgentRun run;

    setUp(() async {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      connectorRepository = ConnectorRepositoryImpl(
        db,
        metadata: metadataRepository,
        secureAccountStore: FakeConnectorSecureAccountStore(),
      );
      runRepository = AgentRunRepository(db);
      permissionService = AgentPermissionService(runRepository);
      kernel = AgentCapabilityKernel(
        [AgentSearchDriveMetadataCapability(connectorRepository)],
        runRepository: runRepository,
        permissionService: permissionService,
      );
      run = await runRepository.createRun(query: 'test', title: 'test');
    });

    tearDown(() async {
      await db.close();
    });

    Future<void> grantMetadataRead() {
      return permissionService.allowOnceForRun(
        runId: run.id,
        category: AgentPermissionCategory.connectorMetadataRead,
      );
    }

    test('definition uses connector metadata read permission', () {
      final definition = kernel.definitions.single;
      final tool = kernel.toolDefinitions.single['function'] as Map;
      final parameters = tool['parameters'] as Map;
      final mimeTypes = (parameters['properties'] as Map)['mime_types'] as Map;

      expect(definition.name, 'agent_connector_search_drive_metadata');
      expect(
        definition.requiredPermissionCategory,
        AgentPermissionCategory.connectorMetadataRead,
      );
      expect(tool['name'], definition.name);
      expect(mimeTypes['type'], 'array');
      expect(mimeTypes['items'], isA<Map>());
    });

    test('returns structured not-connected failure instead of an empty '
        'cache', () async {
      await grantMetadataRead();

      final result = await kernel.execute(_call(run, {'query': 'anything'}));

      expect(result.hasError, isTrue);
      expect(result.error, 'No connected Google Drive account found.');
      expect(result.data['error_type'], 'not_connected');
      expect(result.data['provider_family'], 'drive');
      expect(result.data['missing_scope_class'], 'read');
      expect(result.data['failure_category'], 'blocked_login');
    });

    test('returns bounded local IDs with ambiguity guidance', () async {
      await grantMetadataRead();
      await _seedDriveMetadata(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'query': 'Quarterly', 'limit': 1}),
      );

      final results = result.data['results'] as List;
      expect(result.hasError, isFalse);
      expect(results, hasLength(1));
      expect(result.data['returned_count'], 1);
      expect(result.data['has_more'], isTrue);
      expect(
        result.data['ambiguity_guidance'],
        contains('account_id and item_uuid'),
      );
      expect(results.single, containsPair('account_id', isA<int>()));
      expect(results.single, containsPair('item_uuid', isA<String>()));
      expect(results.single, isNot(contains('provider_item_id')));
      expect(jsonEncode(result.data), isNot(contains('drive-provider-file')));
      expect(jsonEncode(result.data), isNot(contains('drive-provider-folder')));
    });

    test('applies Drive MIME filters and excludes deleted items', () async {
      await grantMetadataRead();
      await _seedDriveMetadata(metadataRepository);

      final result = await kernel.execute(
        _call(run, {
          'query': 'Quarterly',
          'mime_types': ['application/pdf'],
          'limit': 10,
        }),
      );

      final results = (result.data['results'] as List).cast<Map>();
      expect(result.hasError, isFalse);
      expect(results.map((item) => item['item_uuid']), ['item-pdf']);
      expect(results.single['display_name'], 'Quarterly PDF');
      expect(results.single['kind'], ConnectorItemKind.file.storageValue);
      expect(results.single['mime_type'], 'application/pdf');
      expect(results.single['snippet'], 'Private Drive snippet');
      expect(
        results.single['snippet_source'],
        ConnectorSnippetSources.driveDescription,
      );
      expect(
        results.single['snippet_refreshed_at'],
        '2026-06-24T09:30:00.000Z',
      );
      expect(results.single['snippet_stale'], isFalse);
      expect(results.single['account_alias'], 'Drive Account');
      expect(result.data['has_more'], isFalse);
      expect(jsonEncode(result.data), isNot(contains('item-deleted')));
    });

    test('lists folders without fetching Drive content', () async {
      await grantMetadataRead();
      await _seedDriveMetadata(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'kind': 'folder', 'limit': 10}),
      );

      final results = (result.data['results'] as List).cast<Map>();
      expect(result.hasError, isFalse);
      expect(results.map((item) => item['item_uuid']), ['item-folder']);
      expect(results.single['kind'], ConnectorItemKind.folder.storageValue);
      expect(results.single['mime_type'], 'application/vnd.google-apps.folder');
    });

    test('lists a folder\'s children by parent_item_uuid', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'parent_item_uuid': 'tree-folder', 'limit': 10}),
      );

      final results = (result.data['results'] as List).cast<Map>();
      expect(result.hasError, isFalse);
      // Only the child of tree-folder — not siblings or the folder itself.
      expect(
        results.map((item) => item['item_uuid']),
        containsAll(<String>['tree-child-file', 'tree-child-subfolder']),
      );
      expect(results, hasLength(2));
      expect(result.data['parent_item_uuid'], 'tree-folder');
      expect(result.data['parent_display_name'], 'Reports');
      // A browse listing must not carry the disambiguation nudge.
      expect(result.data.containsKey('ambiguity_guidance'), isFalse);
      expect(result.data.containsKey('note'), isFalse);
    });

    test('empty folder returns a terminating note, not an error', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'parent_item_uuid': 'tree-folder-empty'}),
      );

      expect(result.hasError, isFalse);
      expect(result.data['returned_count'], 0);
      expect(result.data['parent_item_uuid'], 'tree-folder-empty');
      expect(result.data['note'], contains('no cached child items'));
    });

    test('unknown parent_item_uuid returns a terminating note', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'parent_item_uuid': 'not-a-real-folder'}),
      );

      expect(result.hasError, isFalse);
      expect(result.data['returned_count'], 0);
      expect(result.data['note'], contains('No cached Drive item matches'));
    });

    test('rejects a malformed parent_item_uuid', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'parent_item_uuid': 'bad uuid!'}),
      );

      expect(result.hasError, isTrue);
      expect(result.error, 'Invalid Drive parent_item_uuid.');
    });

    test('search results carry the resolved folder path for a nested '
        'file', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(_call(run, {'query': 'Q1'}));

      final results = (result.data['results'] as List).cast<Map>();
      final file = results.firstWhere(
        (r) => r['item_uuid'] == 'tree-child-file',
      );
      // The resolved parent folder name is surfaced (fixes the nested bug),
      // and no unreliable "My Drive" root label is prepended.
      expect(file['path_complete'], isTrue);
      expect(file['parent_display_name'], 'Reports');
      expect(file['path'], 'Reports');
      expect(file.containsKey('at_drive_root'), isFalse);
    });

    test('a parentless item makes no positive drive-root claim', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(
        _call(run, {'query': 'Reports', 'kind': 'folder'}),
      );

      final results = (result.data['results'] as List).cast<Map>();
      final folder = results.firstWhere((r) => r['item_uuid'] == 'tree-folder');
      // Parentless (could be root OR shared/orphaned): never asserts root.
      expect(folder.containsKey('at_drive_root'), isFalse);
      expect(folder['path'], isNot(contains('My Drive')));
      expect(folder['path'], contains('not confirmed'));
      expect(folder.containsKey('parent_display_name'), isFalse);
    });

    test('an item whose parent is not cached is not claimed to be at the '
        'root (the nested-folder bug)', () async {
      await grantMetadataRead();
      await _seedDriveFolderTree(metadataRepository);

      final result = await kernel.execute(_call(run, {'query': 'Unrelated'}));

      final results = (result.data['results'] as List).cast<Map>();
      final file = results.firstWhere(
        (r) => r['item_uuid'] == 'tree-other-child',
      );
      // Parent pointer exists but its folder is not cached: must NOT be
      // reported as root, and the path must be flagged incomplete.
      expect(file['path_complete'], isFalse);
      expect(file.containsKey('at_drive_root'), isFalse);
      expect(file.containsKey('parent_display_name'), isFalse);
      expect(file['path'], isNot(contains('My Drive')));
    });

    test(
      'flags a supported file as importable and a legacy .doc as not',
      () async {
        await grantMetadataRead();
        await _seedDriveMetadata(metadataRepository);

        final pdfResult = await kernel.execute(
          _call(run, {'query': 'Quarterly PDF', 'limit': 10}),
        );
        final pdf = (pdfResult.data['results'] as List).cast<Map>().firstWhere(
          (r) => r['item_uuid'] == 'item-pdf',
        );
        expect(pdf['importable'], isTrue);
        expect(pdf['fetchable'], isTrue);
        expect(pdf.containsKey('unsupported_reason'), isFalse);

        final docResult = await kernel.execute(
          _call(run, {'query': 'Contract', 'limit': 10}),
        );
        final doc = (docResult.data['results'] as List).cast<Map>().firstWhere(
          (r) => r['item_uuid'] == 'item-legacy-doc',
        );
        expect(doc['importable'], isFalse);
        expect(doc['fetchable'], isFalse);
        expect(doc['unsupported_reason'], 'legacy_office');
      },
    );

    test(
      'does not persist or log Drive names snippets or provider IDs',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grantMetadataRead();
        await _seedDriveMetadata(metadataRepository);

        final result = await kernel.execute(
          _call(run, {
            'query': 'Private Drive',
            'mime_types': ['application/pdf'],
            'limit': 10,
          }),
        );

        expect(result.hasError, isFalse);
        expect(jsonEncode(result.data), contains('Private Drive snippet'));
        final steps = await runRepository.getSteps(run.id);
        expect(steps.single.status, AgentRunStepStatus.completed);
        final persisted = jsonEncode({
          'input': steps.single.inputJson,
          'output': steps.single.outputJson,
          'error': steps.single.errorMessage,
        });
        final logs = logLines.join('\n');

        for (final sensitive in const [
          'Quarterly PDF',
          'Private Drive snippet',
          'drive-provider-file-1',
          'Private Drive',
        ]) {
          expect(persisted, isNot(contains(sensitive)));
          expect(logs, isNot(contains(sensitive)));
        }
        expect(persisted, contains('returned_count'));
        expect(persisted, contains('has_more'));
      },
    );
  });
}

/// Seeds a small Drive folder hierarchy: a "Reports" folder with a file and a
/// sub-folder child, plus a separate empty folder. Children are linked to the
/// parent via parentProviderItemId (matching the parent's own providerItemId).
Future<void> _seedDriveFolderTree(
  ConnectorMetadataRepository repository,
) async {
  final account = await repository.upsertAccount(
    accountUuid: 'account-drive-tree',
    provider: ConnectorProviderType.googleDrive.storageValue,
    providerAccountIdHash: 'drive_tree_account_hash',
    displayEmail: 'tree@example.test',
    displayName: 'Tree Account',
  );
  await repository.upsertItem(
    itemUuid: 'tree-folder',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.folder.storageValue,
    providerItemId: 'tree-folder-pid',
    providerItemIdHash: 'tree_folder_hash',
    title: 'Reports',
    mimeType: 'application/vnd.google-apps.folder',
  );
  await repository.upsertItem(
    itemUuid: 'tree-folder-empty',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.folder.storageValue,
    providerItemId: 'tree-folder-empty-pid',
    providerItemIdHash: 'tree_folder_empty_hash',
    title: 'Empty',
    mimeType: 'application/vnd.google-apps.folder',
  );
  await repository.upsertItem(
    itemUuid: 'tree-child-file',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.file.storageValue,
    providerItemId: 'tree-child-file-pid',
    providerItemIdHash: 'tree_child_file_hash',
    parentProviderItemId: 'tree-folder-pid',
    parentProviderItemIdHash: 'tree_folder_hash',
    title: 'Report Q1.pdf',
    mimeType: 'application/pdf',
  );
  await repository.upsertItem(
    itemUuid: 'tree-child-subfolder',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.folder.storageValue,
    providerItemId: 'tree-child-subfolder-pid',
    providerItemIdHash: 'tree_child_subfolder_hash',
    parentProviderItemId: 'tree-folder-pid',
    parentProviderItemIdHash: 'tree_folder_hash',
    title: 'Drafts',
    mimeType: 'application/vnd.google-apps.folder',
  );
  // A sibling under a different parent must never leak into the listing.
  await repository.upsertItem(
    itemUuid: 'tree-other-child',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.file.storageValue,
    providerItemId: 'tree-other-child-pid',
    providerItemIdHash: 'tree_other_child_hash',
    parentProviderItemId: 'tree-folder-empty-pid-different',
    parentProviderItemIdHash: 'tree_other_parent_hash',
    title: 'Unrelated.txt',
    mimeType: 'text/plain',
  );
}

AgentCapabilityCall _call(AgentRun run, Map<String, dynamic> arguments) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_search_drive_metadata',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {
        'agent_connector_search_drive_metadata',
      },
    ),
  );
}

Future<void> _seedDriveMetadata(ConnectorMetadataRepository repository) async {
  final account = await repository.upsertAccount(
    accountUuid: 'account-drive',
    provider: ConnectorProviderType.googleDrive.storageValue,
    providerAccountIdHash: 'drive_account_hash',
    displayEmail: 'drive@example.test',
    displayName: 'Drive Account',
  );
  await repository.upsertItem(
    itemUuid: 'item-pdf',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.file.storageValue,
    providerItemId: 'drive-provider-file-1',
    providerItemIdHash: 'drive_provider_file_hash_1',
    title: 'Quarterly PDF',
    mimeType: 'application/pdf',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 9),
    snippet: 'Private Drive snippet',
    metadata: const {
      ConnectorSnippetMetadataKeys.source:
          ConnectorSnippetSources.driveDescription,
      ConnectorSnippetMetadataKeys.refreshedAt: '2026-06-24T09:30:00.000Z',
      ConnectorSnippetMetadataKeys.providerUpdatedAt:
          '2026-06-24T09:00:00.000Z',
    },
  );
  await repository.upsertItem(
    itemUuid: 'item-text',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.file.storageValue,
    providerItemId: 'drive-provider-file-2',
    providerItemIdHash: 'drive_provider_file_hash_2',
    title: 'Quarterly notes',
    mimeType: 'text/plain',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 10),
    snippet: 'Other bounded snippet',
  );
  await repository.upsertItem(
    itemUuid: 'item-deleted',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.file.storageValue,
    providerItemId: 'drive-provider-file-deleted',
    providerItemIdHash: 'drive_provider_file_hash_deleted',
    title: 'Quarterly deleted',
    mimeType: 'application/pdf',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 11),
    isDeleted: true,
    deletedAt: DateTime.utc(2026, 6, 24, 12),
  );
  await repository.upsertItem(
    itemUuid: 'item-folder',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.folder.storageValue,
    providerItemId: 'drive-provider-folder-1',
    providerItemIdHash: 'drive_provider_folder_hash_1',
    title: 'Drive folder',
    mimeType: 'application/vnd.google-apps.folder',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 8),
  );
  await repository.upsertItem(
    itemUuid: 'item-legacy-doc',
    accountId: account.id,
    provider: ConnectorProviderType.googleDrive.storageValue,
    itemType: ConnectorItemKind.file.storageValue,
    providerItemId: 'drive-provider-file-legacy',
    providerItemIdHash: 'drive_provider_file_hash_legacy',
    title: 'Contract draft.doc',
    mimeType: 'application/msword',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 13),
  );
  final gmail = await repository.upsertAccount(
    accountUuid: 'account-gmail',
    provider: ConnectorProviderType.gmail.storageValue,
    providerAccountIdHash: 'gmail_account_hash',
  );
  await repository.upsertItem(
    itemUuid: 'item-gmail',
    accountId: gmail.id,
    provider: ConnectorProviderType.gmail.storageValue,
    itemType: ConnectorItemKind.message.storageValue,
    providerItemIdHash: 'gmail_message_hash',
    title: 'Quarterly Gmail message',
    mimeType: 'message/rfc822',
  );
}
