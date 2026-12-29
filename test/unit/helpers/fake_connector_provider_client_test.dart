// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_external_action_draft.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import '../../helpers/connectors/fake_connector_fixtures.dart';
import '../../helpers/connectors/fake_connector_metadata_seed.dart';
import '../../helpers/connectors/fake_connector_provider_client.dart';
import '../../helpers/fake_connector_secure_account_store.dart';
import '../../helpers/test_database.dart';

void main() {
  group('Fake connector fixtures', () {
    test('are deterministic and privacy-safe', () {
      expect(FakeConnectorProviderId.values.map((provider) => provider.value), [
        'gmail',
        'drive',
        'calendar',
        'contacts',
      ]);
      expect(
        FakeConnectorProviderId.gmail.providerType,
        ConnectorProviderType.gmail,
      );
      expect(
        FakeConnectorProviderId.drive.providerType,
        ConnectorProviderType.googleDrive,
      );
      expect(
        FakeConnectorProviderId.calendar.providerType,
        ConnectorProviderType.googleCalendar,
      );
      expect(
        FakeConnectorProviderId.contacts.providerType,
        ConnectorProviderType.googleContacts,
      );
      expect(FakeConnectorFixtures.items.map((item) => item.itemId), [
        'fixture-gmail-message-alpha',
        'fixture-gmail-message-beta',
        'fixture-drive-file-alpha',
        'fixture-drive-folder-alpha',
        'fixture-calendar-event-alpha',
        'fixture-contacts-entry-alpha',
      ]);

      _expectPrivacySafeStrings(FakeConnectorFixtures.privacyAuditStrings());
    });
  });

  group('InMemoryFakeConnectorProviderClient', () {
    test(
      'authenticates fixture accounts with production provider enums',
      () async {
        final client = InMemoryFakeConnectorProviderClient();

        final gmail = await client.authenticate(
          const FakeConnectorAuthenticateRequest(
            providerId: FakeConnectorProviderId.gmail,
          ),
        );
        final calendar = await client.authenticate(
          const FakeConnectorAuthenticateRequest(
            providerId: FakeConnectorProviderId.calendar,
          ),
        );

        expect(gmail.status, ConnectorAccountStatus.connected);
        expect(gmail.providerType, ConnectorProviderType.gmail);
        expect(
          gmail.permissionCategory,
          AgentPermissionCategory.connectorMetadataRead,
        );
        expect(calendar.providerType, ConnectorProviderType.googleCalendar);
        expect(client.capturedCalls.map((call) => call.operation), [
          FakeConnectorProviderOperation.authenticate,
          FakeConnectorProviderOperation.authenticate,
        ]);
      },
    );

    test('lists and searches safe metadata fields in fixture order', () async {
      final client = InMemoryFakeConnectorProviderClient();

      final listed = await client.listMetadata(
        const FakeConnectorMetadataListRequest(
          providerId: FakeConnectorProviderId.gmail,
          limit: 1,
        ),
      );
      final metadataMatch = await client.searchMetadata(
        const FakeConnectorMetadataSearchRequest(
          providerId: FakeConnectorProviderId.drive,
          query: 'DRAFT',
        ),
      );
      final contentOnlyPhrase = await client.searchMetadata(
        const FakeConnectorMetadataSearchRequest(
          providerId: FakeConnectorProviderId.gmail,
          query: 'Planning notes are placeholders',
        ),
      );

      expect(listed.map((item) => item.itemId), [
        'fixture-gmail-message-alpha',
      ]);
      expect(
        listed.single.permissionCategory,
        AgentPermissionCategory.connectorMetadataRead,
      );
      expect(metadataMatch.map((item) => item.itemId), [
        'fixture-drive-file-alpha',
      ]);
      expect(contentOnlyPhrase, isEmpty);
      expect(
        client.capturedCalls[0].operation,
        FakeConnectorProviderOperation.listMetadata,
      );
      expect(client.capturedCalls[0].providerId, FakeConnectorProviderId.gmail);
      expect(client.capturedCalls[0].limit, 1);
      expect(client.capturedCalls[1].query, 'DRAFT');
    });

    test(
      'fetches bounded synthetic content without capturing the body',
      () async {
        final client = InMemoryFakeConnectorProviderClient();

        final result = await client.fetchContent(
          const FakeConnectorContentFetchRequest(
            providerId: FakeConnectorProviderId.gmail,
            accountId: 'fixture-gmail-account-alpha',
            itemId: 'fixture-gmail-message-alpha',
            maxChars: 32,
          ),
        );

        expect(result.returnedChars, 32);
        expect(result.content.length, 32);
        expect(result.totalChars, greaterThan(result.returnedChars));
        expect(result.truncated, isTrue);
        expect(
          result.permissionCategory,
          AgentPermissionCategory.connectorContentRead,
        );
        expect(
          client.capturedCalls.single.operation,
          FakeConnectorProviderOperation.fetchContent,
        );
        expect(
          client.capturedCalls.single.itemId,
          'fixture-gmail-message-alpha',
        );
        expect(client.capturedCalls.single.limit, 32);
        expect(
          client.capturedCalls.join(' '),
          isNot(contains('Planning notes are placeholders')),
        );
      },
    );

    test(
      'supports one-shot failures and latency hooks without sleeping',
      () async {
        final requestedDelays = <Duration>[];
        final client = InMemoryFakeConnectorProviderClient(
          operationLatencies: const {
            FakeConnectorProviderOperation.listMetadata: Duration(
              milliseconds: 25,
            ),
          },
          latencyHook: (operation, requestedDelay) {
            requestedDelays.add(requestedDelay);
          },
        );
        client.failNext(FakeConnectorProviderOperation.listMetadata);

        await expectLater(
          client.listMetadata(
            const FakeConnectorMetadataListRequest(
              providerId: FakeConnectorProviderId.gmail,
            ),
          ),
          throwsA(isA<FakeConnectorProviderException>()),
        );
        final next = await client.listMetadata(
          const FakeConnectorMetadataListRequest(
            providerId: FakeConnectorProviderId.gmail,
          ),
        );

        expect(next, isNotEmpty);
        expect(requestedDelays, [
          const Duration(milliseconds: 25),
          const Duration(milliseconds: 25),
        ]);
        expect(client.capturedCalls, hasLength(2));
      },
    );

    test('executes external actions only after guard approval', () async {
      final client = InMemoryFakeConnectorProviderClient();
      final now = DateTime.utc(2026, 6, 23, 12);
      final draftResult = await client.draftExternalAction(
        FakeConnectorExternalActionDraftRequest(
          providerId: FakeConnectorProviderId.gmail,
          accountId: 'fixture-gmail-account-alpha',
          actionType: AgentExternalActionType.emailProviderDraftCreate,
          targetSummary: 'Fixture Draft Target',
          sanitizedPayloadSummary: 'Sanitized draft summary only',
          riskLevel: AgentExternalActionRiskLevel.medium,
          now: now,
        ),
      );

      final unconfirmed = await client.executeExternalAction(
        FakeConnectorExternalActionExecutionRequest(
          providerId: FakeConnectorProviderId.gmail,
          accountId: 'fixture-gmail-account-alpha',
          draftId: draftResult.draft.id,
          confirmationToken: draftResult.draft.confirmationToken,
          actionType: AgentExternalActionType.emailProviderDraftCreate,
          now: now.add(const Duration(minutes: 2)),
        ),
      );
      final confirmed = client.confirmDraft(
        draftResult.draft.id,
        decidedAt: now.add(const Duration(minutes: 3)),
      );
      final providerMismatch = await client.executeExternalAction(
        FakeConnectorExternalActionExecutionRequest(
          providerId: FakeConnectorProviderId.drive,
          draftId: confirmed.id,
          confirmationToken: confirmed.confirmationToken,
          actionType: AgentExternalActionType.emailProviderDraftCreate,
          now: now.add(const Duration(minutes: 4)),
        ),
      );
      final executed = await client.executeExternalAction(
        FakeConnectorExternalActionExecutionRequest(
          providerId: FakeConnectorProviderId.gmail,
          accountId: 'fixture-gmail-account-alpha',
          draftId: confirmed.id,
          confirmationToken: confirmed.confirmationToken,
          actionType: AgentExternalActionType.emailProviderDraftCreate,
          now: now.add(const Duration(minutes: 5)),
        ),
      );

      expect(
        draftResult.permissionCategory,
        AgentPermissionCategory.connectorExternalWrite,
      );
      expect(draftResult.draft.status, AgentExternalActionDraftStatus.pending);
      expect(unconfirmed.executed, isFalse);
      expect(
        unconfirmed.guardResult.status,
        AgentExternalActionDraftGuardStatus.notConfirmed,
      );
      expect(providerMismatch.executed, isFalse);
      expect(
        providerMismatch.guardResult.status,
        AgentExternalActionDraftGuardStatus.providerMismatch,
      );
      expect(executed.executed, isTrue);
      expect(executed.draft!.status, AgentExternalActionDraftStatus.executed);
      expect(client.capturedCalls.last.draftId, confirmed.id);
      expect(
        client.capturedCalls.join(' '),
        isNot(contains(confirmed.confirmationToken)),
      );
      expect(
        client.capturedCalls.join(' '),
        isNot(contains('Sanitized draft summary only')),
      );
    });
  });

  group('seedFakeConnectorMetadata', () {
    late AppDatabase db;
    late ConnectorMetadataRepository repository;
    late FakeConnectorSecureAccountStore secureAccountStore;

    setUp(() {
      db = createTestDatabase();
      repository = ConnectorMetadataRepository(db);
      secureAccountStore = FakeConnectorSecureAccountStore();
    });

    tearDown(() async {
      await db.close();
    });

    test('seeds Gmail and Drive metadata with hashed identities', () async {
      final result = await seedFakeConnectorMetadata(
        metadataRepository: repository,
        secureAccountStore: secureAccountStore,
        saveSyntheticSessions: true,
      );

      expect(result.accountsByFixtureId.keys, [
        'fixture-gmail-account-alpha',
        'fixture-drive-account-alpha',
      ]);
      expect(result.itemsByFixtureId.keys, [
        'fixture-gmail-message-alpha',
        'fixture-gmail-message-beta',
        'fixture-drive-file-alpha',
        'fixture-drive-folder-alpha',
      ]);
      expect(
        result.accountsByFixtureId,
        isNot(contains('fixture-calendar-account-alpha')),
      );
      expect(
        result.accountsByFixtureId,
        isNot(contains('fixture-contacts-account-alpha')),
      );

      final rawAccounts = await db.select(db.connectorAccounts).get();
      final rawItems = await db.select(db.connectorItems).get();
      expect(rawAccounts, hasLength(2));
      expect(rawItems, hasLength(4));

      for (final account in FakeConnectorFixtures.accounts.where(
        (account) => result.accountsByFixtureId.containsKey(account.accountId),
      )) {
        final row = result.accountsByFixtureId[account.accountId]!;
        final expectedHash = fakeConnectorFixtureHash('account', [
          account.providerId.value,
          account.accountId,
        ]);
        expect(row.providerAccountIdHash, expectedHash);
        expect(_isSha256(row.providerAccountIdHash), isTrue);
        expect(row.providerAccountIdHash, isNot(contains(account.accountId)));
        expect(
          row.providerAccountIdHash,
          isNot(contains(account.providerId.value)),
        );
      }

      for (final item in rawItems) {
        expect(_isSha256(item.providerItemIdHash), isTrue);
        expect(item.providerItemId, isNull);
        expect(item.stableHash, isNotNull);
        expect(_isSha256(item.stableHash!), isTrue);
      }

      final driftDump = jsonEncode({
        'accounts': rawAccounts
            .map(
              (account) => {
                'provider': account.provider,
                'displayName': account.displayName,
                'providerAccountIdHash': account.providerAccountIdHash,
                'metadata': account.metadata,
              },
            )
            .toList(),
        'items': rawItems
            .map(
              (item) => {
                'provider': item.provider,
                'providerItemId': item.providerItemId,
                'providerItemIdHash': item.providerItemIdHash,
                'stableHash': item.stableHash,
                'metadata': item.metadata,
              },
            )
            .toList(),
      });
      expect(driftDump, isNot(contains('fixture-session-placeholder')));
      expect(secureAccountStore.savedRefs, hasLength(2));
      expect(
        secureAccountStore.values.values,
        everyElement(equals('fixture-session-placeholder')),
      );
    });

    test('seeds Calendar and Contacts metadata when requested', () async {
      final result = await seedFakeConnectorMetadata(
        metadataRepository: repository,
        providers: const [
          FakeConnectorProviderId.calendar,
          FakeConnectorProviderId.contacts,
        ],
      );

      expect(result.accountsByFixtureId.keys, [
        'fixture-calendar-account-alpha',
        'fixture-contacts-account-alpha',
      ]);
      expect(result.itemsByFixtureId.keys, [
        'fixture-calendar-event-alpha',
        'fixture-contacts-entry-alpha',
      ]);
      expect(
        result.itemsByFixtureId['fixture-contacts-entry-alpha']!.itemType,
        ConnectorItemKind.contact.storageValue,
      );
    });
  });
}

void _expectPrivacySafeStrings(Iterable<String> values) {
  final emailPattern = RegExp(
    r'\b[A-Z0-9._%+-]+@[A-Z0-9.-]+\.[A-Z]{2,}\b',
    caseSensitive: false,
  );
  final urlWithQueryPattern = RegExp(
    r'https?://\S+\?\S+',
    caseSensitive: false,
  );
  final jwtLikePattern = RegExp(
    r'^[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}\.[A-Za-z0-9_-]{20,}$',
  );
  final phoneLikePattern = RegExp(r'\+?\d[\d -]{7,}\d');
  final hostPathPattern = RegExp(
    r'(^|[\s"\(])([A-Za-z]:\\|\\\\|/Users/|/home/|/tmp/)',
  );

  for (final value in values) {
    final lower = value.toLowerCase();
    expect(emailPattern.hasMatch(value), isFalse, reason: value);
    expect(urlWithQueryPattern.hasMatch(value), isFalse, reason: value);
    expect(jwtLikePattern.hasMatch(value), isFalse, reason: value);
    expect(phoneLikePattern.hasMatch(value), isFalse, reason: value);
    expect(hostPathPattern.hasMatch(value), isFalse, reason: value);
    expect(lower, isNot(contains('bearer ')), reason: value);
    expect(lower, isNot(contains('access_token')), reason: value);
    expect(lower, isNot(contains('refresh_token')), reason: value);
    expect(lower, isNot(contains('oauth')), reason: value);
    expect(lower, isNot(contains('private key')), reason: value);
  }
}

bool _isSha256(String value) {
  return RegExp(r'^[a-f0-9]{64}$').hasMatch(value);
}
