// SPDX-License-Identifier: MIT
part of 'settings_sync_service_test.dart';

void _registerDebouncedConsentRegressions() {
  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
    SharedPreferences.setMockInitialValues({});
  });
  testWidgets(
    'retained settings recover when consent changes during a slow read',
    (tester) async {
      var consent = false;
      final blockedRead = Completer<String?>();
      final storage = MockSecureStorageService();
      var reads = 0;
      when(() => storage.read('sync_enabled')).thenAnswer((_) {
        if (reads++ == 0) return blockedRead.future;
        return Future.value('true');
      });
      final settings = _MockSettingsSyncService(promptSnapshotAvailable: false);
      when(
        () => settings.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => settings.incrementSyncVersionForSettings(),
      ).thenAnswer((_) async {});
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          syncServiceProvider.overrideWithValue(MockSyncService()),
          settingsSyncServiceProvider.overrideWithValue(settings),
          syncAccessProvider.overrideWithValue(true),
          isSyncReadyProvider.overrideWithValue(false),
          syncEnabledProvider.overrideWith((ref) async => consent),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(syncEnabledProvider, (_, next) {});
      addTearDown(subscription.close);
      final debouncer = container.read(debouncedSettingsPushProvider);
      await tester.pump();
      debouncer.queuePush('web_search_settings');
      await tester.pump(const Duration(milliseconds: 800));
      expect(reads, 1);
      consent = true;
      container.invalidate(syncEnabledProvider);
      final enabled = container.read(syncEnabledProvider.future);
      await tester.pump();
      expect(await enabled, isTrue);
      expect(container.read(syncEnabledProvider).asData?.value, isTrue);
      blockedRead.complete('false');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();
      verify(() => settings.pushWebSearchSettings(any())).called(1);
      verify(() => settings.incrementSyncVersionForSettings()).called(1);
    },
  );

  testWidgets('stale enabled provider schedules only one blocked recovery', (
    tester,
  ) async {
    final storage = MockSecureStorageService();
    var reads = 0;
    when(() => storage.read('sync_enabled')).thenAnswer((_) async {
      reads++;
      return 'false';
    });
    final settings = _MockSettingsSyncService(promptSnapshotAvailable: false);
    final container = ProviderContainer(
      overrides: [
        secureStorageProvider.overrideWithValue(storage),
        syncServiceProvider.overrideWithValue(MockSyncService()),
        settingsSyncServiceProvider.overrideWithValue(settings),
        syncAccessProvider.overrideWithValue(true),
        isSyncReadyProvider.overrideWithValue(false),
        syncEnabledProvider.overrideWith((ref) async => true),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(syncEnabledProvider, (_, next) {});
    addTearDown(subscription.close);
    final enabled = container.read(syncEnabledProvider.future);
    await tester.pump();
    expect(await enabled, isTrue);
    container
        .read(debouncedSettingsPushProvider)
        .queuePush('web_search_settings');
    await tester.pump(const Duration(milliseconds: 800));
    await tester.pump(const Duration(milliseconds: 800));
    expect(reads, 2);
    await tester.pump(const Duration(milliseconds: 800));
    expect(reads, 2);
    verifyZeroInteractions(settings);
  });

  testWidgets(
    'retained mid-batch settings recover during a slow consent read',
    (tester) async {
      var enabled = true;
      var reads = 0;
      final blockedRead = Completer<String?>();
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) {
        if (++reads == 3) return blockedRead.future;
        return Future.value('true');
      });
      final settings = _MockSettingsSyncService(promptSnapshotAvailable: false);
      late ProviderContainer container;
      when(() => settings.pushWebSearchSettings(any())).thenAnswer((_) async {
        enabled = false;
        container.invalidate(syncEnabledProvider);
        return true;
      });
      when(
        () => settings.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => settings.incrementSyncVersionForSettings(),
      ).thenAnswer((_) async {});
      container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          syncServiceProvider.overrideWithValue(MockSyncService()),
          settingsSyncServiceProvider.overrideWithValue(settings),
          syncAccessProvider.overrideWithValue(true),
          isSyncReadyProvider.overrideWithValue(false),
          syncEnabledProvider.overrideWith((ref) async => enabled),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(syncEnabledProvider, (_, next) {});
      addTearDown(subscription.close);
      final debouncer = container.read(debouncedSettingsPushProvider);
      await tester.pump();
      debouncer.queuePush('web_search_settings');
      debouncer.queuePush('title_gen_settings');
      await tester.pump(const Duration(milliseconds: 800));
      expect(reads, 3);
      enabled = true;
      container.invalidate(syncEnabledProvider);
      final restoredConsent = container.read(syncEnabledProvider.future);
      await tester.pump();
      expect(await restoredConsent, isTrue);
      blockedRead.complete('false');
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      await tester.pump();
      verify(() => settings.pushWebSearchSettings(any())).called(1);
      verify(() => settings.pushHelperModelSettings(any())).called(1);
    },
  );

  for (final initial in [
    'false',
    'true',
    null,
    'FALSE',
    'unreadable',
    'recovery_error',
    'blocked_then_unreadable',
  ]) {
    testWidgets('debounced settings respect stored consent $initial', (
      tester,
    ) async {
      var readFails = initial == 'unreadable';
      var recoveryFails = initial == 'recovery_error';
      var consent =
          readFails || recoveryFails || initial == 'blocked_then_unreadable'
          ? 'false'
          : initial;
      final storage = MockSecureStorageService();
      when(() => storage.read('sync_enabled')).thenAnswer((_) async {
        if (readFails) throw StateError('fixture storage unavailable');
        return consent;
      });
      final settings = _MockSettingsSyncService(promptSnapshotAvailable: false);
      when(() => settings.pullSystemPrompts()).thenAnswer((_) async => null);
      when(
        () => settings.pushWebSearchSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => settings.incrementSyncVersionForSettings(),
      ).thenAnswer((_) async {});
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          syncServiceProvider.overrideWithValue(MockSyncService()),
          settingsSyncServiceProvider.overrideWithValue(settings),
          syncAccessProvider.overrideWithValue(true),
          syncEnabledProvider.overrideWith((ref) async {
            if (recoveryFails) throw StateError('fixture consent unavailable');
            return consent == 'true';
          }),
          webSearchSettingsProvider.overrideWithBuild(
            (ref, notifier) => const WebSearchSettings(),
          ),
        ],
      );
      try {
        final debouncer = container.read(debouncedSettingsPushProvider);
        await tester.pump();
        debouncer.queuePush('web_search_settings');
        debouncer.queuePush('system_prompts');
        await tester.pump(const Duration(milliseconds: 800));
        await tester.pump();
        if (consent == 'false' || readFails) {
          verifyZeroInteractions(settings);
          if (!readFails) {
            expect(
              logs,
              contains(
                allOf(
                  contains('event=sync.schedule_decision.trace'),
                  contains('reason=device_sync_disabled'),
                  contains('trigger=settings_debounced_push'),
                ),
              ),
            );
          }
          if (readFails || recoveryFails) {
            expect(
              logs,
              contains(
                allOf(
                  contains('event=sync.cycle.failed'),
                  contains('errorCode=operation_invalid_state'),
                  contains('trigger=settings_debounced_push'),
                ),
              ),
            );
          }
          // Re-enable without another edit: the blocked batch must survive.
          if (initial == 'blocked_then_unreadable') {
            readFails = true;
            recoveryFails = true;
          } else {
            consent = 'true';
            readFails = false;
            recoveryFails = false;
          }
          container.invalidate(syncEnabledProvider);
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 800));
          await tester.pump();
        }
        if (readFails) {
          final failures = logs.where(
            (line) => line.contains('event=sync.cycle.failed'),
          );
          expect(failures, hasLength(1));
          expect(
            failures.single,
            contains('errorCode=operation_invalid_state'),
          );
          expect(logs.join(), isNot(contains('fixture storage unavailable')));
        }
        if (readFails) {
          verifyZeroInteractions(settings);
          return;
        }
        verify(() => settings.pushWebSearchSettings(any())).called(1);
        verify(() => settings.incrementSyncVersionForSettings()).called(1);
        expect(logs, contains(contains('phase=debounced_push')));
      } finally {
        container.dispose();
        AppLogger.instance.clearSessionSink();
      }
    });
  }

  for (final unreadable in [false, true]) {
    test('settings after the one being sent stay here '
        'unreadable=$unreadable', () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final settings = _MockSettingsSyncService();
      final keys = _MockApiKeySyncService();
      final storage = MockSecureStorageService();
      var on = true;
      when(() => storage.read('sync_enabled')).thenAnswer((_) async {
        if (!on && unreadable) throw StateError('fixture keyring');
        return '$on';
      });
      when(
        keys.pushApiKeysWithResult,
      ).thenAnswer((_) async => ApiKeyPushResult.unchanged);
      when(settings.pullModelSettings).thenAnswer((_) async => null);
      when(settings.pullWebSearchSettings).thenAnswer((_) async => null);
      when(settings.pullHelperModelSettings).thenAnswer((_) async => null);
      when(settings.pullChatRetentionSettings).thenAnswer((_) async => null);
      when(settings.pullSystemPrompts).thenAnswer((_) async => null);
      when(() => settings.pushWebSearchSettings(any())).thenAnswer((_) async {
        on = false;
        return true;
      });
      when(
        () => settings.pushHelperModelSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => settings.pushChatRetentionSettings(any()),
      ).thenAnswer((_) async => true);
      when(
        () => settings.pushSystemPrompts(any()),
      ).thenAnswer((_) async => true);
      final container = ProviderContainer(
        overrides: [
          secureStorageProvider.overrideWithValue(storage),
          settingsSyncServiceProvider.overrideWithValue(settings),
          apiKeySyncServiceProvider.overrideWithValue(keys),
          systemPromptRepositoryProvider.overrideWithValue(
            SystemPromptRepository(db),
          ),
          syncAccessProvider.overrideWithValue(true),
          syncIdentityGuardProvider.overrideWithValue(
            SyncIdentityGuard(
              identity: LocalDataIdentity.authenticated('user-1'),
              currentSupabaseUserId: () => 'user-1',
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final orchestrator = container.read(settingsSyncOrchestratorProvider);

      final stopped = await orchestrator.syncAllSettings();

      verify(() => settings.pushWebSearchSettings(any())).called(1);
      verifyNever(() => settings.pushHelperModelSettings(any()));
      verifyNever(() => settings.pushChatRetentionSettings(any()));
      verifyNever(() => settings.pushSystemPrompts(any()));
      expect(stopped.success, !unreadable);

      on = true;
      expect((await orchestrator.syncAllSettings()).success, isTrue);
      verify(() => settings.pushHelperModelSettings(any())).called(1);
      verify(() => settings.pushChatRetentionSettings(any())).called(1);
    });
  }
}
