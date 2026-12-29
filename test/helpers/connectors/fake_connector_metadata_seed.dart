// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/domain/agent_permission.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';

import '../fake_connector_secure_account_store.dart';
import 'fake_connector_fixtures.dart';

class FakeConnectorMetadataSeedResult {
  const FakeConnectorMetadataSeedResult({
    required this.accountsByFixtureId,
    required this.itemsByFixtureId,
  });

  final Map<String, ConnectorAccount> accountsByFixtureId;
  final Map<String, ConnectorItem> itemsByFixtureId;
}

Future<FakeConnectorMetadataSeedResult> seedFakeConnectorMetadata({
  required ConnectorMetadataRepository metadataRepository,
  FakeConnectorSecureAccountStore? secureAccountStore,
  bool saveSyntheticSessions = false,
  Iterable<FakeConnectorProviderId> providers = const [
    FakeConnectorProviderId.gmail,
    FakeConnectorProviderId.drive,
  ],
}) async {
  final providerSet = providers.toSet();
  for (final provider in providerSet) {
    if (!provider.hasProductionProviderType) {
      throw ArgumentError(
        'Fake metadata seeding only supports production-backed providers',
      );
    }
  }

  final seededAccounts = <String, ConnectorAccount>{};
  final seededItems = <String, ConnectorItem>{};

  for (final account in FakeConnectorFixtures.accounts) {
    if (!providerSet.contains(account.providerId)) continue;
    final providerType = account.providerId.providerType;
    final seededAccount = await metadataRepository.upsertAccount(
      accountUuid: account.accountId,
      provider: providerType.storageValue,
      providerAccountIdHash: fakeConnectorFixtureHash('account', [
        account.providerId.value,
        account.accountId,
      ]),
      displayName: account.displayName,
      grantedScopes: account.grantedScopes,
      metadata: {
        'fixtureKind': 'connector_test_harness',
        'fixtureProviderLabel': account.providerId.value,
      },
      lastAuthAt: account.authenticatedAt,
    );
    seededAccounts[account.accountId] = seededAccount;

    if (saveSyntheticSessions && secureAccountStore != null) {
      await secureAccountStore.save(
        ConnectorSecretRef.forScopes(
          provider: providerType,
          accountUuid: account.accountId,
          kind: ConnectorSecretKind.session,
          scopeNames: account.grantedScopes,
        ),
        'fixture-session-placeholder',
      );
    }
  }

  for (final fixture in FakeConnectorFixtures.items) {
    if (!providerSet.contains(fixture.providerId)) continue;
    final account = seededAccounts[fixture.accountId];
    if (account == null) continue;
    final item = await metadataRepository.upsertItem(
      itemUuid: fixture.itemId,
      accountId: account.id,
      provider: fixture.providerId.providerType.storageValue,
      itemType: fixture.kind.storageValue,
      providerItemIdHash: fakeConnectorFixtureHash('item', [
        fixture.providerId.value,
        fixture.itemId,
      ]),
      title: fixture.title,
      mimeType: fixture.mimeType,
      providerCreatedAt: fixture.providerCreatedAt,
      providerUpdatedAt: fixture.providerUpdatedAt,
      snippet: fixture.snippet,
      stableHash: fakeConnectorFixtureHash('stable', [
        fixture.providerId.value,
        fixture.itemId,
        fixture.providerUpdatedAt.toUtc().toIso8601String(),
      ]),
      metadata: {
        'fixtureKind': 'connector_test_harness',
        'fixtureProviderLabel': fixture.providerId.value,
        'metadataPermission': fixture.metadataPermission.jsonName,
        'contentPermission': fixture.contentPermission.jsonName,
        ...fixture.metadata,
      },
    );
    seededItems[fixture.itemId] = item;
  }

  return FakeConnectorMetadataSeedResult(
    accountsByFixtureId: Map.unmodifiable(seededAccounts),
    itemsByFixtureId: Map.unmodifiable(seededItems),
  );
}

String fakeConnectorFixtureHash(String kind, Iterable<String> parts) {
  final normalizedParts = [
    'fake_connector_fixture_v1',
    kind.trim().toLowerCase(),
    for (final part in parts) part.trim().toLowerCase(),
  ];
  return sha256.convert(utf8.encode(jsonEncode(normalizedParts))).toString();
}
