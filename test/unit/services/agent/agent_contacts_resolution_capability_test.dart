// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:googleapis/people/v1.dart' as google_people;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';
import 'package:unboundchat/features/agent/domain/agent_capability.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/google/google_contact_recipient_resolver.dart';
import 'package:unboundchat/features/connectors/data/google/google_connector_contacts_search_client.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_item_upserter.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/agent/agent_capability_kernel.dart';
import 'package:unboundchat/services/agent/agent_permission_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  group('AgentResolveContactRecipientsCapability', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late ConnectorMetadataItemUpserter metadataItemUpserter;
    late _FakeContactsSearchClient contactsSearchClient;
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
      contactsSearchClient = _FakeContactsSearchClient();
      runRepository = AgentRunRepository(db);
      permissionService = AgentPermissionService(runRepository);
      kernel = AgentCapabilityKernel(
        [
          AgentResolveContactRecipientsCapability(
            GoogleContactRecipientResolver(
              metadataRepository: metadataRepository,
              metadataItemUpserter: metadataItemUpserter,
              contactsSearchClient: contactsSearchClient,
            ),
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
      final properties = parameters['properties'] as Map;

      expect(definition.name, 'agent_connector_resolve_recipients');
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
          'purpose',
          'account_id',
          'max_results',
          'selected_contact_item_uuid',
          'selected_email',
        ]),
      );
      expect((properties['max_results'] as Map)['maximum'], 30);
      expect((properties['purpose'] as Map)['enum'], contains('email_to'));
    });

    test(
      'resolves a single contact to one email and stores bounded metadata',
      () async {
        await grantMetadataRead();
        final account = await _seedContactsAccount(metadataRepository);
        contactsSearchClient.result = GoogleContactsSearchResult(
          hasMore: false,
          contacts: [
            _contact(
              providerContactId: 'people/contact-secret-1',
              displayName: 'Private Contact',
              emails: ['private.contact@example.com'],
              phoneCount: 2,
            ),
          ],
        );

        final result = await kernel.execute(
          _call(run, {
            'query': '  private\r\ncontact ',
            'purpose': 'email_to',
            'account_id': account.id,
            'max_results': 10,
          }),
        );

        expect(result.hasError, isFalse);
        expect(contactsSearchClient.requests, hasLength(1));
        expect(contactsSearchClient.requests.single.query, 'private contact');
        expect(contactsSearchClient.requests.single.maxResults, 11);
        expect(
          result.data['provider'],
          ConnectorProviderType.googleContacts.storageValue,
        );
        expect(result.data['purpose'], 'email_to');
        expect(result.data['returned_count'], 1);
        expect(result.data['contact_count'], 1);
        expect(result.data['email_alias_count'], 1);
        expect(result.data['phone_count'], 2);
        expect(result.data['selection_required'], isFalse);
        expect(result.data['resolved_count'], 1);
        expect(result.data['resolved_email'], 'private.contact@example.com');
        final candidates = (result.data['results'] as List).cast<Map>();
        expect(candidates.single['account_id'], account.id);
        expect(candidates.single['item_uuid'], isA<String>());
        expect(
          candidates.single['contact_item_uuid'],
          candidates.single['item_uuid'],
        );
        expect(
          candidates.single['kind'],
          ConnectorItemKind.contact.storageValue,
        );
        expect(candidates.single['display_name'], 'Private Contact');
        expect(candidates.single['email_aliases'], [
          'private.contact@example.com',
        ]);
        expect(candidates.single['phone_count'], 2);
        expect(candidates.single, isNot(contains('provider_contact_id')));
        expect(
          jsonEncode(result.data),
          isNot(contains('people/contact-secret-1')),
        );

        final stored = await metadataRepository.listItems(
          accountId: account.id,
          itemType: ConnectorItemKind.contact.storageValue,
        );
        expect(stored, hasLength(1));
        final storedMetadata = jsonDecode(stored.single.metadata!) as Map;
        expect(stored.single.providerItemId, 'people/contact-secret-1');
        expect(stored.single.title, 'Private Contact');
        expect(stored.single.snippet, isNull);
        expect(storedMetadata['emailAliases'], ['private.contact@example.com']);
        expect(storedMetadata['phoneCount'], 2);
      },
    );

    test(
      'requires explicit selection for ambiguous contacts and aliases',
      () async {
        await grantMetadataRead();
        await _seedContactsAccount(metadataRepository);
        contactsSearchClient.result = GoogleContactsSearchResult(
          hasMore: false,
          contacts: [
            _contact(
              providerContactId: 'people/contact-secret-1',
              displayName: 'Ada',
              emails: ['ada.primary@example.com', 'ada.work@example.com'],
            ),
            _contact(
              providerContactId: 'people/contact-secret-2',
              displayName: 'Ada Team',
              emails: ['team@example.com'],
            ),
          ],
        );

        final ambiguous = await kernel.execute(
          _call(run, {'query': 'ada', 'max_results': 10}),
        );

        expect(ambiguous.hasError, isFalse);
        expect(ambiguous.data['returned_count'], 2);
        expect(ambiguous.data['resolved_count'], 0);
        expect(ambiguous.data['selection_required'], isTrue);
        expect(
          ambiguous.data['selection_guidance'],
          contains('contact_item_uuid'),
        );
        final firstCandidate = ((ambiguous.data['results'] as List)
            .cast<Map>()
            .first);

        final selected = await kernel.execute(
          _call(run, {
            'query': 'ada',
            'selected_contact_item_uuid': firstCandidate['contact_item_uuid'],
            'selected_email': 'ada.work@example.com',
          }),
        );

        expect(selected.hasError, isFalse);
        expect(selected.data['selection_required'], isFalse);
        expect(selected.data['resolved_count'], 1);
        expect(selected.data['resolved_email'], 'ada.work@example.com');
        expect(
          selected.data['selected_contact_item_uuid'],
          firstCandidate['contact_item_uuid'],
        );
      },
    );

    test(
      'truncated candidates require selection even with one retained result',
      () async {
        await grantMetadataRead();
        await _seedContactsAccount(metadataRepository);
        contactsSearchClient.result = GoogleContactsSearchResult(
          hasMore: false,
          contacts: [
            _contact(
              providerContactId: 'people/one',
              displayName: 'One',
              emails: ['one@example.com'],
            ),
            _contact(
              providerContactId: 'people/two',
              displayName: 'Two',
              emails: ['two@example.com'],
            ),
          ],
        );
        final result = await kernel.execute(
          _call(run, {'query': 'person', 'max_results': 1}),
        );
        expect(result.hasError, isFalse);
        expect(result.data['has_more'], isTrue);
        expect(result.data['resolved_count'], 0);
        expect(result.data['selection_required'], isTrue);
        final candidate = (result.data['results'] as List).single as Map;
        final selected = await kernel.execute(
          _call(run, {
            'query': 'person',
            'max_results': 1,
            'selected_contact_item_uuid': candidate['contact_item_uuid'],
            'selected_email': 'one@example.com',
          }),
        );
        expect(selected.data['resolved_email'], 'one@example.com');
      },
    );

    for (final selection in [
      {
        'selected_contact_item_uuid': 'stale',
        'selected_email': 'one@example.com',
      },
      {'selected_contact_item_uuid': 'stale'},
      {'selected_email': 'one@example.com'},
    ]) {
      test(
        'rejects unmatched or incomplete explicit selection $selection',
        () async {
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          await grantMetadataRead();
          await _seedContactsAccount(metadataRepository);
          contactsSearchClient.result = GoogleContactsSearchResult(
            hasMore: false,
            contacts: [
              _contact(
                providerContactId: 'people/one',
                displayName: 'One',
                emails: ['one@example.com'],
              ),
            ],
          );
          final result = await kernel.execute(
            _call(run, {'query': 'person', ...selection}),
          );
          expect(result.hasError, isTrue);
          expect(result.data['resolved_email'], isNull);
          expect(result.data['error_type'], 'validation_error');
          expect(
            logs.join(),
            contains('connector_metadata_sync_validation_failed'),
          );
          expect(logs.join(), isNot(contains('one@example.com')));
        },
      );
    }

    test('validates query purpose account and selected email inputs', () async {
      await grantMetadataRead();
      await _seedContactsAccount(metadataRepository);

      expect(
        (await kernel.execute(
          _call(run, {'query': 'Bearer ya29.private'}),
        )).error,
        'Invalid Contacts search query.',
      );
      expect(
        (await kernel.execute(
          _call(run, {'query': 'ok', 'purpose': 'send'}),
        )).error,
        contains(r'$.purpose must be one of'),
      );
      expect(
        (await kernel.execute(
          _call(run, {'query': 'ok', 'account_id': 0}),
        )).error,
        contains(r'$.account_id must be >= 1'),
      );
      expect(
        (await kernel.execute(
          _call(run, {'query': 'ok', 'selected_email': 'not email'}),
        )).error,
        'Invalid Contacts selected_email.',
      );
    });

    test('returns no-account failure without provider calls', () async {
      await grantMetadataRead();

      final result = await kernel.execute(_call(run, {'query': 'person'}));

      expect(result.hasError, isTrue);
      expect(
        result.error,
        'No connected Google Contacts account found: not_connected.',
      );
      expect(result.data['error_type'], 'not_connected');
      expect(result.data['provider_family'], 'contacts');
      expect(result.data['missing_scope_class'], 'read');
      expect(contactsSearchClient.requests, isEmpty);
    });

    test(
      'does not persist or log contact names emails or provider ids in audit',
      () async {
        final logLines = <String>[];
        AppLogger.instance.installSessionSink(logLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await grantMetadataRead();
        await _seedContactsAccount(metadataRepository);
        contactsSearchClient.result = GoogleContactsSearchResult(
          hasMore: false,
          contacts: [
            _contact(
              providerContactId: 'people/audit-contact-secret',
              displayName: 'Audit Contact Name',
              emails: ['audit.contact@example.com'],
            ),
          ],
        );

        final result = await kernel.execute(
          _call(run, {'query': 'audit contact'}),
        );

        expect(result.hasError, isFalse);
        expect(jsonEncode(result.data), contains('Audit Contact Name'));
        final steps = await runRepository.getSteps(run.id);
        expect(steps.single.status, AgentRunStepStatus.completed);
        final persisted = jsonEncode({
          'input': steps.single.inputJson,
          'output': steps.single.outputJson,
          'error': steps.single.errorMessage,
        });
        final logs = logLines.join('\n');

        for (final sensitive in const [
          'audit contact',
          'Audit Contact Name',
          'audit.contact@example.com',
          'people/audit-contact-secret',
        ]) {
          expect(persisted, isNot(contains(sensitive)));
          expect(logs, isNot(contains(sensitive)));
        }
        expect(persisted, contains('contact_count'));
        expect(persisted, contains('email_alias_count'));
        expect(persisted, contains('resolved_count'));
      },
    );

    test('phone-only candidate carries phone_numbers without primary_email or '
        'raw phone digits in audit', () async {
      final logLines = <String>[];
      AppLogger.instance.installSessionSink(logLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await grantMetadataRead();
      await _seedContactsAccount(metadataRepository);
      const phoneOnlyNumber = '+1 555-777-8888';
      contactsSearchClient.result = GoogleContactsSearchResult(
        hasMore: false,
        contacts: [
          _contact(
            providerContactId: 'people/phone-only-secret',
            displayName: 'Phone Only Contact',
            emails: const [],
            phoneCount: 1,
            phoneNumbers: const [phoneOnlyNumber],
          ),
        ],
      );

      final result = await kernel.execute(
        _call(run, {'query': 'phone only contact'}),
      );

      expect(result.hasError, isFalse);
      final candidate = ((result.data['results'] as List).cast<Map>().single);
      expect(candidate['phone_numbers'], [phoneOnlyNumber]);
      expect(candidate.containsKey('primary_email'), isFalse);
      expect(candidate['email_aliases'], isEmpty);
      // The capability result itself is the tool response handed back to
      // the model, so it legitimately carries the phone number.
      expect(jsonEncode(result.data), contains(phoneOnlyNumber));

      final steps = await runRepository.getSteps(run.id);
      final persisted = jsonEncode({
        'input': steps.single.inputJson,
        'output': steps.single.outputJson,
        'error': steps.single.errorMessage,
      });
      final logs = logLines.join('\n');
      expect(persisted, isNot(contains(phoneOnlyNumber)));
      expect(logs, isNot(contains(phoneOnlyNumber)));
    });

    test('returns sanitized provider errors without contact data', () async {
      await grantMetadataRead();
      await _seedContactsAccount(metadataRepository);
      contactsSearchClient.exception = const ConnectorMetadataSyncException(
        ConnectorMetadataSyncErrorType.scopeMissing,
      );

      final result = await kernel.execute(
        _call(run, {'query': 'private contact failure'}),
      );

      expect(result.hasError, isTrue);
      expect(result.data['status'], 'failed');
      expect(result.data['error_type'], 'scope_missing');
      expect(
        jsonEncode(result.data),
        isNot(contains('private contact failure')),
      );
    });
  });
}

AgentCapabilityCall _call(AgentRun run, Map<String, dynamic> arguments) {
  return AgentCapabilityCall(
    run: run,
    name: 'agent_connector_resolve_recipients',
    arguments: arguments,
    executionScope: AgentCapabilityExecutionScope(
      runtimeTier: AgentCapabilityTier.agent,
      advertisedCapabilityNames: const {'agent_connector_resolve_recipients'},
    ),
  );
}

Future<ConnectorAccount> _seedContactsAccount(
  ConnectorMetadataRepository repository, {
  List<String> grantedScopes = const [
    google_people.PeopleServiceApi.contactsReadonlyScope,
  ],
}) {
  return repository.upsertAccount(
    accountUuid: 'contacts-account-local',
    provider: ConnectorProviderType.googleContacts.storageValue,
    providerAccountIdHash: 'contacts_account_hash',
    displayName: 'Contacts Account',
    grantedScopes: grantedScopes,
  );
}

GoogleContactMetadata _contact({
  required String providerContactId,
  required String displayName,
  required List<String> emails,
  int phoneCount = 0,
  List<String> phoneNumbers = const [],
}) {
  return GoogleContactMetadata(
    providerContactId: providerContactId,
    displayName: displayName,
    emailAddresses: emails,
    phoneCount: phoneCount,
    phoneNumbers: phoneNumbers,
    updatedAt: DateTime.utc(2026, 6, 24, 9),
    sourceTypes: const ['CONTACT'],
  );
}

class _FakeContactsSearchClient implements GoogleContactsSearchClient {
  final requests = <GoogleContactsSearchRequest>[];
  GoogleContactsSearchResult result = const GoogleContactsSearchResult(
    contacts: [],
    hasMore: false,
  );
  ConnectorMetadataSyncException? exception;

  @override
  Future<GoogleContactsSearchResult> search(
    GoogleContactsSearchRequest request,
  ) async {
    requests.add(request);
    final pendingException = exception;
    if (pendingException != null) throw pendingException;
    return result;
  }
}
