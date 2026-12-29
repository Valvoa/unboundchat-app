// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart' show sha256;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/connectors/data/repositories/connector_metadata_repository.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_models.dart';
import 'package:unboundchat/features/connectors/data/sync/connector_metadata_sync_scheduler.dart';
import 'package:unboundchat/features/connectors/domain/drive_write_eligibility.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/connectors/domain/models/connector_secret_models.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../../../../helpers/fake_connector_secure_account_store.dart';
import '../../../../../helpers/test_database.dart';
import '../../../../../support/sentry_boundary_harness.dart';

void main() {
  group('ConnectorMetadataSyncScheduler', () {
    late AppDatabase db;
    late ConnectorMetadataRepository metadataRepository;
    late _ReadFailingStore secureAccountStore;
    late _FakeMetadataClient gmailClient;
    late _FakeMetadataClient driveClient;
    late DateTime now;
    late ConnectorMetadataSyncScheduler scheduler;

    setUp(() {
      db = createTestDatabase();
      metadataRepository = ConnectorMetadataRepository(db);
      secureAccountStore = _ReadFailingStore();
      gmailClient = _FakeMetadataClient(
        provider: ConnectorProviderType.gmail,
        supportedItemKinds: const {ConnectorItemKind.message},
      );
      driveClient = _FakeMetadataClient(
        provider: ConnectorProviderType.googleDrive,
        supportedItemKinds: const {ConnectorItemKind.file},
      );
      now = DateTime.utc(2026, 6, 24, 10);
      scheduler = ConnectorMetadataSyncScheduler(
        metadataRepository: metadataRepository,
        secureAccountStore: secureAccountStore,
        logger: AppLogger.instance,
        clients: [gmailClient, driveClient],
        now: () => now,
      );
    });

    tearDown(() async {
      await db.close();
    });

    List<String> captureLogs() {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      return logs;
    }

    test(
      'external cancellation stops processing and settles the job',
      () async {
        final logs = captureLogs();
        await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        var stopped = false;
        final token = ConnectorMetadataSyncCancellationToken(() => stopped);
        gmailClient.onFetch = (_) async {
          stopped = true;
        };
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'not-persisted')],
            nextCursorToken: 'next',
          ),
        );
        final result = await scheduler.refreshAll(cancellationToken: token);
        expect(result.cancelledJobs, 1);
        expect(gmailClient.requests, hasLength(1));
        expect(await db.select(db.connectorItems).get(), isEmpty);
        expect(logs.join(), contains('state=cancelled'));
        expect(logs.join(), contains('sync.connector_metadata_job.observed'));
        expect(
          token.throwIfCancelled,
          throwsA(isA<ConnectorMetadataSyncCancelled>()),
        );
        final explicitToken = ConnectorMetadataSyncCancellationToken()
          ..cancel();
        expect(
          explicitToken.throwIfCancelled,
          throwsA(isA<ConnectorMetadataSyncCancelled>()),
        );
      },
    );

    test(
      'secure cursor read failure settles and allows independent jobs',
      () async {
        final logs = captureLogs();
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          const ConnectorMetadataPageResult(
            items: [],
            nextCursorToken: 'saved-token',
          ),
        );
        await scheduler.refreshAll(maxPagesPerJob: 1);
        await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
        );
        secureAccountStore.failReads = true;
        final result = await scheduler.refreshAll();
        expect(result.failedJobs, 1);
        expect(result.completedJobs, 1);
        final cursor = await metadataRepository.getCursor(
          accountId: account.id,
          itemType: 'message',
          cursorKind: connectorMetadataCursorKind,
        );
        expect(cursor!.status, ConnectorCursorStatuses.error);
        expect(jsonDecode(cursor.metadata!)['failureCount'], 1);
        expect(logs.join(), contains('sync.connector_metadata_job.degraded'));
        expect(logs.join(), contains('errorCode='));
        expect(logs.join(), isNot(contains('PRIVATE_KEYCHAIN_ERROR')));
        expect((await scheduler.refreshAll()).skippedBackoffJobs, 1);
      },
    );

    for (final provider in [
      ConnectorProviderType.gmail,
      ConnectorProviderType.googleDrive,
    ]) {
      test(
        'complete $provider scan reconciles removed items with account isolation',
        () async {
          final account = await _seedAccount(
            metadataRepository,
            provider: provider,
          );
          final kind = provider == ConnectorProviderType.gmail
              ? ConnectorItemKind.message
              : ConnectorItemKind.file;
          final client = provider == ConnectorProviderType.gmail
              ? gmailClient
              : driveClient;
          final otherAccount = await metadataRepository.upsertAccount(
            accountUuid: 'isolated-${provider.storageValue}',
            provider: provider.storageValue,
            providerAccountIdHash: 'isolated-${provider.storageValue}-hash',
          );
          client.enqueuePage(
            kind,
            ConnectorMetadataPageResult(
              items: [_item(kind: kind, providerItemId: 'other-account-item')],
            ),
          );
          await scheduler.refreshAll(accountId: otherAccount.id);
          client.enqueuePage(
            kind,
            ConnectorMetadataPageResult(
              items: [
                _item(kind: kind, providerItemId: 'kept'),
                _item(kind: kind, providerItemId: 'removed'),
              ],
            ),
          );
          await scheduler.refreshAll(accountId: account.id);
          now = now.add(const Duration(minutes: 1));
          client.enqueuePage(
            kind,
            ConnectorMetadataPageResult(
              items: [_item(kind: kind, providerItemId: 'kept')],
            ),
          );
          await scheduler.refreshAll(accountId: account.id);
          expect(
            (await metadataRepository.listItems(
              accountId: otherAccount.id,
            )).single.providerItemId,
            'other-account-item',
          );
          final active = await metadataRepository.listItems(
            accountId: account.id,
            itemType: kind.storageValue,
          );
          expect(active.map((item) => item.providerItemId), ['kept']);
          final all = await metadataRepository.listItems(
            accountId: account.id,
            itemType: kind.storageValue,
            includeDeleted: true,
          );
          expect(
            all
                .singleWhere((item) => item.providerItemId == 'removed')
                .isDeleted,
            isTrue,
          );
        },
      );
    }

    test('unknown provider reason reaches the envelope as other', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final previousDebugPrint = debugPrint;
      debugPrint = (message, {wrapWidth}) {};
      addTearDown(() => debugPrint = previousDebugPrint);

      final boundary = SentryBoundaryHarness();
      final host = await boundary.start();
      boundary.watchBreadcrumbSink(host);
      await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
      );
      gmailClient.enqueueError(
        ConnectorItemKind.message,
        const ConnectorMetadataSyncException(
          ConnectorMetadataSyncErrorType.providerError,
          status: 502,
          reason: 'synthetic_only_reason',
        ),
      );

      final result = await scheduler.refreshAll();
      expect(result.failedJobs, 1);
      const eventName = 'sync.connector_metadata_job.degraded';
      final crumb = boundary.sink.singleWhere(
        (entry) => entry.message == eventName,
      );
      expect(crumb.data?['status'], '502');
      expect(crumb.data?['metadataSyncType'], 'provider_error');

      final event = await boundary.captureEmbeddedBreadcrumbs();
      final arrived = (event['breadcrumbs'] as List<dynamic>)
          .cast<Map<String, dynamic>>()
          .singleWhere((entry) => entry['message'] == eventName);
      final data = arrived['data'] as Map<String, dynamic>;
      expect(data['status'], '502');
      expect(data.containsKey('metadataSyncType'), isFalse);
      expect(
        data['reason'] == 'other',
        isTrue,
        reason: 'unknown provider reasons must arrive as other',
      );
    });

    test('terminal persistence failure rolls back reconciliation', () async {
      final logs = captureLogs();
      final account = await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
      );
      gmailClient.enqueuePage(
        ConnectorItemKind.message,
        ConnectorMetadataPageResult(
          items: [_item(providerItemId: 'must-survive')],
        ),
      );
      await scheduler.refreshAll();
      now = now.add(const Duration(minutes: 1));
      await db.customStatement("""
        CREATE TEMP TRIGGER reject_completed_cursor
        BEFORE UPDATE ON connector_sync_cursors
        WHEN NEW.status = 'idle'
        BEGIN SELECT RAISE(ABORT, 'forced cursor settlement failure'); END
      """);
      final result = await scheduler.refreshAll();
      expect(result.failedJobs, 1);
      expect(
        (await metadataRepository.listItems(
          accountId: account.id,
        )).single.providerItemId,
        'must-survive',
      );
      expect(logs.join(), contains('sync.connector_metadata_job.degraded'));
      expect(logs.join(), contains('errorCode='));
    });

    test(
      'completed backfill reconciles only rows unseen across the whole scan',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'removed')],
          ),
        );
        await scheduler.refreshAll();
        now = now.add(const Duration(minutes: 1));
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'early')],
            nextCursorToken: 'next',
          ),
        );
        await scheduler.refreshAll(maxPagesPerJob: 1);
        expect(
          await metadataRepository.listItems(accountId: account.id),
          hasLength(2),
        );
        now = now.add(const Duration(minutes: 1));
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'new-head')],
            nextCursorToken: 'head-next',
          ),
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(items: [_item(providerItemId: 'late')]),
        );
        await scheduler.refreshAll(maxPagesPerJob: 2);
        final active = await metadataRepository.listItems(
          accountId: account.id,
        );
        expect(
          active.map((r) => r.providerItemId),
          unorderedEquals(['early', 'new-head', 'late']),
        );
      },
    );

    test(
      'legacy continuation without a scan boundary cannot reconcile',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        final ref = ConnectorSecretRef.cursorToken(
          provider: ConnectorProviderType.gmail,
          accountUuid: account.accountUuid,
          itemKind: ConnectorItemKind.message,
          cursorKind: connectorMetadataCursorKind,
        );
        await metadataRepository.upsertItem(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          providerItemIdHash: 'legacy-hash',
          providerItemId: 'legacy-item',
        );
        await secureAccountStore.save(ref, 'legacy-next');
        await metadataRepository.upsertCursor(
          accountId: account.id,
          provider: 'gmail',
          itemType: 'message',
          cursorKind: connectorMetadataCursorKind,
          cursorToken: ref.pointer,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          const ConnectorMetadataPageResult(
            items: [],
            nextCursorToken: 'head-next',
          ),
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          const ConnectorMetadataPageResult(items: []),
        );
        await scheduler.refreshAll();
        expect(
          (await metadataRepository.listItems(
            accountId: account.id,
          )).single.providerItemId,
          'legacy-item',
        );
      },
    );

    test(
      'bounded refresh reads the head while resuming historical backfill',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'head-old')],
            nextCursorToken: 'backfill-1',
          ),
        );
        await scheduler.refreshAll(maxPagesPerJob: 1);
        now = now.add(const Duration(minutes: 1));
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'head-new')],
            nextCursorToken: 'new-head-next',
          ),
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'history')],
            nextCursorToken: 'backfill-2',
          ),
        );
        final result = await scheduler.refreshAll(maxPagesPerJob: 2);
        expect(result.pagesFetched, 2);
        expect(gmailClient.requests.map((r) => r.cursorToken), [
          null,
          null,
          'backfill-1',
        ]);
        final active = await metadataRepository.listItems(
          accountId: account.id,
          itemType: 'message',
        );
        expect(active.map((r) => r.providerItemId), contains('head-new'));
        expect(secureAccountStore.values.values, contains('backfill-2'));
        // Restart the scheduler to prove progress is persisted rather than session-only.
        scheduler = ConnectorMetadataSyncScheduler(
          metadataRepository: metadataRepository,
          secureAccountStore: secureAccountStore,
          logger: AppLogger.instance,
          clients: [gmailClient],
          now: () => now,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          const ConnectorMetadataPageResult(
            items: [],
            nextCursorToken: 'new-head-next',
          ),
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          const ConnectorMetadataPageResult(items: []),
        );
        await scheduler.refreshAll(maxPagesPerJob: 2);
        expect(gmailClient.requests.map((r) => r.cursorToken), [
          null,
          null,
          'backfill-1',
          null,
          'backfill-2',
        ]);
        expect(
          await metadataRepository.listItems(
            accountId: account.id,
            itemType: 'message',
          ),
          hasLength(3),
        );
      },
    );

    for (final outcome in ['partial', 'failed', 'cancelled']) {
      test('$outcome scan never reconciles unseen rows', () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(items: [_item(providerItemId: 'unseen')]),
        );
        await scheduler.refreshAll();
        now = now.add(const Duration(minutes: 1));
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          const ConnectorMetadataPageResult(items: [], nextCursorToken: 'more'),
        );
        if (outcome == 'failed') {
          gmailClient.enqueueError(
            ConnectorItemKind.message,
            const ConnectorMetadataSyncException(
              ConnectorMetadataSyncErrorType.transientNetwork,
            ),
          );
        }
        if (outcome == 'cancelled') {
          gmailClient.onFetch = (_) async {
            scheduler.cancelActiveSyncs();
          };
        }
        await scheduler.refreshAll(
          maxPagesPerJob: outcome == 'partial' ? 1 : 2,
        );
        final rows = await metadataRepository.listItems(
          accountId: account.id,
          itemType: 'message',
        );
        expect(rows.single.providerItemId, 'unseen');
      });
    }

    test(
      'single-page budget alternates head refresh and backfill without starvation',
      () async {
        await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        for (final token in [
          'old-next',
          'new-next',
          'older-next',
          'newest-next',
        ]) {
          gmailClient.enqueuePage(
            ConnectorItemKind.message,
            ConnectorMetadataPageResult(items: [], nextCursorToken: token),
          );
          final result = await scheduler.refreshAll(maxPagesPerJob: 1);
          expect(result.pagesFetched, 1);
        }
        expect(gmailClient.requests.map((r) => r.cursorToken), [
          null,
          null,
          'old-next',
          null,
        ]);
        expect(secureAccountStore.values.values, contains('older-next'));
      },
    );

    test(
      'upserts items with local handles and stores secure cursor pointer',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            nextCursorToken: 'next-page-token',
            items: [
              _item(
                providerItemId: 'gmail-message-1',
                title: 'Quarterly update',
                snippet: 'Short Gmail metadata snippet',
              ),
              _item(
                providerItemId: 'gmail-message-2',
                title: 'Planning note',
                snippet: 'Another bounded snippet',
              ),
            ],
          ),
        );

        final result = await scheduler.refreshAll(
          pageSize: 2,
          maxPagesPerJob: 1,
        );

        final items = await db.select(db.connectorItems).get();
        final cursor = await metadataRepository.getCursor(
          accountId: account.id,
          itemType: ConnectorItemKind.message.storageValue,
          cursorKind: connectorMetadataCursorKind,
        );
        final cursorMetadata = jsonDecode(cursor!.metadata!) as Map;

        expect(result.completedJobs, 1);
        expect(result.itemsUpserted, 2);
        expect(gmailClient.requests.single.pageSize, 2);
        expect(items, hasLength(2));
        expect(items.map((item) => item.providerItemId), [
          'gmail-message-1',
          'gmail-message-2',
        ]);
        expect(
          items.map((item) => item.providerItemIdHash),
          everyElement(matches(RegExp(r'^[a-f0-9]{64}$'))),
        );
        expect(items.map((item) => item.title), contains('Quarterly update'));
        expect(cursor.status, ConnectorCursorStatuses.idle);
        expect(
          cursor.cursorToken,
          startsWith('secure-storage://connectors/v1/'),
        );
        expect(secureAccountStore.values.values, contains('next-page-token'));
        expect(cursorMetadata['failureCount'], 0);
        expect(cursorMetadata['lastItemCount'], 2);
        expect(await db.select(db.syncQueue).get(), isEmpty);
      },
    );

    test(
      'preserves local Drive write eligibility during metadata refresh',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
        );
        await metadataRepository.upsertItem(
          itemUuid: 'drive-item-1',
          accountId: account.id,
          provider: ConnectorProviderType.googleDrive.storageValue,
          itemType: ConnectorItemKind.file.storageValue,
          providerItemIdHash: _syncHash(
            provider: ConnectorProviderType.googleDrive,
            kind: ConnectorItemKind.file,
            scope: 'item',
            value: 'drive-file-1',
          ),
          providerItemId: 'drive-file-1',
          title: 'Old title',
          metadata: withDriveWriteEligibility(
            metadata: const {'localOnly': 'preserve'},
            eligibility: DriveWriteEligibility.appCreated,
            recordedAt: DateTime.utc(2026, 6, 24, 9, 30),
          ),
        );
        driveClient.enqueuePage(
          ConnectorItemKind.file,
          ConnectorMetadataPageResult(
            items: [
              _item(
                kind: ConnectorItemKind.file,
                providerItemId: 'drive-file-1',
                title: 'Provider title',
                mimeType: 'text/plain',
                metadata: const {'providerOnly': 'fresh'},
              ),
            ],
          ),
        );

        final result = await scheduler.refreshAll(
          providers: const {ConnectorProviderType.googleDrive},
        );

        final refreshed = await metadataRepository.getItem(
          accountId: account.id,
          itemUuid: 'drive-item-1',
        );
        final metadata =
            jsonDecode(refreshed!.metadata!) as Map<String, dynamic>;

        expect(result.completedJobs, 1);
        expect(refreshed.title, 'Provider title');
        expect(metadata['providerOnly'], 'fresh');
        expect(metadata['localOnly'], isNull);
        expect(
          driveWriteEligibilityFromMetadata(metadata),
          DriveWriteEligibility.appCreated,
        );
        expect(metadata[driveWriteAccessRecordedAtMetadataKey], isNotNull);
      },
    );

    test(
      'records transient failure and skips retry while in backoff',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.enqueueError(
          ConnectorItemKind.message,
          const ConnectorMetadataSyncException(
            ConnectorMetadataSyncErrorType.transientNetwork,
          ),
        );

        final failed = await scheduler.refreshAll();
        now = now.add(const Duration(seconds: 30));
        final skipped = await scheduler.refreshAll();

        final cursor = await metadataRepository.getCursor(
          accountId: account.id,
          itemType: ConnectorItemKind.message.storageValue,
          cursorKind: connectorMetadataCursorKind,
        );
        final cursorMetadata = jsonDecode(cursor!.metadata!) as Map;

        expect(failed.failedJobs, 1);
        expect(failed.jobs.single.errorType, 'transient_network');
        expect(skipped.skippedBackoffJobs, 1);
        expect(gmailClient.requests, hasLength(1));
        expect(cursor.status, ConnectorCursorStatuses.error);
        expect(cursor.errorType, 'transient_network');
        expect(cursorMetadata['failureCount'], 1);
        expect(
          DateTime.parse(cursorMetadata['nextRetryAt'] as String).isAfter(now),
          isTrue,
        );
      },
    );

    test('continues other providers when one provider fails', () async {
      await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
      );
      final driveAccount = await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.googleDrive,
      );
      gmailClient.enqueueError(
        ConnectorItemKind.message,
        const ConnectorMetadataSyncException(
          ConnectorMetadataSyncErrorType.providerError,
        ),
      );
      driveClient.enqueuePage(
        ConnectorItemKind.file,
        ConnectorMetadataPageResult(
          items: [
            _item(
              kind: ConnectorItemKind.file,
              providerItemId: 'drive-file-1',
              title: 'Drive plan',
              mimeType: 'application/pdf',
            ),
          ],
        ),
      );

      final result = await scheduler.refreshAll();

      final driveItems = await metadataRepository.listItems(
        accountId: driveAccount.id,
        itemType: ConnectorItemKind.file.storageValue,
      );
      expect(result.failedJobs, 1);
      expect(result.completedJobs, 1);
      expect(driveItems, hasLength(1));
      expect(driveItems.single.title, 'Drive plan');
    });

    test(
      'does not resurrect metadata when an account disconnects mid-sync',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.gmail,
        );
        gmailClient.onFetch = (_) async {
          await metadataRepository.deleteAccount(account.id);
        };
        gmailClient.enqueuePage(
          ConnectorItemKind.message,
          ConnectorMetadataPageResult(
            items: [_item(providerItemId: 'gmail-message-after-disconnect')],
          ),
        );

        final result = await scheduler.refreshAll();

        expect(result.cancelledJobs, 1);
        expect(await db.select(db.connectorAccounts).get(), isEmpty);
        expect(await db.select(db.connectorItems).get(), isEmpty);
        expect(await db.select(db.connectorSyncCursors).get(), isEmpty);
      },
    );

    test('filters unsafe fields and never calls content fetch', () async {
      await _seedAccount(
        metadataRepository,
        provider: ConnectorProviderType.gmail,
      );
      gmailClient.enqueuePage(
        ConnectorItemKind.message,
        ConnectorMetadataPageResult(
          items: [
            _item(
              providerItemId: 'gmail-message-private-id',
              title: 'https://example.test/path?secret=value',
              snippet: 'Bearer abc.def.ghi',
              metadata: const {
                'body': 'forbidden full body fixture',
                'safeCount': 2,
              },
            ),
          ],
        ),
      );

      final result = await scheduler.refreshAll();
      final items = await db.select(db.connectorItems).get();
      final itemMetadata = jsonDecode(items.single.metadata!) as Map;

      expect(result.completedJobs, 1);
      expect(gmailClient.fetchContentCalls, 0);
      expect(items.single.providerItemId, 'gmail-message-private-id');
      expect(items.single.title, isNull);
      expect(items.single.snippet, isNull);
      expect(itemMetadata.containsKey('body'), isFalse);
      expect(itemMetadata['safeCount'], 2);
      expect(result.toString(), isNot(contains('forbidden full body fixture')));
      expect(await db.select(db.syncQueue).get(), isEmpty);
    });

    test(
      'bounds Drive metadata snippets and records freshness metadata',
      () async {
        final account = await _seedAccount(
          metadataRepository,
          provider: ConnectorProviderType.googleDrive,
        );
        driveClient.enqueuePage(
          ConnectorItemKind.file,
          ConnectorMetadataPageResult(
            items: [
              _item(
                kind: ConnectorItemKind.file,
                providerItemId: 'drive-file-snippet',
                title: 'Drive metadata snippet',
                mimeType: 'text/plain',
                snippet: 'A\tB\nC ${'x' * 600}',
                providerUpdatedAt: DateTime.utc(2026, 6, 24, 9, 30),
                metadata: const {
                  ConnectorSnippetMetadataKeys.source:
                      ConnectorSnippetSources.driveDescription,
                  'safeCount': 1,
                },
              ),
            ],
          ),
        );

        final result = await scheduler.refreshAll(
          providers: {ConnectorProviderType.googleDrive},
        );
        final items = await metadataRepository.listItems(
          accountId: account.id,
          itemType: ConnectorItemKind.file.storageValue,
        );
        final item = items.single;
        final itemMetadata = jsonDecode(item.metadata!) as Map;

        expect(result.completedJobs, 1);
        expect(
          item.snippet,
          hasLength(ConnectorMetadataRepository.maxSnippetChars),
        );
        expect(item.snippet, startsWith('A B C '));
        expect(item.snippet, isNot(contains('\t')));
        expect(item.snippet, isNot(contains('\n')));
        expect(
          itemMetadata[ConnectorSnippetMetadataKeys.source],
          ConnectorSnippetSources.driveDescription,
        );
        expect(
          itemMetadata[ConnectorSnippetMetadataKeys.refreshedAt],
          now.toIso8601String(),
        );
        expect(
          itemMetadata[ConnectorSnippetMetadataKeys.providerUpdatedAt],
          '2026-06-24T09:30:00.000Z',
        );
      },
    );
  });
}

Future<ConnectorAccount> _seedAccount(
  ConnectorMetadataRepository repository, {
  required ConnectorProviderType provider,
}) {
  return repository.upsertAccount(
    accountUuid: 'account-${provider.storageValue}',
    provider: provider.storageValue,
    providerAccountIdHash: '${provider.storageValue}_account_hash',
    status: ConnectorAccountStatuses.connected,
    grantedScopes: const ['metadata.scope'],
    lastAuthAt: DateTime.utc(2026, 6, 24, 9),
  );
}

ConnectorMetadataSyncItem _item({
  ConnectorItemKind kind = ConnectorItemKind.message,
  required String providerItemId,
  String? title,
  String? snippet,
  String? mimeType,
  DateTime? providerUpdatedAt,
  Map<String, dynamic>? metadata,
}) {
  return ConnectorMetadataSyncItem(
    kind: kind,
    providerItemId: providerItemId,
    title: title,
    snippet: snippet,
    mimeType: mimeType,
    providerCreatedAt: DateTime.utc(2026, 6, 24, 8),
    providerUpdatedAt: providerUpdatedAt ?? DateTime.utc(2026, 6, 24, 9),
    stableHashSource: '$providerItemId-stable',
    versionToken: 'v1',
    metadata: metadata ?? const {'safeCount': 1},
  );
}

String _syncHash({
  required ConnectorProviderType provider,
  required ConnectorItemKind kind,
  required String scope,
  required String value,
}) {
  return sha256
      .convert(
        utf8.encode(
          'connector_metadata_v1:${provider.storageValue}:'
          '${kind.storageValue}:$scope:$value',
        ),
      )
      .toString();
}

class _FakeMetadataClient implements ConnectorMetadataProviderClient {
  _FakeMetadataClient({
    required this.provider,
    required this.supportedItemKinds,
  });

  @override
  final ConnectorProviderType provider;

  @override
  final Set<ConnectorItemKind> supportedItemKinds;

  final requests = <ConnectorMetadataPageRequest>[];
  final _queued = <ConnectorItemKind, List<Object>>{};
  Future<void> Function(ConnectorMetadataPageRequest request)? onFetch;
  int fetchContentCalls = 0;

  void enqueuePage(ConnectorItemKind kind, ConnectorMetadataPageResult result) {
    _queued.putIfAbsent(kind, () => []).add(result);
  }

  void enqueueError(ConnectorItemKind kind, Object error) {
    _queued.putIfAbsent(kind, () => []).add(error);
  }

  @override
  Future<ConnectorMetadataPageResult> fetchMetadataPage(
    ConnectorMetadataPageRequest request,
  ) async {
    requests.add(request);
    await onFetch?.call(request);
    final queue = _queued[request.itemKind];
    if (queue == null || queue.isEmpty) {
      return const ConnectorMetadataPageResult(items: []);
    }
    final next = queue.removeAt(0);
    if (next is ConnectorMetadataPageResult) return next;
    throw next;
  }
}

class _ReadFailingStore extends FakeConnectorSecureAccountStore {
  bool failReads = false;

  @override
  Future<String?> read(ConnectorSecretRef ref) async {
    if (failReads) throw SecureStorageException('PRIVATE_KEYCHAIN_ERROR');
    return super.read(ref);
  }
}
