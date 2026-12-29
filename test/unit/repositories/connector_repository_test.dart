// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_repository.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_secure_account_store.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';

import '../../helpers/fake_connector_secure_account_store.dart';
import '../../helpers/test_database.dart';

void main() {
  late AppDatabase db;
  late ConnectorMetadataRepository metadataRepository;
  late FakeConnectorSecureAccountStore secureAccountStore;
  late ConnectorRepositoryImpl repository;

  setUp(() {
    db = createTestDatabase();
    metadataRepository = ConnectorMetadataRepository(db);
    secureAccountStore = FakeConnectorSecureAccountStore();
    repository = ConnectorRepositoryImpl(
      db,
      metadata: metadataRepository,
      secureAccountStore: secureAccountStore,
    );
  });

  tearDown(() async {
    await db.close();
  });

  group('ConnectorRepository', () {
    test('provider returns the domain repository interface', () {
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          connectorSecureAccountStoreProvider.overrideWithValue(
            secureAccountStore,
          ),
        ],
      );
      addTearDown(container.dispose);

      final provided = container.read(connectorRepositoryProvider);

      expect(provided, isA<ConnectorRepositoryImpl>());
    });

    test('maps account provider and status rows to summaries', () async {
      final account = await metadataRepository.upsertAccount(
        accountUuid: 'account-local-1',
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_abcdef',
        displayEmail: 'person@example.com',
        displayName: 'Example Person',
        status: ConnectorAccountStatuses.authRequired,
        grantedScopes: const ['gmail.readonly', 'profile.email'],
        metadata: const {'safeCount': 2},
        lastErrorType: 'missing_secure_storage',
        lastAuthAt: DateTime.utc(2026, 6, 23, 12),
      );

      final listed = await repository.listAccounts(
        provider: ConnectorProviderType.gmail,
        statuses: {ConnectorAccountStatus.authRequired},
      );
      final fetched = await repository.getAccountByUuid('account-local-1');

      expect(listed, hasLength(1));
      expect(listed.single.id, account.id);
      expect(listed.single.accountUuid, 'account-local-1');
      expect(listed.single.provider, ConnectorProviderType.gmail);
      expect(listed.single.status, ConnectorAccountStatus.authRequired);
      expect(listed.single.grantedScopes, ['gmail.readonly', 'profile.email']);
      expect(listed.single.displayEmail, 'person@example.com');
      expect(listed.single.displayName, 'Example Person');
      expect(listed.single.lastErrorType, 'missing_secure_storage');
      expect(fetched!.id, account.id);
    });

    test(
      'inbox label intersection finds matches beyond 500 newer rows',
      () async {
        final account = await metadataRepository.upsertAccount(
          provider: 'gmail',
          providerAccountIdHash: 'inbox-account',
        );
        await db.batch((batch) {
          batch.insertAll(db.connectorItems, [
            for (var i = 0; i < 503; i++)
              ConnectorItemsCompanion.insert(
                itemUuid: 'mail-$i',
                accountId: account.id,
                provider: 'gmail',
                itemType: 'message',
                providerItemIdHash: 'hash-$i',
                providerUpdatedAt: Value(
                  DateTime.utc(2026, 1, 1).add(Duration(minutes: i)),
                ),
                metadata: Value(
                  i < 3
                      ? '{"labelIds":["INBOX","UNREAD","STARRED"]}'
                      : '{"labelIds":["INBOX"]}',
                ),
              ),
          ]);
        });
        final result = await repository.listGmailInboxMetadata(
          accountId: account.id,
          kind: ConnectorItemKind.message,
          labelIds: {'UNREAD', 'STARRED'},
          limit: 2,
        );
        expect(result.map((item) => item.itemUuid), ['mail-2', 'mail-1']);
      },
    );

    test('maps item kind and enforces bounded snippets', () async {
      final account = await metadataRepository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_gmail',
      );
      final maxSnippet = 'x' * ConnectorSnippet.maxChars;
      final item = await metadataRepository.upsertItem(
        itemUuid: 'item-local-1',
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_a',
        title: 'Quarterly update',
        mimeType: 'message/rfc822',
        snippet: maxSnippet,
      );

      final summary = await repository.getItem(
        accountId: account.id,
        itemUuid: item.itemUuid,
      );
      final snippet = await repository.getSnippet(
        accountId: account.id,
        itemUuid: item.itemUuid,
      );
      final updated = await repository.updateSnippet(
        accountId: account.id,
        itemUuid: item.itemUuid,
        snippet: ConnectorSnippet('Updated bounded snippet'),
      );

      expect(summary!.kind, ConnectorItemKind.message);
      expect(summary.provider, ConnectorProviderType.gmail);
      expect(summary.title, 'Quarterly update');
      expect(summary.snippet!.text, maxSnippet);
      expect(snippet!.text, maxSnippet);
      expect(updated, isTrue);
      expect(
        () => ConnectorSnippet('x' * (ConnectorSnippet.maxChars + 1)),
        throwsA(isA<ArgumentError>()),
      );
      expect(
        () => ConnectorSnippet('https://example.com/item'),
        throwsA(isA<ArgumentError>()),
      );
    });

    test('search and list filters exclude deleted rows by default', () async {
      final account = await metadataRepository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_gmail',
      );
      final driveAccount = await metadataRepository.upsertAccount(
        provider: 'drive',
        providerAccountIdHash: 'account_hash_drive',
      );
      await metadataRepository.upsertItem(
        itemUuid: 'item-visible',
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_visible',
        title: 'Quarterly plan',
        snippet: 'Planning metadata',
      );
      await metadataRepository.upsertItem(
        itemUuid: 'item-deleted',
        accountId: account.id,
        provider: 'gmail',
        itemType: 'message',
        providerItemIdHash: 'item_hash_deleted',
        title: 'Quarterly archived',
        snippet: 'Archived metadata',
        isDeleted: true,
      );
      await metadataRepository.upsertItem(
        itemUuid: 'item-drive',
        accountId: driveAccount.id,
        provider: 'drive',
        itemType: 'file',
        providerItemIdHash: 'item_hash_drive',
        title: 'Quarterly drive file',
      );

      final visible = await repository.searchItems(
        query: 'Quarterly',
        accountId: account.id,
      );
      final includeDeleted = await repository.searchItems(
        query: 'Quarterly',
        accountId: account.id,
        includeDeleted: true,
      );
      final driveFiles = await repository.listItems(
        provider: ConnectorProviderType.googleDrive,
        kind: ConnectorItemKind.file,
      );

      expect(visible.map((item) => item.itemUuid), ['item-visible']);
      expect(includeDeleted.map((item) => item.itemUuid), [
        'item-deleted',
        'item-visible',
      ]);
      expect(driveFiles.map((item) => item.itemUuid), ['item-drive']);
    });

    test('list and search support MIME type filters', () async {
      final account = await metadataRepository.upsertAccount(
        provider: 'drive',
        providerAccountIdHash: 'account_hash_drive',
      );
      await metadataRepository.upsertItem(
        itemUuid: 'item-pdf',
        accountId: account.id,
        provider: 'drive',
        itemType: 'file',
        providerItemIdHash: 'item_hash_pdf',
        title: 'Quarterly plan',
        mimeType: 'application/pdf',
      );
      await metadataRepository.upsertItem(
        itemUuid: 'item-text',
        accountId: account.id,
        provider: 'drive',
        itemType: 'file',
        providerItemIdHash: 'item_hash_text',
        title: 'Quarterly notes',
        mimeType: 'text/plain',
      );
      await metadataRepository.upsertItem(
        itemUuid: 'item-folder',
        accountId: account.id,
        provider: 'drive',
        itemType: 'folder',
        providerItemIdHash: 'item_hash_folder',
        title: 'Quarterly folder',
        mimeType: 'application/vnd.google-apps.folder',
      );

      final listed = await repository.listItems(
        provider: ConnectorProviderType.googleDrive,
        kind: ConnectorItemKind.file,
        mimeTypes: {'application/pdf'},
      );
      final searched = await repository.searchItems(
        query: 'Quarterly',
        provider: ConnectorProviderType.googleDrive,
        mimeTypes: {'text/plain'},
      );

      expect(listed.map((item) => item.itemUuid), ['item-pdf']);
      expect(searched.map((item) => item.itemUuid), ['item-text']);
    });

    test('searches metadata and maps Drive snippet freshness', () async {
      final account = await metadataRepository.upsertAccount(
        provider: 'drive',
        providerAccountIdHash: 'account_hash_drive',
      );
      final fresh = await metadataRepository.upsertItem(
        itemUuid: 'item-fresh',
        accountId: account.id,
        provider: 'drive',
        itemType: 'file',
        providerItemIdHash: 'item_hash_fresh',
        title: 'Drive metadata file',
        snippet: 'Description snippet',
        providerUpdatedAt: DateTime.utc(2026, 6, 24, 10),
        metadata: const {
          ConnectorSnippetMetadataKeys.source:
              ConnectorSnippetSources.driveDescription,
          ConnectorSnippetMetadataKeys.refreshedAt: '2026-06-24T11:00:00.000Z',
          ConnectorSnippetMetadataKeys.providerUpdatedAt:
              '2026-06-24T10:00:00.000Z',
          'topicLabel': 'metadata-only-match',
        },
      );
      final stale = await metadataRepository.upsertItem(
        itemUuid: 'item-stale',
        accountId: account.id,
        provider: 'drive',
        itemType: 'file',
        providerItemIdHash: 'item_hash_stale',
        title: 'Stale Drive metadata file',
        snippet: 'Stale description snippet',
        providerUpdatedAt: DateTime.utc(2026, 6, 24, 12),
        metadata: const {
          ConnectorSnippetMetadataKeys.source:
              ConnectorSnippetSources.driveDescription,
          ConnectorSnippetMetadataKeys.refreshedAt: '2026-06-24T11:00:00.000Z',
          ConnectorSnippetMetadataKeys.providerUpdatedAt:
              '2026-06-24T10:00:00.000Z',
        },
      );
      final unknown = await metadataRepository.upsertItem(
        itemUuid: 'item-unknown',
        accountId: account.id,
        provider: 'drive',
        itemType: 'file',
        providerItemIdHash: 'item_hash_unknown',
        title: 'Legacy Drive metadata file',
        snippet: 'Legacy description snippet',
        providerUpdatedAt: DateTime.utc(2026, 6, 24, 9),
      );

      final metadataMatches = await repository.searchItems(
        query: 'metadata-only-match',
        provider: ConnectorProviderType.googleDrive,
      );
      final freshSummary = await repository.getItem(
        accountId: account.id,
        itemUuid: fresh.itemUuid,
      );
      final staleSummary = await repository.getItem(
        accountId: account.id,
        itemUuid: stale.itemUuid,
      );
      final unknownSummary = await repository.getItem(
        accountId: account.id,
        itemUuid: unknown.itemUuid,
      );

      expect(metadataMatches.map((item) => item.itemUuid), ['item-fresh']);
      expect(
        freshSummary!.snippetSource,
        ConnectorSnippetSources.driveDescription,
      );
      expect(freshSummary.snippetRefreshedAt, DateTime.utc(2026, 6, 24, 11));
      expect(freshSummary.snippetStale, isFalse);
      expect(staleSummary!.snippetStale, isTrue);
      expect(unknownSummary!.snippetSource, ConnectorSnippetSources.unknown);
      expect(unknownSummary.snippetStale, isTrue);
    });

    test('maps cursor status without exposing cursor tokens', () async {
      final account = await metadataRepository.upsertAccount(
        provider: 'gmail',
        providerAccountIdHash: 'account_hash_gmail',
      );

      final cursor = await repository.upsertCursor(
        accountId: account.id,
        provider: ConnectorProviderType.gmail,
        kind: ConnectorItemKind.message,
        cursorKind: 'history',
        cursorToken: 'cursor-page-1',
        cursorUpdatedAt: DateTime.utc(2026, 6, 23, 12),
      );
      final updated = await repository.updateCursorStatus(
        accountId: account.id,
        kind: ConnectorItemKind.message,
        cursorKind: 'history',
        status: ConnectorSyncStatus.syncing,
        lastStartedAt: DateTime.utc(2026, 6, 23, 12, 5),
      );
      final listed = await repository.listCursors(
        accountId: account.id,
        status: ConnectorSyncStatus.syncing,
      );
      final raw = await metadataRepository.getCursor(
        accountId: account.id,
        itemType: 'message',
        cursorKind: 'history',
      );

      expect(cursor.hasCursorToken, isTrue);
      expect(cursor.status, ConnectorSyncStatus.idle);
      expect(secureAccountStore.values.values, ['cursor-page-1']);
      expect(updated, isTrue);
      expect(listed, hasLength(1));
      expect(listed.single.status, ConnectorSyncStatus.syncing);
      expect(listed.single.hasCursorToken, isTrue);
      expect(
        raw!.cursorToken,
        startsWith(
          'secure-storage://connectors/v1/gmail/${account.accountUuid}/'
          'cursor_token/',
        ),
      );
      expect(raw.cursorToken, isNot(contains('cursor-page-1')));
      expect(listed.single.toString(), isNot(contains('secure-storage://')));
    });

    test(
      'disconnect by uuid hard-deletes account metadata with cascade',
      () async {
        final account = await metadataRepository.upsertAccount(
          accountUuid: 'account-local-1',
          provider: 'gmail',
          providerAccountIdHash: 'account_hash_gmail',
        );
        await metadataRepository.upsertItem(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          providerItemIdHash: 'item_hash_a',
        );
        await metadataRepository.upsertItem(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'thread',
          providerItemIdHash: 'thread_hash_a',
        );
        await metadataRepository.upsertCursor(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          cursorKind: 'history',
        );
        await metadataRepository.upsertCursor(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'thread',
          cursorKind: 'metadata',
        );
        await secureAccountStore.save(
          ConnectorSecretRef.forScopes(
            provider: ConnectorProviderType.gmail,
            accountUuid: account.accountUuid,
            kind: ConnectorSecretKind.oauthAccessToken,
          ),
          'oauth-token-placeholder',
        );

        final disconnected = await repository.disconnectAccountByUuid(
          'account-local-1',
        );

        expect(disconnected, isTrue);
        expect(secureAccountStore.values, isEmpty);
        expect(secureAccountStore.deletedAccounts, hasLength(1));
        expect(
          secureAccountStore.deletedAccounts.single.accountUuid,
          'account-local-1',
        );
        expect(await db.select(db.connectorAccounts).get(), isEmpty);
        expect(await db.select(db.connectorItems).get(), isEmpty);
        expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );

    test(
      'disconnect leaves metadata when secure account cleanup fails',
      () async {
        final account = await metadataRepository.upsertAccount(
          accountUuid: 'account-local-1',
          provider: 'gmail',
          providerAccountIdHash: 'account_hash_gmail',
        );
        await secureAccountStore.save(
          ConnectorSecretRef.forScopes(
            provider: ConnectorProviderType.gmail,
            accountUuid: account.accountUuid,
            kind: ConnectorSecretKind.session,
          ),
          'session-placeholder',
        );
        secureAccountStore.failDeleteAccount = ConnectorSecretAccountRef(
          provider: ConnectorProviderType.gmail,
          accountUuid: account.accountUuid,
        );

        await expectLater(
          repository.disconnectAccount(account.id),
          throwsA(isA<StateError>()),
        );

        expect(await db.select(db.connectorAccounts).get(), hasLength(1));
        expect(secureAccountStore.values, hasLength(1));
      },
    );

    test(
      'provider cleanup removes only connector rows and keeps SyncQueue',
      () async {
        final gmail = await metadataRepository.upsertAccount(
          provider: 'gmail',
          providerAccountIdHash: 'account_hash_gmail',
        );
        final drive = await metadataRepository.upsertAccount(
          provider: 'drive',
          providerAccountIdHash: 'account_hash_drive',
        );
        await metadataRepository.upsertItem(
          accountId: gmail.id,
          provider: 'gmail',
          itemType: 'message',
          providerItemIdHash: 'item_hash_gmail',
        );
        await metadataRepository.upsertItem(
          accountId: gmail.id,
          provider: 'gmail',
          itemType: 'thread',
          providerItemIdHash: 'thread_hash_gmail',
        );
        await metadataRepository.upsertCursor(
          accountId: gmail.id,
          provider: 'gmail',
          itemType: 'message',
          cursorKind: 'history',
        );
        await metadataRepository.upsertCursor(
          accountId: gmail.id,
          provider: 'gmail',
          itemType: 'thread',
          cursorKind: 'metadata',
        );
        await metadataRepository.upsertItem(
          accountId: drive.id,
          provider: 'drive',
          itemType: 'file',
          providerItemIdHash: 'item_hash_drive',
        );
        await db
            .into(db.syncQueue)
            .insert(
              SyncQueueCompanion.insert(
                entityType: 'conversation',
                entityId: 42,
                operation: SyncOperation.create,
                syncId: const Value('conversation-sync-id'),
              ),
            );

        final deleted = await repository.cleanupProviderMetadata(
          ConnectorProviderType.gmail,
        );

        expect(deleted, 1);
        expect(
          (await db.select(db.connectorAccounts).get()).map((row) => row.id),
          [drive.id],
        );
        expect(
          (await db.select(db.connectorItems).get()).map(
            (row) => row.accountId,
          ),
          [drive.id],
        );
        expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
        expect(await db.select(db.syncQueue).get(), hasLength(1));
      },
    );
  });

  group('resolveItemPath', () {
    Future<int> seedDrive() async {
      final account = await metadataRepository.upsertAccount(
        accountUuid: 'acct-path',
        provider: ConnectorProviderType.googleDrive.storageValue,
        providerAccountIdHash: 'path_account_hash',
        displayName: 'Path Account',
      );
      return account.id;
    }

    Future<void> item({
      required int accountId,
      required String uuid,
      required String providerItemId,
      String? parentProviderItemId,
      required String title,
      ConnectorItemKind kind = ConnectorItemKind.folder,
    }) {
      return metadataRepository.upsertItem(
        itemUuid: uuid,
        accountId: accountId,
        provider: ConnectorProviderType.googleDrive.storageValue,
        itemType: kind.storageValue,
        providerItemId: providerItemId,
        providerItemIdHash: '${providerItemId}_hash',
        parentProviderItemId: parentProviderItemId,
        parentProviderItemIdHash: parentProviderItemId == null
            ? null
            : '${parentProviderItemId}_hash',
        title: title,
        mimeType: kind == ConnectorItemKind.folder
            ? 'application/vnd.google-apps.folder'
            : 'application/pdf',
      );
    }

    test('resolves a nested item to its root-first ancestor names', () async {
      final accountId = await seedDrive();
      await item(
        accountId: accountId,
        uuid: 'a',
        providerItemId: 'a-pid',
        title: 'A',
      );
      await item(
        accountId: accountId,
        uuid: 'b',
        providerItemId: 'b-pid',
        parentProviderItemId: 'a-pid',
        title: 'B',
      );
      await item(
        accountId: accountId,
        uuid: 'c',
        providerItemId: 'c-pid',
        parentProviderItemId: 'b-pid',
        title: 'C.pdf',
        kind: ConnectorItemKind.file,
      );

      final path = await repository.resolveItemPath(
        itemUuid: 'c',
        provider: ConnectorProviderType.googleDrive,
      );
      expect(path.resolved, isTrue);
      expect(path.complete, isTrue);
      expect(path.segments, ['A', 'B']);
      expect(path.parentDisplayName, 'B');
    });

    test('a parentless item resolves complete with an empty path and makes '
        'no root claim', () async {
      final accountId = await seedDrive();
      await item(
        accountId: accountId,
        uuid: 'a',
        providerItemId: 'a-pid',
        title: 'A',
      );

      final path = await repository.resolveItemPath(
        itemUuid: 'a',
        provider: ConnectorProviderType.googleDrive,
      );
      expect(path.resolved, isTrue);
      // Terminated at a parentless node: chain fully resolved, but this does
      // NOT assert the item is in the real drive root.
      expect(path.complete, isTrue);
      expect(path.segments, isEmpty);
      expect(path.parentDisplayName, isNull);
    });

    test('flags an uncached ancestor as incomplete, not root', () async {
      final accountId = await seedDrive();
      // Parent pointer references a provider id that has no cached row.
      await item(
        accountId: accountId,
        uuid: 'orphan',
        providerItemId: 'orphan-pid',
        parentProviderItemId: 'missing-pid',
        title: 'Orphan.pdf',
        kind: ConnectorItemKind.file,
      );

      final path = await repository.resolveItemPath(
        itemUuid: 'orphan',
        provider: ConnectorProviderType.googleDrive,
      );
      expect(path.resolved, isTrue);
      expect(path.complete, isFalse);
      expect(path.segments, isEmpty);
    });

    test('guards against a parent-pointer cycle', () async {
      final accountId = await seedDrive();
      // x -> y -> x cycle via provider ids.
      await item(
        accountId: accountId,
        uuid: 'x',
        providerItemId: 'x-pid',
        parentProviderItemId: 'y-pid',
        title: 'X',
      );
      await item(
        accountId: accountId,
        uuid: 'y',
        providerItemId: 'y-pid',
        parentProviderItemId: 'x-pid',
        title: 'Y',
      );

      final path = await repository.resolveItemPath(
        itemUuid: 'x',
        provider: ConnectorProviderType.googleDrive,
      );
      // Terminates (no infinite loop) and reports an incomplete path.
      expect(path.resolved, isTrue);
      expect(path.complete, isFalse);
    });

    test('returns unresolved for an unknown item uuid', () async {
      await seedDrive();
      final path = await repository.resolveItemPath(
        itemUuid: 'nope',
        provider: ConnectorProviderType.googleDrive,
      );
      expect(path.resolved, isFalse);
      expect(path.complete, isFalse);
    });
  });
}
