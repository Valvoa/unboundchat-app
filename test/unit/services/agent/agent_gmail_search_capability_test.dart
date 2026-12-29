// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/gmail/v1.dart' as google_gmail;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_gmail_search_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  group('AgentSearchGmailCapability', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late ConnectorMetadataItemUpserter metadataItemUpserter;
    late _FakeGmailSearchClient gmailSearchClient;
    late AgentRunRepository runRepository;
    late AgentPermissionService permissionService;
    late AgentCapabilityKernel kernel;
    late AgentRun run;

    setUp(() async {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      metadataItemUpserter = ConnectorMetadataItemUpserter(
        metadataRepository: metadataRepository,
        now: () => DateTime.utc(2026, 6, 25, 12),
      );
      gmailSearchClient = _FakeGmailSearchClient();
      runRepository = AgentRunRepository(db);
      permissionService = AgentPermissionService(runRepository);
      kernel = AgentCapabilityKernel(
        [
          AgentSearchGmailCapability(
            metadataRepository: metadataRepository,
            metadataItemUpserter: metadataItemUpserter,
            gmailSearchClient: gmailSearchClient,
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

    test(
      'definition uses connector metadata read permission and search schema',
      () {
        final definition = kernel.definitions.single;
        final tool = kernel.toolDefinitions.single['function'] as Map;
        final parameters = tool['parameters'] as Map;
        final properties = parameters['properties'] as Map;

        expect(definition.name, 'agent_connector_search_gmail');
        expect(
          definition.requiredPermissionCategory,
          AgentPermissionCategory.connectorMetadataRead,
        );
        expect(tool['name'], definition.name);
        expect(parameters['required'], ['query']);
        expect(
          properties.keys,
          containsAll([
            'query',
            'start_date',
            'end_date',
            'label_ids',
            'account_id',
            'max_results',
          ]),
        );
        expect((properties['max_results'] as Map)['maximum'], 50);
        expect((properties['label_ids'] as Map)['items'], isA<Map>());
      },
    );

    test(
      'returns structured not-connected failure without an account',
      () async {
        await grantMetadataRead();

        final result = await kernel.execute(_call(run, {'query': 'invoice'}));

        expect(result.hasError, isTrue);
        expect(result.error, 'No connected Gmail account found.');
        expect(result.data['error_type'], 'not_connected');
        expect(result.data['provider_family'], 'gmail');
        expect(result.data['missing_scope_class'], 'read');
        expect(result.data['failure_category'], 'blocked_login');
      },
    );

    test('searches Gmail and returns local thread handles only', () async {
      await grantMetadataRead();
      final account = await _seedGmailAccount(metadataRepository);
      gmailSearchClient.result = GoogleGmailSearchResult(
        hasMore: false,
        items: [
          _threadItem(
            providerItemId: 'raw-gmail-thread-secret-1',
            subject: 'Sensitive Search Subject',
            sender: 'Ada @example.test',
            snippet: 'Sensitive Gmail search snippet',
          ),
        ],
      );

      final result = await kernel.execute(
        _call(run, {
          'query': '  private acquisition\r\nplan ',
          'start_date': '2026-06-01',
          'end_date': '2026-06-24',
          'label_ids': ['INBOX', 'IMPORTANT'],
          'account_id': account.id,
          'max_results': 10,
        }),
      );

      expect(result.hasError, isFalse);
      expect(gmailSearchClient.requests, hasLength(1));
      expect(
        gmailSearchClient.requests.single.query,
        'private acquisition plan',
      );
      expect(
        gmailSearchClient.requests.single.startDate,
        DateTime.utc(2026, 6),
      );
      expect(
        gmailSearchClient.requests.single.endDate,
        DateTime.utc(2026, 6, 24),
      );
      expect(gmailSearchClient.requests.single.labelIds, {
        'INBOX',
        'IMPORTANT',
      });
      expect(gmailSearchClient.requests.single.maxResults, 11);

      expect(result.data['provider'], ConnectorProviderType.gmail.storageValue);
      expect(result.data['returned_count'], 1);
      expect(result.data['has_more'], isFalse);
      expect(result.data['selection_required'], isFalse);
      final results = (result.data['results'] as List).cast<Map>();
      expect(results.single['account_id'], account.id);
      expect(results.single['item_uuid'], isA<String>());
      expect(results.single['thread_item_uuid'], results.single['item_uuid']);
      expect(results.single['kind'], ConnectorItemKind.thread.storageValue);
      expect(results.single['subject'], 'Sensitive Search Subject');
      expect(results.single['sender_summary'], 'Ada @example.test');
      expect(results.single['labels'], ['IMPORTANT', 'INBOX']);
      expect(results.single['label_count'], 2);
      expect(results.single['message_count'], 2);
      expect(results.single['snippet'], 'Sensitive Gmail search snippet');
      expect(results.single, isNot(contains('provider_item_id')));
      expect(
        jsonEncode(result.data),
        isNot(contains('raw-gmail-thread-secret-1')),
      );
    });

    test(
      'requires explicit selection for ambiguous reply or write targets',
      () async {
        await grantMetadataRead();
        await _seedGmailAccount(metadataRepository);
        gmailSearchClient.result = GoogleGmailSearchResult(
          hasMore: false,
          items: [
            _threadItem(providerItemId: 'raw-gmail-thread-1', subject: 'One'),
            _threadItem(providerItemId: 'raw-gmail-thread-2', subject: 'Two'),
          ],
        );

        final result = await kernel.execute(
          _call(run, {'query': 'reply target', 'max_results': 10}),
        );

        expect(result.hasError, isFalse);
        expect(result.data['returned_count'], 2);
        expect(result.data['selection_required'], isTrue);
        expect(result.data['selection_guidance'], contains('thread_item_uuid'));
        final encoded = jsonEncode(result.data);
        expect(encoded, isNot(contains('draft_id')));
        expect(encoded, isNot(contains('confirmation_token')));
        expect(encoded, isNot(contains('raw-gmail-thread-1')));
        expect(encoded, isNot(contains('raw-gmail-thread-2')));
      },
    );

    test('requires selection when provider has more matches', () async {
      await grantMetadataRead();
      await _seedGmailAccount(metadataRepository);
      gmailSearchClient.result = GoogleGmailSearchResult(
        hasMore: true,
        items: [_threadItem(providerItemId: 'raw-gmail-thread-1')],
      );

      final result = await kernel.execute(
        _call(run, {'query': 'reply target', 'max_results': 1}),
      );

      expect(result.hasError, isFalse);
      expect(result.data['returned_count'], 1);
      expect(result.data['has_more'], isTrue);
      expect(result.data['selection_required'], isTrue);
    });

    test('validates query dates labels and account inputs', () async {
      await grantMetadataRead();
      await _seedGmailAccount(metadataRepository);

      expect(
        (await kernel.execute(
          _call(run, {'query': 'Bearer ya29.private'}),
        )).error,
        'Invalid Gmail search query.',
      );
      expect(
        (await kernel.execute(
          _call(run, {'query': 'ok', 'start_date': '2026-02-30'}),
        )).error,
        'Invalid Gmail search start_date.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'query': 'ok',
            'start_date': '2026-06-25',
            'end_date': '2026-06-01',
          }),
        )).error,
        'Invalid Gmail search date range.',
      );
      expect(
        (await kernel.execute(
          _call(run, {
            'query': 'ok',
            'label_ids': ['INBOX', 'bad:label'],
          }),
        )).error,
        'Invalid Gmail label filter.',
      );
      expect(
        (await kernel.execute(
          _call(run, {'query': 'ok', 'account_id': 0}),
        )).error,
        contains(r'$.account_id must be >= 1'),
      );
    });

    test(
      'does not persist or log Gmail search query or result metadata',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grantMetadataRead();
        await _seedGmailAccount(metadataRepository);
        gmailSearchClient.result = GoogleGmailSearchResult(
          hasMore: false,
          items: [
            _threadItem(
              providerItemId: 'raw-gmail-thread-private',
              subject: 'Private Subject For Audit',
              sender: 'Private Sender @example.test',
              snippet: 'Private snippet for audit',
            ),
          ],
        );

        final result = await kernel.execute(
          _call(run, {'query': 'private query for audit', 'max_results': 10}),
        );

        expect(result.hasError, isFalse);
        expect(jsonEncode(result.data), contains('Private Subject For Audit'));
        final steps = await runRepository.getSteps(run.id);
        expect(steps.single.status, AgentRunStepStatus.completed);
        final persisted = jsonEncode({
          'input': steps.single.inputJson,
          'output': steps.single.outputJson,
          'error': steps.single.errorMessage,
        });
        final logs = logLines.join('\n');

        for (final sensitive in const [
          'private query for audit',
          'Private Subject For Audit',
          'Private Sender @example.test',
          'Private snippet for audit',
          'raw-gmail-thread-private',
        ]) {
          expect(persisted, isNot(contains(sensitive)));
          expect(logs, isNot(contains(sensitive)));
        }
        expect(persisted, contains('argumentKeys'));
        expect(persisted, contains('returned_count'));
        expect(persisted, contains('selection_required'));
      },
    );

    test('returns sanitized provider errors without raw query data', () async {
      await grantMetadataRead();
      await _seedGmailAccount(metadataRepository);
      gmailSearchClient.exception = const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.scopeMissing,
      );

      final result = await kernel.execute(
        _call(run, {'query': 'private failure query'}),
      );

      expect(result.hasError, isTrue);
      expect(result.data['status'], 'failed');
      expect(result.data['error_type'], 'scope_missing');
      expect(jsonEncode(result.data), isNot(contains('private failure query')));
    });
  });
}

AgentCapabilityCall _call(AgentRun run, Map<String, dynamic> arguments) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_search_gmail',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_connector_search_gmail'},
    ),
  );
}

Future<ConnectorAccount> _seedGmailAccount(
  ConnectorMetadataRepository repository, {
  List<String> grantedScopes = const [google_gmail.GmailApi.gmailReadonlyScope],
}) {
  return repository.upsertAccount(
    accountUuid: 'gmail-account-local',
    provider: ConnectorProviderType.gmail.storageValue,
    providerAccountIdHash: 'gmail_account_hash',
    displayName: 'Gmail Account',
    grantedScopes: grantedScopes,
  );
}

ConnectorMetadataSyncItem _threadItem({
  required String providerItemId,
  String subject = 'Thread subject',
  String sender = 'Sender @example.test',
  String snippet = 'Thread snippet',
}) {
  return ConnectorMetadataSyncItem(
    kind: ConnectorItemKind.thread,
    providerItemId: providerItemId,
    title: subject,
    mimeType: 'application/vnd.google.gmail.thread',
    providerCreatedAt: DateTime.utc(2026, 6, 24, 8),
    providerUpdatedAt: DateTime.utc(2026, 6, 24, 9),
    snippet: snippet,
    stableHashSource: '$providerItemId:stable',
    versionToken: '$providerItemId-history',
    metadata: {
      'labelIds': ['IMPORTANT', 'INBOX'],
      'labelCount': 2,
      'messageCount': 2,
      'senderDisplaySummary': sender,
    },
  );
}

class _FakeGmailSearchClient implements GoogleGmailSearchClient {
  final requests = <GoogleGmailSearchRequest>[];
  GoogleGmailSearchResult result = const GoogleGmailSearchResult(
    items: [],
    hasMore: false,
  );
  ConnectorMetadataSyncException? exception;

  @override
  Future<GoogleGmailSearchResult> search(
    GoogleGmailSearchRequest request,
  ) async {
    requests.add(request);
    final pendingException = exception;
    if (pendingException != null) throw pendingException;
    return result;
  }
}
