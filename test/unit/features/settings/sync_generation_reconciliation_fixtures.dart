// SPDX-License-Identifier: MIT
part of 'settings_sync_controller_reconciliation_test.dart';

final class _ReconciliationPaths extends Fake
    with MockPlatformInterfaceMixin
    implements PathProviderPlatform {
  _ReconciliationPaths(this.root);
  final String root;
  @override
  Future<String?> getApplicationSupportPath() async => root;
  @override
  Future<String?> getTemporaryPath() async => p.join(root, 'native-temp');
  @override
  Future<String?> getApplicationDocumentsPath() async =>
      p.join(root, 'documents');
  @override
  Future<String?> getDownloadsPath() async => p.join(root, 'downloads');
}

final class _ReconciliationPersistence implements LocalDataIdentityPersistence {
  _ReconciliationPersistence(this.identity);
  LocalDataIdentity identity;
  @override
  Future<LocalDataIdentity> read() async => identity;
  @override
  Future<void> write(LocalDataIdentity value) async => identity = value;
}

final class _ReconciliationBackup extends Mock implements BackupService {}

final class _ReconciliationScheduler extends Mock implements BackupScheduler {}

final class _ReconciliationAuth extends Mock implements GoTrueClient {
  _ReconciliationAuth(GoTrueClient base) : session = base.currentSession!;
  Session session;
  final changes = StreamController<AuthState>.broadcast(sync: true);
  @override
  Session get currentSession => session;
  @override
  User get currentUser => session.user;
  @override
  Stream<AuthState> get onAuthStateChange => changes.stream;
  void rotateToken() {
    session = Session(
      accessToken: 'synthetic-fresh-token',
      tokenType: 'bearer',
      user: session.user,
    )..expiresAt = DateTime.utc(2099).millisecondsSinceEpoch ~/ 1000;
    changes.add(AuthState(AuthChangeEvent.tokenRefreshed, session));
  }

  @override
  Future<AuthResponse> refreshSession([String? refreshToken]) async =>
      AuthResponse(session: session, user: session.user);
}

final class _ReconciliationAdapter extends FakeSupabaseAdapter {
  _ReconciliationAdapter(super.client) {
    rotatingAuth = _ReconciliationAuth(super.auth);
  }
  late final _ReconciliationAuth rotatingAuth;
  @override
  GoTrueClient get auth => rotatingAuth;
}

final class _ReconciliationFixture {
  _ReconciliationFixture(
    this.root,
    this.previousPaths,
    this.container,
    this.secure,
    this.server,
    this.adapter,
  );
  final Directory root;
  final PathProviderPlatform previousPaths;
  final ProviderContainer container;
  final Map<String, String> secure;
  final FakeSyncServer server;
  final _ReconciliationAdapter adapter;
  bool refuseGenerationWrite = false;
  int refusedWrites = 0;
  final databases = <AppDatabase>[];

  static Future<_ReconciliationFixture> create({
    bool startGuest = false,
    TaskReminderNativeFixture? nativeNotifications,
  }) async {
    final root = await Directory.systemTemp.createTemp(
      'settings-reset-fixture-',
    );
    final previousPaths = PathProviderPlatform.instance;
    PathProviderPlatform.instance = _ReconciliationPaths(root.path);
    AppDirectories.clearCache();
    SharedPreferences.setMockInitialValues({});
    // Account switches now retire E2E authority through the native key store,
    // separately from the injected sync-account storage below.
    FlutterSecureStorage.setMockInitialValues({});
    final identity = LocalDataIdentity.authenticated('settings-reset-owner');
    final server = FakeSyncServer.entitled();
    final client = server.newClient(userId: identity.userId!);
    final salt = base64Encode(List<int>.filled(32, 7));
    for (var generation = 1; generation <= 5; generation++) {
      final reset = await client.wipeAllSyncData();
      await client.writeProfile({
        'id': identity.userId,
        'encryption_salt': salt,
        'is_deleted': false,
      });
      client.completeEncryptionIdentityInitialization(
        resetNonce: reset['reset_nonce'] as String,
        resetGeneration: generation,
      );
    }
    final adapter = _ReconciliationAdapter(client);
    final secure = <String, String>{'sync_reset_generation': '4'};
    final storage = MockSecureStorageService();
    when(() => storage.localDataIdentity).thenReturn(identity);
    when(storage.deleteAccountNamespace).thenAnswer((_) async {
      secure.clear();
    });
    when(() => storage.read(any())).thenAnswer(
      (invocation) async => secure[invocation.positionalArguments[0] as String],
    );
    when(() => storage.delete(any())).thenAnswer(
      (invocation) async =>
          secure.remove(invocation.positionalArguments[0] as String),
    );
    final backup = _ReconciliationBackup();
    when(backup.recoverPendingRestore).thenAnswer((_) async {});
    when(backup.protectCommittedMediaRestore).thenAnswer((_) async {});
    final scheduler = _ReconciliationScheduler();
    when(scheduler.unbindActiveIdentity).thenAnswer((_) async {});
    when(scheduler.rebindActiveIdentity).thenAnswer((_) async {});
    late _ReconciliationFixture fixture;
    late ProviderContainer container;
    container = ProviderContainer(
      overrides: [
        localDataIdentityPersistenceProvider.overrideWithValue(
          _ReconciliationPersistence(identity),
        ),
        databaseProvider.overrideWith((ref) {
          final database = AppDatabase.forTesting(
            NativeDatabase(
              File(
                p.join(
                  root.path,
                  'reset.${ref.watch(localDataIdentityProvider).namespace ?? 'guest'}.sqlite',
                ),
              ),
            ),
            localDataIdentity: ref.watch(localDataIdentityProvider),
          );
          fixture.databases.add(database);
          return database;
        }),
        conversationRepositoryProvider.overrideWith(
          (ref) => ConversationRepositoryImpl(ref.watch(databaseProvider)),
        ),
        secureStorageProvider.overrideWithValue(storage),
        taskReminderServiceProvider.overrideWithValue(
          AgentReminderService(
            channelName: () => 'Fixture reminders',
            channelDescription: () => 'Fixture device notifications',
            notifications: nativeNotifications ?? TaskReminderNativeFixture(),
            platform: TargetPlatform.android,
            notificationPermissionStatus: () async => true,
            requestNotificationPermission: () async {
              fail('Background reconciliation must not prompt for permission');
            },
          ),
        ),
        backupServiceProvider.overrideWithValue(backup),
        settingsBackupSchedulerProvider.overrideWithValue(scheduler),
        localDataPartitionHooksProvider.overrideWith(
          RiverpodLocalDataPartitionHooks.new,
        ),
        syncAuthProvider.overrideWith((ref) {
          final auth = SyncAuthService(
            supabaseClient: adapter,
            secureStorage: storage,
            deviceSessionProbe: () async => true,
            deviceRegistration: () async {},
            ownershipGuard: SyncIdentityGuard(
              identity: identity,
              currentSupabaseUserId: () => adapter.auth.currentUser?.id,
              partitionStatus: () =>
                  ref.read(localDataPartitionControllerProvider).status,
            ),
          );
          ref.onDispose(auth.dispose);
          return auth;
        }),
      ],
    );
    fixture = _ReconciliationFixture(
      root,
      previousPaths,
      container,
      secure,
      server,
      adapter,
    );
    when(
      () => storage.localDataIdentity,
    ).thenAnswer((_) => container.read(localDataIdentityProvider));
    when(() => storage.write(any(), any())).thenAnswer((invocation) async {
      final key = invocation.positionalArguments[0] as String;
      if (key == 'sync_reset_generation' && fixture.refuseGenerationWrite) {
        fixture.refusedWrites++;
        throw const FileSystemException('synthetic secure write refusal');
      }
      secure[key] = invocation.positionalArguments[1] as String;
    });
    await container
        .read(localDataIdentityProvider.notifier)
        .initializeFromRestoredSession(startGuest ? null : identity.userId);
    container.read(localDataPartitionControllerProvider);
    return fixture;
  }

  Future<void> dispose() async {
    container.dispose();
    FlutterSecureStorage.setMockInitialValues({});
    for (final database in databases) {
      await database.close();
    }
    await adapter.rotatingAuth.changes.close();
    PathProviderPlatform.instance = previousPaths;
    AppDirectories.clearCache();
    await root.delete(recursive: true);
  }
}

void _registerRecoveryFixtures() {
  test(
    'default account database erasure resolves the named identity API',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final identity = LocalDataIdentity.authenticated('settings-reset-owner');
      final other = LocalDataIdentity.authenticated('other-reset-owner');
      final account = await AppDatabase.getDatabaseFile(identity: identity);
      final guest = await AppDatabase.getDatabaseFile();
      final otherAccount = await AppDatabase.getDatabaseFile(identity: other);
      final artifacts = [
        account,
        File('${account.path}-wal'),
        File('${account.path}.restore-staged-fixture'),
      ];
      for (final file in artifacts) {
        await file.writeAsString('synthetic-account-artifact');
      }
      await guest.writeAsString('synthetic-guest-artifact');
      await otherAccount.writeAsString('synthetic-other-account-artifact');
      var keyErased = false;
      await eraseLocalDataAccountDatabaseArtifacts(
        identity,
        encryptionKeyEraser: (owner) async {
          expect(owner, identity);
          for (final file in artifacts) {
            expect(await file.exists(), isFalse);
          }
          keyErased = true;
        },
      );
      expect(keyErased, isTrue);
      expect(await guest.readAsString(), 'synthetic-guest-artifact');
      expect(
        await otherAccount.readAsString(),
        'synthetic-other-account-artifact',
      );
    },
  );

  test(
    'stale cloud choice is rejected before discard or durable marker write',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final db = container.read(databaseProvider);
      await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'must survive stale choice'),
          );
      await expectLater(
        container
            .read(settingsSyncControllerProvider)
            .applyGenerationCloudWins(
              SettingsGenerationReauthentication(
                salt: Uint8List.fromList(List<int>.filled(32, 8)),
                fromGeneration: 4,
                toGeneration: 5,
              ),
            ),
        throwsA(isA<StateError>()),
      );
      expect(
        (await db.select(db.conversations).get()).single.title,
        'must survive stale choice',
      );
      expect(await db.select(db.syncGenerationReconciliations).get(), isEmpty);
      expect(fixture.secure['sync_reset_generation'], '4');
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isFalse,
      );
    },
  );

  test(
    'explicit controller Retry uses fresh owner after Settings disposal and token refresh',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final container = fixture.container;
      fixture.refuseGenerationWrite = true;
      await expectLater(
        container
            .read(settingsSyncControllerProvider)
            .applyGenerationCloudWins(
              SettingsGenerationReauthentication(
                salt: Uint8List.fromList(List<int>.filled(32, 7)),
                fromGeneration: 4,
                toGeneration: 5,
              ),
            ),
        throwsA(isA<StateError>()),
      );
      final blocked = container.read(databaseProvider);
      await blocked
          .into(blocked.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'preserved committed state'),
          );
      container.invalidate(settingsSyncControllerProvider);
      fixture.adapter.rotatingAuth.rotateToken();
      await container.pump();
      fixture.refuseGenerationWrite = false;
      expect(
        await container
            .read(localDataPartitionControllerProvider.notifier)
            .retryFailedOperation(),
        isTrue,
      );
      final rebuilt = container.read(databaseProvider);
      expect(
        (await rebuilt.select(rebuilt.conversations).get()).single.title,
        'preserved committed state',
      );
      expect(
        await rebuilt.select(rebuilt.syncGenerationReconciliations).get(),
        isEmpty,
      );
      expect(fixture.secure['sync_reset_generation'], '5');
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
    },
  );

  test(
    'normal account switch recovers target marker while admission remains closed',
    () async {
      final fixture = await _ReconciliationFixture.create(startGuest: true);
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final target = LocalDataIdentity.authenticated('settings-reset-owner');
      final incoming = AppDatabase.forTesting(
        NativeDatabase(
          File(p.join(fixture.root.path, 'reset.${target.namespace}.sqlite')),
        ),
        localDataIdentity: target,
      );
      await incoming
          .into(incoming.syncGenerationReconciliations)
          .insert(
            SyncGenerationReconciliationsCompanion.insert(
              id: const Value(1),
              fromGeneration: const Value(4),
              toGeneration: 5,
              saltBase64: base64Encode(List<int>.filled(32, 7)),
              phase: 'discarded',
            ),
          );
      await incoming.close();
      final readStarted = Completer<void>();
      final releaseRead = Completer<void>();
      fixture.server.onProfileReadStarted = () {
        if (!readStarted.isCompleted) readStarted.complete();
      };
      fixture.server.profileReadBarrier = releaseRead.future;
      final switched = container
          .read(localDataPartitionControllerProvider.notifier)
          .switchTo(target);
      try {
        await readStarted.future.timeout(const Duration(seconds: 5));
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isFalse,
        );
        expect(
          () => container
              .read(localDataWorkAdmissionBarrierProvider)
              .acquire(target),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        expect(fixture.secure['sync_reset_generation'], '4');
        releaseRead.complete();
        expect((await switched).isReady, isTrue);
        final rebuilt = container.read(databaseProvider);
        expect(rebuilt.localDataIdentity, target);
        expect(
          await rebuilt.select(rebuilt.syncGenerationReconciliations).get(),
          isEmpty,
        );
        expect(fixture.secure['sync_reset_generation'], '5');
      } finally {
        if (!releaseRead.isCompleted) releaseRead.complete();
        await switched;
        fixture.server.profileReadBarrier = null;
        fixture.server.onProfileReadStarted = null;
      }
    },
  );

  test(
    'whole-account erasure consumes reset ownership without cloud adoption',
    () async {
      final native = TaskReminderNativeFixture();
      final fixture = await _ReconciliationFixture.create(
        nativeNotifications: native,
      );
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final db = container.read(databaseProvider);
      await db
          .into(db.syncGenerationReconciliations)
          .insert(
            SyncGenerationReconciliationsCompanion.insert(
              id: const Value(1),
              fromGeneration: const Value(4),
              toGeneration: 5,
              saltBase64: base64Encode(List<int>.filled(32, 7)),
              phase: 'discarded',
            ),
          );
      await db
          .into(db.runtimeV2FileCleanupIntents)
          .insert(
            RuntimeV2FileCleanupIntentsCompanion.insert(
              fileUuid: '050271fb-0245-444a-8000-000000000001',
            ),
          );
      await db
          .into(db.runtimeV2SyncAliases)
          .insert(
            RuntimeV2SyncAliasesCompanion.insert(
              entityType: 'agent_skill',
              remoteSyncId: 'old-stock',
              localEntityId: 1,
            ),
          );
      var remoteReads = 0;
      fixture.server.onProfileReadStarted = () => remoteReads++;
      final erasedIdentity = db.localDataIdentity;
      final databaseKey = localDataPreferenceKey(
        erasedIdentity,
        'database_encryption_key_v1',
      );
      // Bind the actual platform key-store deletion used after DB close. This
      // is independent of the injected account SecureStorageService above.
      FlutterSecureStorage.setMockInitialValues({
        databaseKey: List.filled(64, 'a').join(),
      });
      addTearDown(() => FlutterSecureStorage.setMockInitialValues({}));
      final canonicalDatabaseFile = await AppDatabase.getDatabaseFile(
        identity: erasedIdentity,
      );
      final canonicalSidecar = File('${canonicalDatabaseFile.path}-wal');
      await canonicalDatabaseFile.writeAsString('synthetic-account-artifact');
      await canonicalSidecar.writeAsString('synthetic-account-sidecar');
      var inspectedErasedDatabase = false;
      final guestInventoryStarted = Completer<void>();
      final releaseGuestInventory = Completer<void>();
      native.beforeInventory = () async {
        if (container.read(localDataIdentityProvider).isGuest) {
          if (!guestInventoryStarted.isCompleted) {
            guestInventoryStarted.complete();
          }
          await releaseGuestInventory.future;
        }
      };
      final deletion = container
          .read(localDataPartitionControllerProvider.notifier)
          .deleteActiveAccountAndSwitchToGuest(
            expectedIdentity: erasedIdentity,
            deleteRemoteAccount: () async {},
            clearAuthStorage: () async {},
            finalizeDeletion: () async {
              expect(await canonicalDatabaseFile.exists(), isFalse);
              expect(await canonicalSidecar.exists(), isFalse);
              // The controller has closed the old graph. Inspect its actual
              // persisted fixture DB, rather than bypassing erasure authority.
              final file = File(
                p.join(
                  fixture.root.path,
                  'reset.${erasedIdentity.namespace}.sqlite',
                ),
              );
              expect(await file.exists(), isTrue);
              final erased = AppDatabase.forTesting(
                NativeDatabase(file),
                localDataIdentity: erasedIdentity,
              );
              try {
                expect(
                  await erased
                      .select(erased.syncGenerationReconciliations)
                      .get(),
                  isEmpty,
                );
                expect(
                  await erased.select(erased.runtimeV2FileCleanupIntents).get(),
                  isEmpty,
                );
                expect(
                  await erased.select(erased.runtimeV2SyncAliases).get(),
                  isEmpty,
                );
                inspectedErasedDatabase = true;
              } finally {
                await erased.close();
              }
            },
          );
      try {
        await guestInventoryStarted.future.timeout(const Duration(seconds: 5));
        expect(
          container.read(localDataPartitionControllerProvider).isReady,
          isFalse,
        );
        expect(
          () => container
              .read(localDataWorkAdmissionBarrierProvider)
              .acquire(const LocalDataIdentity.guest()),
          throwsA(isA<LocalDataWorkAdmissionException>()),
        );
        releaseGuestInventory.complete();
        final result = await deletion;
        expect(result.isReady, isTrue, reason: result.errorCode);
        expect(result.activeIdentity.isGuest, isTrue);
        expect(inspectedErasedDatabase, isTrue);
        expect(
          await const FlutterSecureStorage().read(key: databaseKey),
          equals(null),
        );
        expect(remoteReads, 0);
        expect(container.exists(syncAuthProvider), isFalse);
      } finally {
        if (!releaseGuestInventory.isCompleted) {
          releaseGuestInventory.complete();
        }
        await deletion;
        native.beforeInventory = null;
      }
    },
  );

  test(
    'committed secure adoption refusal retains marker and fresh startup owner never repeats discard',
    () async {
      final fixture = await _ReconciliationFixture.create();
      addTearDown(fixture.dispose);
      final container = fixture.container;
      final db = container.read(databaseProvider);
      await db
          .into(db.conversations)
          .insert(ConversationsCompanion.insert(title: 'before reset'));
      fixture.refuseGenerationWrite = true;
      await expectLater(
        container
            .read(settingsSyncControllerProvider)
            .applyGenerationCloudWins(
              SettingsGenerationReauthentication(
                salt: Uint8List.fromList(List<int>.filled(32, 7)),
                fromGeneration: 4,
                toGeneration: 5,
              ),
            ),
        throwsA(isA<StateError>()),
      );
      final blocked = container.read(databaseProvider);
      expect(await blocked.select(blocked.conversations).get(), isEmpty);
      expect(
        await blocked.select(blocked.syncGenerationReconciliations).get(),
        hasLength(1),
      );
      expect(fixture.refusedWrites, 1);
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isFalse,
      );
      // This row stands for new local-only state retained after the committed
      // choice. Recovery must resume that choice and never call discard again.
      await blocked
          .into(blocked.conversations)
          .insert(
            ConversationsCompanion.insert(title: 'retained after commit'),
          );
      fixture.refuseGenerationWrite = false;
      await resumePendingSyncGenerationReconciliation(
        container,
        isCurrent: () => true,
      );
      final rebuilt = container.read(databaseProvider);
      expect(
        (await rebuilt.select(rebuilt.conversations).get()).single.title,
        'retained after commit',
      );
      expect(
        await rebuilt.select(rebuilt.syncGenerationReconciliations).get(),
        isEmpty,
      );
      expect(fixture.secure['sync_reset_generation'], '5');
      expect(
        container.read(localDataPartitionControllerProvider).isReady,
        isTrue,
      );
    },
  );
}
