// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/domain/google_connector_scope_registry.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';

import '../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late ConnectorMetadataRepository repository;

  setUp(() {
    db = createTestDatabase();
    repository = ConnectorMetadataRepository(db);
  });

  tearDown(() async {
    await db.close();
  });

  group('ConnectorMetadataRepository', () {
    test(
      'upserts accounts with hashed identity and bounded metadata',
      () async {
        final account = await repository.upsertAccount(
          accountUuid: 'account-local-1',
          provider: 'gmail',
          providerAccountIdHash: 'account_hash_abcdef',
          displayEmail: 'person@example.com',
          displayName: 'Example Person',
          grantedScopes: const ['gmail.readonly', 'drive.metadata.readonly'],
          metadata: const {'profileKind': 'workspace', 'itemCount': 2},
          lastAuthAt: DateTime.utc(2026, 6, 23, 12),
        );

        final fetched = await repository.getAccountByProviderHash(
          provider: 'gmail',
          providerAccountIdHash: 'account_hash_abcdef',
        );
        final metadata = jsonDecode(fetched!.metadata!) as Map<String, dynamic>;

        expect(account.accountUuid, 'account-local-1');
        expect(fetched.id, account.id);
        expect(fetched.status, ConnectorAccountStatuses.connected);
        expect(jsonDecode(fetched.grantedScopesJson), [
          'gmail.readonly',
          'drive.metadata.readonly',
        ]);
        expect(metadata, {'profileKind': 'workspace', 'itemCount': 2});
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );

    test('round-trips Google OAuth scope identifiers', () async {
      final account = await repository.upsertAccount(
        provider: 'drive',
        providerAccountIdHash: 'account_hash_drive_scope',
        grantedScopes: GoogleConnectorOperation.driveFileWrite.requiredScopes,
      );

      expect(
        decodeConnectorScopes(account.grantedScopesJson),
        GoogleConnectorOperation.driveFileWrite.requiredScopes,
      );
    });

    test('rejects raw-looking account identity and unsafe metadata', () async {
      expect(
        () => repository.upsertAccount(
          provider: 'gmail',
          providerAccountIdHash: 'person@example.com',
        ),
        throwsA(isA<ArgumentError>()),
      );

      expect(
        () => repository.upsertAccount(
          provider: 'gmail',
          providerAccountIdHash: 'account_hash_abcdef',
          metadata: const {'accessToken': 'placeholder'},
        ),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('updates auth-required status without secure-storage calls', () async {
      final gmail = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_gmail',
      );
      final drive = await repository.upsertAccount(
        provider: 'drive',
        providerAccountIdHash: 'account_hash_drive',
      );

      final updated = await repository.markAccountsAuthRequired(
        provider: 'gmail',
        errorType: 'missing_secure_storage',
      );
      final gmailAfter = await repository.getAccount(
        gmail.id,
        includeDisconnected: true,
      );
      final driveAfter = await repository.getAccount(
        drive.id,
        includeDisconnected: true,
      );

      expect(updated, 1);
      expect(gmailAfter!.status, ConnectorAccountStatuses.authRequired);
      expect(gmailAfter.lastErrorType, 'missing_secure_storage');
      expect(driveAfter!.status, ConnectorAccountStatuses.connected);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('upserts and scopes items by connector account', () async {
      final accountA = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_a',
      );
      final accountB = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_b',
      );

      final itemA = await repository.upsertItem(
        itemUuid: 'item-local-a',
        accountId: accountA.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_shared',
        providerItemId: 'provider-item-a',
        title: 'Quarterly update',
        snippet: 'Short metadata snippet',
        metadata: const {'labelCount': 2},
      );
      final itemB = await repository.upsertItem(
        itemUuid: 'item-local-b',
        accountId: accountB.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_shared',
        title: 'Other account item',
      );

      expect(itemA.accountId, accountA.id);
      expect(itemB.accountId, accountB.id);
      expect(
        await repository.getItem(
          accountId: accountB.id,
          itemUuid: itemA.itemUuid,
        ),
        isNull,
      );
      expect(await repository.listItems(accountId: accountA.id), hasLength(1));
      expect(await repository.listItems(accountId: accountB.id), hasLength(1));
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('enforces item snippet, raw id, and metadata bounds', () async {
      final account = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_a',
      );
      final urlWithQuery = Uri(
        scheme: 'https',
        host: 'example.com',
        path: '/item',
        queryParameters: const {'x': '1'},
      ).toString();

      expect(
        () => repository.upsertItem(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          providerItemIdHash: 'item_hash_a',
          providerItemId: urlWithQuery,
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => repository.upsertItem(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          providerItemIdHash: 'item_hash_b',
          snippet: 'x' * (ConnectorMetadataRepository.maxSnippetChars + 1),
        ),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => repository.upsertItem(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          providerItemIdHash: 'item_hash_c',
          metadata: const {'body': 'not allowed'},
        ),
        throwsA(isA<ArgumentError>()),
      );

      final normalized = await repository.upsertItem(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_normalized',
        snippet: 'Line\u0000break\ttext',
      );
      expect(normalized.snippet, 'Line break text');
    });

    test('updates snippets and marks stale items deleted', () async {
      final account = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_a',
      );
      final oldItem = await repository.upsertItem(
        itemUuid: 'item-old',
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_old',
      );
      await repository.upsertItem(
        itemUuid: 'item-new',
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_new',
      );

      final updated = await repository.updateItemSnippet(
        accountId: account.id,
        itemUuid: oldItem.itemUuid,
        snippet: 'Updated snippet',
      );
      final deleted = await repository.cleanupStaleItems(
        accountId: account.id,
        itemType: 'message',
        notSeenSince: DateTime.now().add(const Duration(seconds: 1)),
      );
      final visible = await repository.listItems(accountId: account.id);
      final all = await repository.listItems(
        accountId: account.id,
        includeDeleted: true,
      );

      expect(updated, isTrue);
      expect(deleted, 2);
      expect(visible, isEmpty);
      expect(all, hasLength(2));
      expect(all.every((item) => item.isDeleted), isTrue);
    });

    test('handles cursor upsert, status update, and delete', () async {
      final account = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_a',
      );

      final cursor = await repository.upsertCursor(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        cursorKind: 'history',
        cursorToken:
            'secure-storage://connectors/v1/gmail/account-local-1/'
            'cursor_token/0000000000000000000000000000000000000000000000000000000000000000',
        cursorUpdatedAt: DateTime.utc(2026, 6, 23, 12),
        metadata: const {'pageCount': 1},
      );
      final statusUpdated = await repository.updateCursorStatus(
        accountId: account.id,
        itemType: 'message',
        cursorKind: 'history',
        status: ConnectorCursorStatuses.syncing,
        lastStartedAt: DateTime.utc(2026, 6, 23, 12, 5),
      );
      final updated = await repository.getCursor(
        accountId: account.id,
        itemType: 'message',
        cursorKind: 'history',
      );
      final deleted = await repository.deleteCursor(
        accountId: account.id,
        itemType: 'message',
        cursorKind: 'history',
      );

      expect(cursor.status, ConnectorCursorStatuses.idle);
      expect(statusUpdated, isTrue);
      expect(updated!.status, ConnectorCursorStatuses.syncing);
      expect(deleted, isTrue);
      expect(await repository.listCursors(accountId: account.id), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test('rejects raw cursor tokens unless a pointer is supplied', () async {
      final account = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_a',
      );

      expect(
        () => repository.upsertCursor(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          cursorKind: 'history',
          cursorToken: 'cursor-page-1',
        ),
        throwsA(isA<ArgumentError>()),
      );

      final pointerCursor = await repository.upsertCursor(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        cursorKind: 'history',
        cursorToken:
            'secure-storage://connectors/v1/gmail/account-local-1/'
            'cursor_token/0000000000000000000000000000000000000000000000000000000000000000',
      );
      expect(
        pointerCursor.cursorToken,
        'secure-storage://connectors/v1/gmail/account-local-1/'
        'cursor_token/0000000000000000000000000000000000000000000000000000000000000000',
      );
    });

    test('disconnect hard-deletes account metadata with FK cascade', () async {
      final account = await repository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_a',
      );
      await repository.upsertItem(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_a',
        snippet: 'Local-only snippet deleted on disconnect',
        metadata: const {
          ConnectorSnippetMetadataKeys.source:
              ConnectorSnippetSources.providerMetadata,
          ConnectorSnippetMetadataKeys.refreshedAt: '2026-06-24T10:00:00.000Z',
          ConnectorSnippetMetadataKeys.providerUpdatedAt:
              '2026-06-24T09:00:00.000Z',
        },
      );
      await repository.upsertItem(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'thread',
        providerItemIdHash: 'thread_hash_a',
        snippet: 'Local-only thread snippet deleted on disconnect',
      );
      await repository.upsertCursor(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        cursorKind: 'history',
      );
      await repository.upsertCursor(
        accountId: account.id,
        provider: 'gmail',
        itemType: 'thread',
        cursorKind: 'metadata',
      );

      final disconnected = await repository.disconnectAccount(account.id);

      expect(disconnected, isTrue);
      expect(await db.select(db.connectorAccounts).get(), isEmpty);
      expect(await db.select(db.connectorItems).get(), isEmpty);
      expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });
  });
}
