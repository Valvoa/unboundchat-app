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
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/fake_connector_secure_account_store.dart';
import '../../../helpers/test_database.dart';

void main() {
  group('AgentListGmailInboxCapability', () {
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
        [
          AgentListGmailInboxCapability(
            connectorRepository,
            metadataRepository,
          ),
        ],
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
      final mode = (parameters['properties'] as Map)['mode'] as Map;
      final labels = (parameters['properties'] as Map)['label_ids'] as Map;

      expect(definition.name, 'agent_connector_list_gmail_inbox');
      expect(
        definition.requiredPermissionCategory,
        AgentPermissionCategory.connectorMetadataRead,
      );
      expect(tool['name'], definition.name);
      expect(mode['enum'], ['messages', 'threads']);
      expect(labels['type'], 'array');
      expect(labels['items'], isA<Map>());
    });

    test('returns structured not-connected failure instead of an empty '
        'inbox', () async {
      await grantMetadataRead();

      final result = await kernel.execute(_call(run, {'mode': 'messages'}));

      expect(result.hasError, isTrue);
      expect(result.error, 'No connected Gmail account found.');
      expect(result.data['error_type'], 'not_connected');
      expect(result.data['provider_family'], 'gmail');
      expect(result.data['missing_scope_class'], 'read');
      expect(result.data['failure_category'], 'blocked_login');
    });

    test('lists cached inbox messages with local identifiers only', () async {
      await grantMetadataRead();
      await _seedGmailMetadata(metadataRepository);

      final result = await kernel.execute(
        _call(run, {
          'mode': 'messages',
          'label_ids': ['UNREAD'],
          'limit': 10,
        }),
      );

      expect(result.hasError, isFalse);
      expect(result.data['provider'], ConnectorProviderType.gmail.storageValue);
      expect(result.data['mode'], 'messages');
      expect(result.data['returned_count'], 1);
      expect(result.data['has_more'], isFalse);
      final results = (result.data['results'] as List).cast<Map>();
      expect(results.single['item_uuid'], 'gmail-message-local-1');
      expect(results.single['message_item_uuid'], 'gmail-message-local-1');
      expect(results.single['thread_item_uuid'], 'gmail-thread-local-1');
      expect(results.single['kind'], ConnectorItemKind.message.storageValue);
      expect(results.single['subject'], 'Sensitive Inbox Subject');
      expect(results.single['sender_summary'], 'Alice @example.test');
      expect(results.single['timestamp'], '2026-06-24T09:00:00.000Z');
      expect(results.single['labels'], ['INBOX', 'UNREAD']);
      expect(results.single['label_count'], 2);
      expect(results.single['snippet'], 'Sensitive bounded snippet');
      expect(results.single, isNot(contains('provider_item_id')));
      expect(results.single, isNot(contains('providerItemId')));
      expect(jsonEncode(result.data), isNot(contains('raw-gmail-message-1')));
      expect(jsonEncode(result.data), isNot(contains('raw-gmail-thread-1')));
    });

    test('lists cached inbox threads with label filters', () async {
      await grantMetadataRead();
      await _seedGmailMetadata(metadataRepository);

      final result = await kernel.execute(
        _call(run, {
          'mode': 'threads',
          'label_ids': ['IMPORTANT'],
          'limit': 10,
        }),
      );

      expect(result.hasError, isFalse);
      final results = (result.data['results'] as List).cast<Map>();
      expect(results, hasLength(1));
      expect(results.single['item_uuid'], 'gmail-thread-local-1');
      expect(results.single['thread_item_uuid'], 'gmail-thread-local-1');
      expect(results.single['kind'], ConnectorItemKind.thread.storageValue);
      expect(results.single['subject'], 'Sensitive Thread Subject');
      expect(results.single['message_count'], 2);
      expect(results.single['labels'], ['IMPORTANT', 'INBOX']);
      expect(jsonEncode(result.data), isNot(contains('raw-gmail-thread-1')));
    });

    test('rejects unsafe Gmail label filters', () async {
      await grantMetadataRead();

      final result = await kernel.execute(
        _call(run, {
          'mode': 'messages',
          'label_ids': ['INBOX', 'https://example.test/?blocked=value'],
        }),
      );

      expect(result.hasError, isTrue);
      expect(result.error, 'Invalid Gmail label filter.');
    });

    test('reports sync_status failed with the cursor error type when the '
        'cache is empty and the metadata cursor recorded an error', () async {
      await grantMetadataRead();
      final account = await metadataRepository.upsertAccount(
        accountUuid: 'gmail-account-empty-failed',
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: 'gmail_account_hash_failed',
        displayName: 'Gmail Account',
      );
      await metadataRepository.upsertCursor(
        accountId: account.id,
        provider: ConnectorProviderType.gmail.storageValue,
        itemType: ConnectorItemKind.message.storageValue,
        cursorKind: connectorMetadataCursorKind,
        status: ConnectorCursorStatuses.error,
        errorType: 'api_disabled',
      );

      final result = await kernel.execute(_call(run, {'mode': 'messages'}));

      expect(result.hasError, isFalse);
      expect(result.data['returned_count'], 0);
      expect(result.data['sync_status'], 'failed');
      expect(result.data['sync_error_type'], 'api_disabled');
      expect(result.data['sync_hint'], isA<String>());
      expect(result.data['sync_hint'] as String, isNotEmpty);
    });

    test('reports sync_status never_synced when the cache is empty and no '
        'metadata cursor exists yet', () async {
      await grantMetadataRead();
      await metadataRepository.upsertAccount(
        accountUuid: 'gmail-account-empty-never-synced',
        provider: ConnectorProviderType.gmail.storageValue,
        providerAccountIdHash: 'gmail_account_hash_never_synced',
        displayName: 'Gmail Account',
      );

      final result = await kernel.execute(_call(run, {'mode': 'messages'}));

      expect(result.hasError, isFalse);
      expect(result.data['returned_count'], 0);
      expect(result.data['sync_status'], 'never_synced');
      expect(result.data, isNot(contains('sync_error_type')));
      expect(result.data['sync_hint'], isA<String>());
      expect(result.data['sync_hint'] as String, isNotEmpty);
    });

    test('does not add sync_status fields to the happy path when cached '
        'results are non-empty', () async {
      await grantMetadataRead();
      await _seedGmailMetadata(metadataRepository);

      final result = await kernel.execute(_call(run, {'mode': 'messages'}));

      expect(result.hasError, isFalse);
      expect(result.data['returned_count'], greaterThan(0));
      expect(result.data, isNot(contains('sync_status')));
      expect(result.data, isNot(contains('sync_error_type')));
      expect(result.data, isNot(contains('sync_hint')));
    });

    test(
      'does not persist or log Gmail subjects senders snippets or raw IDs',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grantMetadataRead();
        await _seedGmailMetadata(metadataRepository);

        final result = await kernel.execute(
          _call(run, {'mode': 'messages', 'limit': 10}),
        );

        expect(result.hasError, isFalse);
        expect(jsonEncode(result.data), contains('Sensitive Inbox Subject'));
        expect(jsonEncode(result.data), contains('Sensitive bounded snippet'));
        final steps = await runRepository.getSteps(run.id);
        expect(steps.single.status, AgentRunStepStatus.completed);
        final persisted = jsonEncode({
          'input': steps.single.inputJson,
          'output': steps.single.outputJson,
          'error': steps.single.errorMessage,
        });
        final logs = logLines.join('\n');

        for (final sensitive in const [
          'Sensitive Inbox Subject',
          'Sensitive Thread Subject',
          'Alice @example.test',
          'Sensitive bounded snippet',
          'raw-gmail-message-1',
          'raw-gmail-thread-1',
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

AgentCapabilityCall _call(AgentRun run, Map<String, dynamic> arguments) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_list_gmail_inbox',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_connector_list_gmail_inbox'},
    ),
  );
}

Future<void> _seedGmailMetadata(ConnectorMetadataRepository repository) async {
  final account = await repository.upsertAccount(
    accountUuid: 'gmail-account-local',
    provider: ConnectorProviderType.gmail.storageValue,
    providerAccountIdHash: 'gmail_account_hash',
    displayName: 'Gmail Account',
  );
  await repository.upsertItem(
    itemUuid: 'gmail-thread-local-1',
    accountId: account.id,
    provider: ConnectorProviderType.gmail.storageValue,
    itemType: ConnectorItemKind.thread.storageValue,
    providerItemId: 'raw-gmail-thread-1',
    providerItemIdHash: 'gmail_thread_hash_1',
    title: 'Sensitive Thread Subject',
    mimeType: 'application/vnd.google.gmail.thread',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 10),
    snippet: 'Sensitive thread snippet',
    metadata: const {
      'labelIds': ['IMPORTANT', 'INBOX'],
      'labelCount': 2,
      'messageCount': 2,
      'senderDisplaySummary': 'Bob @example.test',
      ConnectorSnippetMetadataKeys.source:
          ConnectorSnippetSources.providerMetadata,
      ConnectorSnippetMetadataKeys.refreshedAt: '2026-06-24T10:30:00.000Z',
      ConnectorSnippetMetadataKeys.providerUpdatedAt:
          '2026-06-24T10:00:00.000Z',
    },
  );
  await repository.upsertItem(
    itemUuid: 'gmail-message-local-1',
    accountId: account.id,
    provider: ConnectorProviderType.gmail.storageValue,
    itemType: ConnectorItemKind.message.storageValue,
    providerItemId: 'raw-gmail-message-1',
    providerItemIdHash: 'gmail_message_hash_1',
    threadProviderItemId: 'raw-gmail-thread-1',
    threadProviderItemIdHash: 'gmail_thread_link_hash_1',
    title: 'Sensitive Inbox Subject',
    mimeType: 'message/rfc822',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 9),
    snippet: 'Sensitive bounded snippet',
    metadata: const {
      'labelIds': ['INBOX', 'UNREAD'],
      'labelCount': 2,
      'senderDisplaySummary': 'Alice @example.test',
      ConnectorSnippetMetadataKeys.source:
          ConnectorSnippetSources.providerMetadata,
      ConnectorSnippetMetadataKeys.refreshedAt: '2026-06-24T09:30:00.000Z',
      ConnectorSnippetMetadataKeys.providerUpdatedAt:
          '2026-06-24T09:00:00.000Z',
    },
  );
  await repository.upsertItem(
    itemUuid: 'gmail-message-local-archived',
    accountId: account.id,
    provider: ConnectorProviderType.gmail.storageValue,
    itemType: ConnectorItemKind.message.storageValue,
    providerItemId: 'raw-gmail-message-archived',
    providerItemIdHash: 'gmail_message_hash_archived',
    title: 'Archived Subject',
    mimeType: 'message/rfc822',
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 8),
    metadata: const {
      'labelIds': ['SENT'],
      'labelCount': 1,
      'senderDisplaySummary': 'Archived @example.test',
    },
  );
}
