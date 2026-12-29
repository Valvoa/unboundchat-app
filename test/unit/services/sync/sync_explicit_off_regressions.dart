// SPDX-License-Identifier: MIT
part of 'sync_service_test.dart';

class _ConsentReconnectTimer extends Mock implements Timer {}

void _registerExplicitOffRegressions() {
  for (final pushOnly in [false, true]) {
    for (final unreadable in [false, true]) {
      test(
        'inner consent blocks transfers pushOnly=$pushOnly unreadable=$unreadable',
        () async {
          final storage = MockSecureStorageService();
          var reads = 0;
          when(() => storage.read('sync_enabled')).thenAnswer((_) async {
            if (reads++ == 0) return 'true';
            if (unreadable) throw StateError('private-canary');
            return 'false';
          });
          final sut = await _buildSut(consentStorage: storage);
          addTearDown(() => _teardown(sut));
          final queued = await insertTestConversation(sut.db, title: 'queued');
          await sut.queueManager.enqueueConversation(
            conversationId: queued.id,
            operation: SyncOperation.create,
          );
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final result = await (pushOnly
              ? sut.service.pushOnly()
              : sut.service.sync());
          expect(sut.adapter.requestedTables, isEmpty);
          expect(result.success, isFalse);
          expect(
            sut.service.currentStatus.state,
            unreadable ? SyncState.error : SyncState.disabled,
          );
          expect(
            logs.where(
              (line) => line.contains(
                unreadable
                    ? 'event=sync.cycle.failed'
                    : 'reason=device_sync_disabled',
              ),
            ),
            hasLength(1),
          );
        },
      );
    }
  }

  test(
    'verified passphrase remains valid when migration consent is off',
    () async {
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) async => 'false');
      final sut = await _buildSut(consentStorage: storage);
      addTearDown(() => _teardown(sut));
      final verifier = await _legacyVerifier();
      when(() => sut.auth.getVerifier()).thenAnswer((_) async => verifier);
      expect(await sut.service.verifyPassphrase(), isTrue);
      expect(sut.adapter.requestedTables, isEmpty);
      verifyNever(() => sut.auth.beginArgon2idSyncCiphertextMigration());
      expect(sut.service.currentStatus.state, SyncState.disabled);
    },
  );

  test(
    'verified legacy item remains valid when migration consent is off',
    () async {
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) async => 'false');
      final sut = await _buildSut(consentStorage: storage);
      addTearDown(() => _teardown(sut));
      final row = await buildEncryptedConversationRow(
        sut.encryption,
        syncId: 'legacy-proof',
      );
      await sut.client.push(type: SyncEntityType.conversation, batch: [row]);
      expect(await sut.service.verifyPassphrase(), isTrue);
      verifyNever(() => sut.auth.beginArgon2idSyncCiphertextMigration());
      expect(sut.service.currentStatus.state, SyncState.disabled);
    },
  );

  test(
    'explicit off publishes disabled and receipts once per device generation',
    () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final storage = SecureStorageService(
        localDataIdentity: sut.db.localDataIdentity,
      );
      await storage.write('sync_enabled', 'false');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await sut.service.sync();
      await sut.service.pushOnly();
      await sut.service.subscribeToRealtimeUpdates();
      expect(sut.service.currentStatus.state, SyncState.disabled);
      expect(sut.adapter.requestedTables, isEmpty);
      expect(
        logs.where((line) => line.contains('reason=device_sync_disabled')),
        hasLength(1),
      );
      expect(logs.where((line) => line.contains('degraded')), isEmpty);
      final next = await _buildSut(
        userId: 'next-account',
        localDataIdentity: LocalDataIdentity.authenticated('next-account'),
      );
      addTearDown(() => _teardown(next));
      await SecureStorageService(
        localDataIdentity: next.db.localDataIdentity,
      ).write('sync_enabled', 'false');
      await next.service.sync();
      await next.service.pushOnly();
      expect(next.adapter.requestedTables, isEmpty);
      expect(next.service.currentStatus.state, SyncState.disabled);
      expect(
        logs.where((line) => line.contains('reason=device_sync_disabled')),
        hasLength(2),
      );
    },
  );
  for (final unreadable in [false, true]) {
    test(
      'failed reset revokes replacement key across restart unreadable=$unreadable',
      () async {
        final keyStorage = SecureStorageService(
          localDataIdentity: LocalDataIdentity.authenticated('user-abc'),
        );
        final encryption = createTestEncryptionService(
          secureStorage: keyStorage,
        );
        await encryption.initializeWithPassphrase(
          kTestSyncPassphrase,
          Uint8List.fromList(List.generate(32, (i) => i + 1)),
        );
        String? stored;
        var refuseRead = unreadable;
        final storage = MockSecureStorageService();
        when(() => storage.read('sync_enabled')).thenAnswer((_) async {
          if (refuseRead) throw StateError('private-canary');
          return stored;
        });
        when(() => storage.write('sync_enabled', any())).thenAnswer((
          call,
        ) async {
          stored = call.positionalArguments[1] as String;
        });
        when(() => storage.delete('sync_enabled')).thenAnswer((_) async {
          stored = null;
        });
        final sut = await _buildSut(
          consentStorage: storage,
          encryptionOverride: encryption,
        );
        addTearDown(() => _teardown(sut));
        when(
          () => sut.auth.setSyncEnabled(true),
        ).thenAnswer((_) => storage.write('sync_enabled', 'true'));
        when(() => sut.auth.markEncryptionNotReady()).thenReturn(null);
        final conv = await insertTestConversation(sut.db, title: 'local');
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.create,
        );
        final container = ProviderContainer(
          overrides: [
            syncServiceProvider.overrideWithValue(sut.service),
            syncAuthProvider.overrideWithValue(sut.auth),
            secureStorageProvider.overrideWithValue(storage),
          ],
        );
        addTearDown(container.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await sut.service.beginLocalAccountReset();
        await expectLater(
          container
              .read(settingsSyncControllerProvider)
              .completeLocalAccountReset(),
          throwsStateError,
        );
        refuseRead = false;
        expect(stored, isNull);
        expect(encryption.isInitialized, isFalse);
        expect(sut.service.isReady, isFalse);
        expect((await sut.service.pushOnly()).success, isFalse);
        final restored = createTestEncryptionService(secureStorage: keyStorage);
        expect(
          await restored.tryRestoreKey(),
          SyncKeyRestoreOutcome.materialAbsent,
        );
        final restarted = await _buildSut(
          consentStorage: storage,
          encryptionOverride: restored,
        );
        addTearDown(() => _teardown(restarted));
        expect(restarted.service.isReady, isFalse);
        expect((await restarted.service.pushOnly()).success, isFalse);
        expect(stored, isNull);
        expect(
          sut.adapter.requestedTables.where((t) => t != 'user_sync_profiles'),
          isEmpty,
        );
        expect(restarted.adapter.requestedTables, isEmpty);
        expect(
          logs.where((line) => line.contains('device_consent_repair')),
          isEmpty,
        );
        expect(logs, contains(contains('event=sync.cycle.failed')));
      },
    );
  }

  for (final failedReads in [1, 2]) {
    test(
      'production reset read failures=$failedReads cannot admit uploads',
      () async {
        String? stored = 'false';
        var reads = 0;
        final storage = MockSecureStorageService();
        when(() => storage.read('sync_enabled')).thenAnswer((_) async {
          if (reads++ < failedReads) throw StateError('private-canary');
          return stored;
        });
        when(() => storage.write('sync_enabled', any())).thenAnswer((
          call,
        ) async {
          stored = call.positionalArguments[1] as String;
        });
        when(() => storage.delete('sync_enabled')).thenAnswer((_) async {
          stored = null;
        });
        final sut = await _buildSut(consentStorage: storage);
        addTearDown(() => _teardown(sut));
        when(
          () => sut.auth.setSyncEnabled(true),
        ).thenAnswer((_) => storage.write('sync_enabled', 'true'));
        when(() => sut.auth.markEncryptionNotReady()).thenReturn(null);
        final conv = await insertTestConversation(sut.db, title: 'local');
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(conv.id)))
            .write(const ConversationsCompanion(pendingSync: Value(true)));
        await sut.queueManager.enqueueConversation(
          conversationId: conv.id,
          operation: SyncOperation.create,
        );
        final container = ProviderContainer(
          overrides: [
            syncServiceProvider.overrideWithValue(sut.service),
            syncAuthProvider.overrideWithValue(sut.auth),
            secureStorageProvider.overrideWithValue(storage),
          ],
        );
        addTearDown(container.dispose);
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        await sut.service.beginLocalAccountReset();
        await expectLater(
          container
              .read(settingsSyncControllerProvider)
              .completeLocalAccountReset(),
          throwsStateError,
        );
        expect(stored, 'false');
        sut.adapter.requestedTables.clear();
        expect((await sut.service.pushOnly()).success, isFalse);
        expect(sut.adapter.requestedTables, isEmpty);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          0,
        );
        expect(
          logs,
          contains(
            allOf(
              contains('event=sync.schedule_decision.trace'),
              contains('reason=device_sync_disabled'),
              contains('trigger=push_only'),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-canary')));
      },
    );
  }
  for (final value in ['false', null]) {
    test('production consent verification migration flag=$value', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final storage = SecureStorageService(
        localDataIdentity: sut.db.localDataIdentity,
      );
      if (value != null) await storage.write('sync_enabled', value);
      final verifier = await _legacyVerifier();
      when(() => sut.auth.getVerifier()).thenAnswer((_) async => verifier);
      when(
        () => sut.auth.beginArgon2idSyncCiphertextMigration(),
      ).thenAnswer((_) async => SyncCiphertextMigrationDisposition.ready);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(await sut.service.verifyPassphrase(), isTrue);
      if (value == 'false') {
        verifyNever(() => sut.auth.beginArgon2idSyncCiphertextMigration());
        expect(
          logs,
          contains(
            allOf(
              contains('reason=device_sync_disabled'),
              contains('trigger=ciphertext_migration'),
            ),
          ),
        );
      } else {
        verify(() => sut.auth.beginArgon2idSyncCiphertextMigration()).called(1);
      }
    });
  }
  for (final value in ['false', null, 'true', 'FALSE']) {
    test('production consent push-only flag=$value', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final storage = SecureStorageService(
        localDataIdentity: sut.db.localDataIdentity,
      );
      if (value != null) await storage.write('sync_enabled', value);
      final conv = await insertTestConversation(
        sut.db,
        title: 'private-sentinel',
      );
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conv.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.create,
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await sut.service.pushOnly();
      expect(result.success, value != 'false');
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        value == 'false' ? 0 : 1,
      );
      if (value == 'false') {
        expect(sut.adapter.requestedTables, isEmpty);
        expect(
          logs,
          contains(
            allOf(
              contains('reason=device_sync_disabled'),
              contains('trigger=push_only'),
            ),
          ),
        );
      }
      expect(logs.join(), isNot(contains('private-sentinel')));
    });

    test(
      'production consent read-marker flag=$value preserves pending',
      () async {
        final sut = await _buildSut();
        addTearDown(() => _teardown(sut));
        final storage = SecureStorageService(
          localDataIdentity: sut.db.localDataIdentity,
        );
        if (value != null) await storage.write('sync_enabled', value);
        final conv = await insertTestConversation(
          sut.db,
          title: 'private-sentinel',
        );
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(conv.id)))
            .write(const ConversationsCompanion(syncId: Value('read-consent')));
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final readAt = DateTime.utc(2026, 11, 15);
        await sut.service.syncLastReadAt(conv.id, readAt: readAt);
        expect(
          sut.server.rowCount(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
          ),
          value == 'false' ? 0 : 1,
        );
        if (value == 'false') {
          expect(sut.adapter.requestedTables, isEmpty);
          expect(
            logs,
            contains(
              allOf(
                contains('reason=device_sync_disabled'),
                contains('trigger=read_status'),
              ),
            ),
          );
          final pending =
              await (sut.db.select(sut.db.syncState)..where(
                    (t) =>
                        t.entityType.equals(CursorManager.readStatusRetryKey),
                  ))
                  .getSingle();
          expect(jsonDecode(pending.lastSyncCursor!)['ids'], contains(conv.id));
          await storage.write('sync_enabled', 'true');
          expect((await sut.service.sync()).success, isTrue);
          final remote = sut.server.findRow(
            userId: 'user-abc',
            type: SyncEntityType.conversation,
            syncId: 'read-consent',
          );
          expect(remote, isNotNull);
          final payload = await sut.encryption.decryptConversation(
            EncryptedSyncData(
              encryptedContent: remote!.encryptedContent,
              nonce: remote.nonce,
            ),
          );
          expect(
            DateTime.parse(payload['last_read_at'] as String).toUtc(),
            readAt,
          );
          expect(
            await (sut.db.select(sut.db.syncState)..where(
                  (t) => t.entityType.equals(CursorManager.readStatusRetryKey),
                ))
                .get(),
            isEmpty,
          );
        }
        expect(logs.join(), isNot(contains('private-sentinel')));
      },
    );

    for (final fail in [false, true]) {
      test(
        'production consent reset activation flag=$value failure=$fail',
        () async {
          final sut = await _buildSut();
          addTearDown(() => _teardown(sut));
          final storage = SecureStorageService(
            localDataIdentity: sut.db.localDataIdentity,
          );
          if (value != null) await storage.write('sync_enabled', value);
          Future<void> enableForReset([Matcher? matcher]) =>
              sut.auth.setSyncEnabled(
                true,
                ownRollback: any(named: 'ownRollback', that: matcher),
              );
          when(
            enableForReset,
          ).thenAnswer((_) => storage.write('sync_enabled', 'true'));
          when(
            () => sut.auth.setSyncEnabled(false),
          ).thenAnswer((_) => storage.write('sync_enabled', 'false'));
          when(() => sut.auth.markReady()).thenReturn(null);
          when(() => sut.auth.markEncryptionNotReady()).thenReturn(null);
          if (!fail) {
            await sut.client.writeProfile({
              'sync_version': 0,
              'is_deleted': false,
              'encryption_salt': 'OK',
            });
          }
          final container = ProviderContainer(
            overrides: [
              syncServiceProvider.overrideWithValue(sut.service),
              syncAuthProvider.overrideWithValue(sut.auth),
              secureStorageProvider.overrideWithValue(storage),
            ],
          );
          addTearDown(container.dispose);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          // Exercise explicit setup, which has not begun a remote reset.
          var sawActivationFence = false;
          sut.adapter.beforeSelect = (table) async {
            if (table != 'user_sync_profiles') return;
            verifyNever(enableForReset);
            sawActivationFence = true;
            expect(await storage.read('sync_enabled'), value);
            expect(sut.service.isWiping, isTrue);
            expect(sut.service.isReady, isFalse);
            expect((await sut.service.sync()).success, isFalse);
            expect((await sut.service.pushOnly()).success, isFalse);
            for (final event in ['sync.cycle.blocked', 'sync.push.blocked']) {
              expect(
                logs,
                contains(
                  allOf(
                    contains('event=$event'),
                    contains('reason=wipe_in_progress'),
                  ),
                ),
              );
            }
          };
          final activation = container
              .read(settingsSyncControllerProvider)
              .completeLocalAccountReset();
          if (fail) {
            await expectLater(activation, throwsStateError);
            expect(await storage.read('sync_enabled'), value);
            expect(sawActivationFence, isTrue);
            verifyNever(() => sut.auth.setSyncEnabled(true));
            verifyNever(enableForReset);
            verifyNever(() => sut.auth.markReady());
            expect(
              logs,
              contains(
                allOf(
                  contains('event=sync.cycle.failed'),
                  contains('trigger=reset_activation'),
                  contains('errorCode=operation_invalid_state'),
                ),
              ),
            );
          } else {
            await activation;
            expect(await storage.read('sync_enabled'), 'true');
            expect(sawActivationFence, isTrue);
            expect(sut.service.isWiping, isFalse);
            verify(() => enableForReset(isNotNull)).called(1);
            verify(() => sut.auth.markReady()).called(1);
            expect(
              logs,
              contains(
                allOf(
                  contains('event=sync.cycle.ok'),
                  contains('trigger=reset_activation'),
                ),
              ),
            );
          }
        },
      );
    }
  }
  for (final value in ['false', null, 'true', 'FALSE']) {
    test('production consent manual settings sync flag=$value', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final storage = SecureStorageService(
        localDataIdentity: sut.db.localDataIdentity,
      );
      if (value != null) await storage.write('sync_enabled', value);
      final conv = await insertTestConversation(sut.db, title: 'local');
      await (sut.db.update(sut.db.conversations)
            ..where((t) => t.id.equals(conv.id)))
          .write(const ConversationsCompanion(pendingSync: Value(true)));
      await sut.queueManager.enqueueConversation(
        conversationId: conv.id,
        operation: SyncOperation.create,
      );
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: 'remote',
            title: 'remote',
          ),
        ],
      );
      final container = ProviderContainer(
        overrides: [syncServiceProvider.overrideWithValue(sut.service)],
      );
      addTearDown(container.dispose);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await container
          .read(settingsSyncControllerProvider)
          .sync();
      expect(result.success, value != 'false');
      expect(
        sut.server.rowCount(
          userId: 'user-abc',
          type: SyncEntityType.conversation,
        ),
        value == 'false' ? 1 : 2,
      );
      expect(
        (await sut.db.select(sut.db.conversations).get()).length,
        value == 'false' ? 1 : 2,
      );
      if (value == 'false') {
        expect(logs, contains(contains('reason=device_sync_disabled')));
      }
    });
  }

  for (final path in [
    'manual',
    'push_only',
    'read_status',
    'realtime_subscribe',
    'realtime_pull',
    'ciphertext_migration',
  ]) {
    test('production unreadable consent blocks $path', () async {
      final storage = MockSecureStorageService();
      var unreadable = false;
      when(() => storage.read('sync_enabled')).thenAnswer((_) async {
        if (unreadable) throw StateError('private-canary');
        return 'false';
      });
      final sut = await _buildSut(consentStorage: storage);
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      if (path == 'realtime_pull') {
        when(() => storage.read('sync_enabled')).thenAnswer((_) async {
          if (unreadable) throw StateError('private-canary');
          return 'true';
        });
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
      }
      final logs = <String>[];
      final stopped = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('event=sync.realtime_unsubscribe.ok') &&
            !stopped.isCompleted) {
          stopped.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      unreadable = true;
      sut.adapter.requestedTables.clear();
      if (path == 'manual') {
        expect((await sut.service.sync()).success, isFalse);
      } else if (path == 'push_only') {
        expect((await sut.service.pushOnly()).success, isFalse);
      } else if (path == 'read_status') {
        final conv = await insertTestConversation(sut.db, title: 'local');
        await (sut.db.update(sut.db.conversations)
              ..where((t) => t.id.equals(conv.id)))
            .write(const ConversationsCompanion(syncId: Value('unreadable')));
        await sut.service.syncLastReadAt(
          conv.id,
          readAt: DateTime.utc(2026, 11, 15),
        );
      } else if (path == 'ciphertext_migration') {
        final verifier = await _legacyVerifier();
        when(() => sut.auth.getVerifier()).thenAnswer((_) async => verifier);
        expect(await sut.service.verifyPassphrase(), isTrue);
        verifyNever(() => sut.auth.beginArgon2idSyncCiphertextMigration());
      } else if (path == 'realtime_subscribe') {
        expect(await sut.service.subscribeToRealtimeUpdates(), isFalse);
      } else {
        await sut.client.incrementSyncVersion();
        await stopped.future.timeout(const Duration(seconds: 30));
      }
      expect(sut.adapter.requestedTables, isEmpty);
      expect(sut.service.currentStatus.state, SyncState.error);
      expect(
        logs.where((line) => line.contains('event=sync.cycle.failed')),
        hasLength(1),
      );
      expect(logs.join(), isNot(contains('private-canary')));
      expect(logs.join(), isNot(contains('reason=device_sync_disabled')));
      expect(logs.join(), isNot(contains('device_consent_repair')));
      await sut.service.pushOnly();
      expect(
        logs.where((line) => line.contains('event=sync.cycle.failed')),
        hasLength(1),
      );
      unreadable = false;
      when(() => storage.read('sync_enabled')).thenAnswer((_) async => 'false');
      await sut.service.pushOnly();
      expect(sut.service.currentStatus.state, SyncState.disabled);
    });
  }

  test(
    'production consent service pull rechecks after notification admission',
    () async {
      final storage = MockSecureStorageService();
      var reads = 0;
      when(
        () => storage.read('sync_enabled'),
      ).thenAnswer((_) async => ++reads <= 3 ? null : 'false');
      final sut = await _buildSut(consentStorage: storage);
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
      final logs = <String>[];
      final unsubscribed = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('event=sync.realtime_unsubscribe.ok') &&
            !unsubscribed.isCompleted) {
          unsubscribed.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: 'remote',
            title: 'remote',
          ),
        ],
      );
      await unsubscribed.future.timeout(const Duration(seconds: 30));
      expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      expect(
        logs,
        contains(
          allOf(
            contains('reason=device_sync_disabled'),
            contains('trigger=realtime_pull'),
          ),
        ),
      );
      expect(logs, contains(contains('event=sync.realtime_unsubscribe.ok')));
    },
  );

  test(
    'production realtime missing flag preserves master subscription and pull',
    () async {
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) async => null);
      final sut = await _buildSut(consentStorage: storage);
      addTearDown(() => _teardown(sut));
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      final pulled = Completer<void>();
      final logs = <String>[];
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('event=sync.pull.ok') &&
            line.contains('trigger=realtime') &&
            !pulled.isCompleted) {
          pulled.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: 'missing-consent-remote',
            title: 'remote',
          ),
        ],
      );
      await pulled.future.timeout(const Duration(seconds: 30));
      expect(await sut.db.select(sut.db.conversations).get(), hasLength(1));
      expect(
        logs.where((line) => line.contains('event=sync.cycle.failed')),
        isEmpty,
      );
      verifyNever(() => storage.write('sync_enabled', any()));
    },
  );

  for (final trigger in ['startup', 'reconnect', 'subscribed']) {
    test('production consent realtime $trigger blocks remote pull', () async {
      final sut = await _buildSut();
      addTearDown(() => _teardown(sut));
      final storage = SecureStorageService(
        localDataIdentity: sut.db.localDataIdentity,
      );
      await sut.client.writeProfile({
        'sync_version': 0,
        'is_deleted': false,
        'encryption_salt': 'OK',
      });
      final logs = <String>[];
      final unsubscribed = Completer<void>();
      AppLogger.instance.installSessionSink((line) {
        logs.add(line);
        if (line.contains('event=sync.realtime_unsubscribe.ok') &&
            !unsubscribed.isCompleted) {
          unsubscribed.complete();
        }
      });
      addTearDown(AppLogger.instance.clearSessionSink);
      if (trigger != 'startup') {
        expect(await sut.service.subscribeToRealtimeUpdates(), isTrue);
      }
      logs.clear();
      sut.adapter.requestedTables.clear();
      await storage.write('sync_enabled', 'false');
      if (trigger == 'reconnect') {
        void Function()? reconnect;
        // Capture and drive the reconnect clock without waiting on real time.
        await Zone.current
            .fork(
              specification: ZoneSpecification(
                createTimer: (self, parent, zone, duration, callback) {
                  if (duration == const Duration(seconds: 5)) {
                    reconnect = callback;
                    return _ConsentReconnectTimer();
                  }
                  return parent.createTimer(zone, duration, callback);
                },
              ),
            )
            .run(
              () => sut.adapter.emitRealtimeStatus(
                RealtimeSubscribeStatus.channelError,
              ),
            );
        expect(reconnect, isNotNull);
        reconnect!();
        await unsubscribed.future.timeout(const Duration(seconds: 30));
      }
      if (trigger == 'startup') {
        expect(await sut.service.subscribeToRealtimeUpdates(), isFalse);
      }
      if (trigger != 'subscribed') {
        expect(sut.adapter.requestedTables, isEmpty);
      }
      await sut.client.push(
        type: SyncEntityType.conversation,
        batch: [
          await buildEncryptedConversationRow(
            sut.encryption,
            syncId: 'remote-off',
            title: 'remote',
          ),
        ],
      );
      if (trigger == 'subscribed') {
        await unsubscribed.future.timeout(const Duration(seconds: 30));
      }
      expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      expect(logs, contains(contains('reason=device_sync_disabled')));
      if (trigger == 'subscribed') {
        expect(logs, contains(contains('event=sync.realtime_unsubscribe.ok')));
        final before = logs
            .where((line) => line.contains('reason=device_sync_disabled'))
            .length;
        await sut.client.incrementSyncVersion();
        expect(
          logs
              .where((line) => line.contains('reason=device_sync_disabled'))
              .length,
          before,
        );
        expect(await sut.db.select(sut.db.conversations).get(), isEmpty);
      }
    });
  }
}
