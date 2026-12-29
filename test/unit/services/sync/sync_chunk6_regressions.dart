// SPDX-License-Identifier: MIT
part of 'sync_service_test.dart';

void _registerSyncChunk6Regressions() {
  for (final phase in [
    'profile',
    'page',
    'workspace',
    'attachments',
    'rewrite',
    'rewrite_response',
  ]) {
    test(
      'chunk6 migration bounds stalled $phase and retains unknown writes',
      () async {
        final sut = await _buildSut(
          timeouts: const SyncTimeouts(
            read: Duration(milliseconds: 80),
            write: Duration(milliseconds: 80),
          ),
        );
        addTearDown(() => _teardown(sut));
        await sut.client.writeProfile({
          'updated_at': DateTime.utc(2026).toIso8601String(),
        });
        final row = await buildEncryptedConversationRow(
          sut.encryption,
          syncId: 'chunk6-legacy',
          title: 'private-chunk6-canary',
        );
        await sut.client.push(type: SyncEntityType.conversation, batch: [row]);
        when(
          () => sut.auth.beginArgon2idSyncCiphertextMigration(),
        ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.migrate);
        final stalled = Completer<void>();
        final entered = Completer<void>();
        var rewrites = 0;
        var commits = 0;
        when(
          () => sut.auth.completeArgon2idSyncCiphertextMigration(
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
            profileCiphertexts: any(named: 'profileCiphertexts'),
            profileUpdatedAt: any(named: 'profileUpdatedAt'),
            legacyBlobCount: any(named: 'legacyBlobCount'),
          ),
        ).thenAnswer((_) async {
          commits++;
        });
        sut.adapter.beforeSelect = (table) async {
          if ((phase == 'profile' && table == 'user_sync_profiles') ||
              (phase == 'page' && table == 'sync_folders') ||
              (phase == 'workspace' && table == 'sync_workspace_files') ||
              (phase == 'attachments' && table == 'sync_attachments')) {
            if (!entered.isCompleted) entered.complete();
            await stalled.future;
          }
        };
        sut.adapter.beforeRpc = (function) async {
          if (function == 'rewrite_sync_ciphertext') {
            rewrites++;
            if (phase == 'rewrite') {
              if (!entered.isCompleted) entered.complete();
              await stalled.future;
            }
          }
        };
        sut.adapter.afterRpc = (function) async {
          if (function == 'rewrite_sync_ciphertext' &&
              phase == 'rewrite_response') {
            if (!entered.isCompleted) entered.complete();
            await stalled.future;
          }
        };
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final cycle = sut.service.sync();
        await entered.future;
        try {
          final result = await cycle.timeout(const Duration(seconds: 2));
          expect(result.success, isFalse);
          expect(sut.service.isSyncing, isFalse);
          expect(commits, 0);
          expect(
            logs.any((line) => line.contains('step=legacy_retired')),
            isFalse,
          );
          expect(
            logs.any(
              (line) => line.contains(
                'event=sync.${phase.startsWith('rewrite') ? 'push' : 'pull'}.timed_out ',
              ),
            ),
            isTrue,
          );
          expect(logs.join(), isNot(contains('private-chunk6-canary')));
          // Retry cannot overtake an unknown rewrite or retire the legacy key.
          if (phase.startsWith('rewrite')) {
            final retry = await sut.service.sync();
            expect(retry.success, isFalse);
            expect(rewrites, 1);
            expect(commits, 0);
          }
          await sut.service.beginLocalDataPartitionSwitch().timeout(
            const Duration(seconds: 1),
          );
          expect(sut.service.isWiping, isTrue);
        } finally {
          stalled.complete();
          await cycle;
        }
        sut.service.endDatabaseRestore();
        sut.adapter.beforeSelect = null;
        sut.adapter.beforeRpc = null;
        sut.adapter.afterRpc = null;
        // A late successful rewrite is reconciled by reading the remote row.
        expect((await sut.service.sync()).success, isTrue);
        expect(commits, 1);
      },
    );
  }

  test(
    'chunk6 realtime cleanup stays observable without blocking convergence',
    () async {
      final sut = await _buildSut(includeRuntimeV2: true);
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      final store =
          sut.adapter.createPresignedS3BlobStore() as GenerationRemoteBlobStore;
      await store.putGenerationObject(
        'user-abc/workspace/cleanup-only/file',
        Uint8List.fromList([1]),
        resetGeneration: 0,
      );
      expect(await store.getCleanupPendingCount(), 1);
      expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
      final done = sut.service.statusStream.firstWhere(
        (status) => status.lastSyncTime != null,
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: 'cleanup-realtime',
            title: 'cleanup',
          ),
        ],
      );
      final status = await done.timeout(const Duration(seconds: 3));
      expect(status.state, SyncState.idle);
      expect(status.reason, SyncStatusReason.complete);
      expect(status.pendingChanges, 0);
      expect(status.remainingWork.serverCleanup, 1);
      expect(status.remainingWork.pending, 0);
    },
  );
}
