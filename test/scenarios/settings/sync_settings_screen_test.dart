// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/failure_diagnostics.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/logging/log_fields.dart';
import 'dart:convert';
import 'dart:typed_data';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart' show SyncOperation;
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/features/settings/presentation/widgets/initial_sync_choice_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_hero.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_row.dart';
import 'package:unboundchat/features/support/presentation/widgets/contact_developer_sheet.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    hide SettingsSyncResult;
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_auth_section.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/deployment_fixtures.dart';
import '../../helpers/settings_account_authority.dart';
import '../../helpers/sync_switch_on.dart';
import '../_harness/scenario_harness.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUpAll(() {
    registerFallbackValue(
      SettingsGenerationReauthentication(
        salt: Uint8List(16),
        fromGeneration: 0,
        toGeneration: 1,
      ),
    );
  });

  group('SyncSettingsScreen scenario', () {
    setUp(() async {
      // These scenarios exercise the configured cloud settings surface.
      BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
      await initTestPreferences();
    });
    tearDown(() => BackendBuildProfile.debugSelectedOverride = null);

    testWidgets('Cloud Sync and the banner share one unlock dialog', (
      tester,
    ) async {
      final controller = _promptController();
      when(
        controller.getCloudAccountState,
      ).thenAnswer((_) async => SyncCloudAccountState.current);
      when(controller.getStoredSalt).thenAnswer((_) async => Uint8List(16));
      when(controller.isLockedOut).thenAnswer((_) async => false);
      when(controller.getFailedDecryptionAttempts).thenAnswer((_) async => 0);
      when(() => controller.maxDecryptionAttempts).thenReturn(10);
      late WidgetRef scope;
      await _pumpPromptScreen(
        tester,
        controller,
        child: Consumer(
          builder: (_, ref, _) {
            scope = ref;
            return const SyncSettingsScreen();
          },
        ),
      );
      await tester.pump(const Duration(milliseconds: 600));
      await tester.pump();
      expect(find.byType(SyncPassphraseDialog), findsOneWidget);
      expect(
        await showSyncUnlockPrompt(context: scope.context, ref: scope),
        SyncUnlockPromptResult.alreadyOpen,
      );
      await drainAnimations(tester);
    });

    testWidgets('cut 1 successor enters while the old prompt read is held', (
      tester,
    ) async {
      final controller = _promptController();
      final oldRead = Completer<SyncCloudAccountState>();
      final successorRead = Completer<SyncCloudAccountState>();
      final revision = ValueNotifier(0);
      addTearDown(revision.dispose);
      addTearDown(() {
        for (final read in [oldRead, successorRead]) {
          if (read.isCompleted) continue;
          read.complete(SyncCloudAccountState.accountWiped);
        }
      });
      var oldEntries = 0;
      var successorEntries = 0;
      when(controller.getCloudAccountState).thenAnswer((_) {
        if (revision.value == 0) {
          oldEntries++;
          return oldRead.future;
        }
        successorEntries++;
        return successorRead.future;
      });
      final container = await _pumpPromptScreen(
        tester,
        controller,
        child: ValueListenableBuilder(
          valueListenable: revision,
          builder: (_, value, _) =>
              SyncSettingsScreen(key: ValueKey(value > 0)),
        ),
      );
      final screen = find.byType(SyncSettingsScreen);
      final oldState = tester.state(screen);
      expect(oldEntries, 1);
      revision.value++;
      await tester.pump();
      await tester.pump();
      expect(successorEntries, 1, reason: 'successor read entries == 1');
      final successor = tester.state(screen);
      expect(oldState.mounted, isFalse);
      oldRead.complete(SyncCloudAccountState.accountWiped);
      await tester.pump();
      expect(container.read(passphrasePromptShownProvider), isFalse);
      verifyNever(controller.handleCloudAccountWiped);
      expect(find.byType(SnackBar), findsNothing);
      revision.value++;
      await tester.pump();
      expect(tester.state(screen), same(successor));
      expect(successorEntries, 1);
      expect(find.byType(SyncPassphraseDialog), findsNothing);

      successorRead.complete(SyncCloudAccountState.current);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 500));
      await tester.pump();
      expect(find.byType(SyncPassphraseDialog), findsOneWidget);
      expect(container.read(passphrasePromptShownProvider), isTrue);
      container.read(passphrasePromptShownProvider.notifier).state = false;
      revision.value++;
      await tester.pump();
      expect(tester.state(screen), same(successor));
      expect(container.read(passphrasePromptShownProvider), isFalse);
      expect(successorEntries, 1);
      verify(controller.isSyncEnabled).called(1);
      await drainAnimations(tester);
    });

    testWidgets('cancelled prompt waits for an eligible reevaluation', (
      tester,
    ) async {
      final controller = _promptController();
      final read = Completer<SyncCloudAccountState>();
      addTearDown(() {
        if (read.isCompleted) return;
        read.complete(SyncCloudAccountState.accountWiped);
      });
      var entries = 0;
      var authenticated = true;
      when(controller.getCloudAccountState).thenAnswer((_) {
        return ++entries == 1
            ? read.future
            : Future.value(SyncCloudAccountState.setupRequired);
      });
      final container = await _pumpPromptScreen(
        tester,
        controller,
        authenticated: () => authenticated,
      );
      final screen = find.byType(SyncSettingsScreen);
      final state = tester.state(screen);
      expect(entries, 1);
      final writes = <bool>[];
      final listener = container.listen(
        passphrasePromptShownProvider,
        (_, next) => writes.add(next),
      );
      addTearDown(listener.close);
      authenticated = false;
      container.invalidate(isSyncAuthenticatedProvider);
      await tester.pump();
      read.complete(SyncCloudAccountState.accountWiped);
      await tester.pump();
      await tester.pump();
      expect(entries, 1);
      expect(writes, isEmpty);
      expect(container.read(passphrasePromptShownProvider), isFalse);
      verifyNever(controller.handleCloudAccountWiped);

      authenticated = true;
      container.invalidate(isSyncAuthenticatedProvider);
      await tester.pump();
      await tester.pump();
      expect(tester.state(screen), same(state));
      expect(entries, 2);
      expect(writes, [true]);
      await drainAnimations(tester);
    });

    for (final verdict in [
      null,
      SyncCloudAccountState.setupRequired,
      SyncCloudAccountState.accountWiped,
    ]) {
      final label = verdict?.name ?? 'pending identity';
      testWidgets('stable $label suppresses repeats', (tester) async {
        final controller = _promptController(pending: verdict == null);
        var reads = 0;
        var wipes = 0;
        when(controller.getCloudAccountState).thenAnswer((_) async {
          reads++;
          return verdict!;
        });
        when(controller.handleCloudAccountWiped).thenAnswer((_) async {
          wipes++;
        });
        final container = await _pumpPromptScreen(tester, controller);
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pump();
        tester.element(find.byType(SyncSettingsScreen)).markNeedsBuild();
        await tester.pump();
        expect(container.read(passphrasePromptShownProvider), isTrue);
        expect(
          find.byType(SyncPassphraseDialog),
          verdict == null ? findsOneWidget : findsNothing,
        );
        verify(controller.hasPendingEncryptionIdentity).called(1);
        expect(reads, verdict == null ? 0 : 1);
        expect(wipes, verdict == SyncCloudAccountState.accountWiped ? 1 : 0);
        await drainAnimations(tester);
      });
    }

    testWidgets('cut 1 mounted contender enters on owner release', (
      tester,
    ) async {
      final controller = _promptController();
      final oldRead = Completer<SyncCloudAccountState>();
      final successorRead = Completer<SyncCloudAccountState>();
      var entries = 0;
      when(controller.getCloudAccountState).thenAnswer(
        (_) => ++entries == 1 ? oldRead.future : successorRead.future,
      );
      final showOwner = ValueNotifier(true);
      final showSuccessor = ValueNotifier(false);
      addTearDown(showOwner.dispose);
      addTearDown(showSuccessor.dispose);
      final container = await _pumpPromptScreen(
        tester,
        controller,
        child: Stack(
          children: [
            ValueListenableBuilder(
              valueListenable: showOwner,
              builder: (_, visible, _) => visible
                  ? const SyncSettingsScreen(key: ValueKey('owner'))
                  : const SizedBox.shrink(),
            ),
            ValueListenableBuilder(
              valueListenable: showSuccessor,
              builder: (_, visible, _) => visible
                  ? const SyncSettingsScreen(key: ValueKey('successor'))
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      );
      final owner = tester.state(find.byKey(const ValueKey('owner')));
      expect(entries, 1);
      final writes = <bool>[];
      addTearDown(
        container
            .listen(passphrasePromptShownProvider, (_, v) => writes.add(v))
            .close,
      );
      showSuccessor.value = true;
      await tester.pump();
      await tester.pump();
      final successor = tester.state(find.byKey(const ValueKey('successor')));
      expect(successor, isNot(same(owner)));
      expect(owner.mounted && successor.mounted, isTrue);
      verify(controller.tryRestoreEncryptionKeyAndPullApiKeys).called(2);
      expect(entries, 1);

      showOwner.value = false;
      await tester.pump();
      await tester.pump();
      final count = entries - 1;
      expect(count, 1, reason: 'mounted successor entries == 1');
      expect(owner.mounted, isFalse);
      expect(successor.mounted, isTrue);
      oldRead.complete(SyncCloudAccountState.accountWiped);
      await tester.pump();
      expect(entries, 2);
      expect(writes, isEmpty);
      verifyNever(controller.handleCloudAccountWiped);
      successorRead.complete(SyncCloudAccountState.setupRequired);
      await tester.pump();
      expect(writes, [true]);
      expect(entries, 2);
      await drainAnimations(tester);
    });

    testWidgets('cut 1 mounted salt failure retains error feedback', (
      tester,
    ) async {
      final controller = _promptController();
      final read = Completer<Uint8List?>();
      when(
        controller.getCloudAccountState,
      ).thenAnswer((_) async => SyncCloudAccountState.current);
      when(controller.getStoredSalt).thenAnswer((_) => read.future);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var authenticated = true;
      final container = await _pumpPromptScreen(
        tester,
        controller,
        authenticated: () => authenticated,
      );
      final screen = find.byType(SyncSettingsScreen);
      final state = tester.state(screen);
      verify(controller.getStoredSalt).called(1);
      final writes = <bool>[];
      addTearDown(
        container
            .listen(passphrasePromptShownProvider, (_, v) => writes.add(v))
            .close,
      );
      authenticated = false;
      container.invalidate(isSyncAuthenticatedProvider);
      await tester.pump();
      expect(tester.state(screen), same(state));
      expect(find.text('Sign in to Sync'), findsOneWidget);
      read.completeError(StateError('fixture salt recheck failed'));
      await tester.pump();
      await tester.pump();
      final count = find
          .descendant(
            of: find.byType(MaterialBanner),
            matching: find.text('Sync error'),
          )
          .evaluate()
          .length;
      expect(count, 1, reason: 'mounted Sync error banner count == 1');
      expect(writes, isEmpty);
      expect(container.read(passphrasePromptShownProvider), isFalse);
      expect(
        logs.where((line) => line.contains('event=ui.guarded_action.failed')),
        hasLength(1),
      );
      tester
          .state<ScaffoldMessengerState>(find.byType(ScaffoldMessenger))
          .removeCurrentSnackBar();
      authenticated = true;
      container.invalidate(isSyncAuthenticatedProvider);
      await tester.pump();
      expect(tester.state(screen), same(state));
      expect(find.byType(SnackBar), findsNothing);
      expect(find.widgetWithText(SettingsRow, 'Sync error'), findsOneWidget);
      expect(find.widgetWithText(SettingsRow, 'Retry'), findsOneWidget);
      verifyNever(controller.getStoredSalt);
      expect(writes, isEmpty);
      await drainAnimations(tester);
    });

    testWidgets('screen preserves controller failure as one terminal row', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      when(
        () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.loadAttachmentSyncSetting(),
      ).thenAnswer((_) async => false);
      when(() => controller.resumePendingAnonymousEncryptionSetup()).thenAnswer(
        (_) async {
          // This is the controller's reporting boundary. Its caller must expose
          // the retry state without creating a second exported failure row.
          AppLogger.instance.event(
            LogEvents.settingsPendingAnonymousSetupFailed,
            fields: {
              'errorCode': LogValue.errorCode(
                AppErrorCode.syncCloudPermissionDenied,
              ),
              'denialReason': LogValue.token('client_upgrade'),
            },
          );
          throw const FailureDiagnostic(
            reason: 'anonymous_setup_resume',
            errorCode: AppErrorCode.syncCloudPermissionDenied,
          );
        },
      );
      await pumpScreen(
        tester,
        child: const SyncSettingsScreen(),
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          isSyncReadyProvider.overrideWithValue(false),
          syncUserEmailProvider.overrideWithValue('account@example.test'),
          hasSyncSaltProvider.overrideWith((_) async => false),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => true,
          ),
        ],
      );
      expect(find.text('Retry'), findsOneWidget);
      expect(find.byType(SyncPassphraseDialog), findsNothing);
      expect(
        lines.where(
          (l) => l.contains('event=settings.pending_anonymous_setup.failed'),
        ),
        hasLength(1),
      );
      await drainAnimations(tester);
    });

    testWidgets('upgrade retry uses existing server write denial copy', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      when(
        () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.loadAttachmentSyncSetting(),
      ).thenAnswer((_) async => false);
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
      when(
        () => controller.hasPendingEncryptionIdentity(),
      ).thenAnswer((_) async => true);
      when(
        () => controller.resumePendingEncryptionIdentity('valid'),
      ).thenAnswer(
        (_) async => SettingsSyncController.syncServerWriteDeniedErrorCode,
      );
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);
      await pumpScreen(
        tester,
        child: const SyncSettingsScreen(),
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
          passphrasePromptShownProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          isSyncReadyProvider.overrideWithValue(false),
          syncUserEmailProvider.overrideWithValue('account@example.test'),
          hasSyncSaltProvider.overrideWith((_) async => false),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => true,
          ),
        ],
      );
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(SyncPassphraseDialog),
          matching: find.byType(TextField),
        ),
        'valid',
      );
      await tester.tap(find.text('Retry').last);
      await tester.pumpAndSettle();
      expect(
        find.text(
          "Cloud sync couldn't save your changes because the server denied the write. Try again later.",
        ),
        findsOneWidget,
      );
      expect(
        find.text('Cloud sync requires an active Pro subscription'),
        findsNothing,
      );
      verifyNever(() => controller.clearEncryptionKey());
      await drainAnimations(tester);
    });

    testWidgets(
      'ordinary initial choice rejects remote updates and cancel leaves sync inactive',
      (tester) async {
        final controller = _MockSettingsSyncController();
        final engine = MockSyncService();
        final salt = Uint8List(16);
        var fenced = false;
        var realtimeActive = false;
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.hasPendingEncryptionIdentity(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(() => controller.getStoredSalt()).thenAnswer((_) async => salt);
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(10);
        when(() => controller.beginInitialSyncReconciliation()).thenAnswer((
          _,
        ) async {
          fenced = true;
          return SettingsSyncReconciliation(engine, () => fenced = false);
        });
        when(
          () => controller.stageEncryptionCandidate('valid', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.persistVerifiedEncryptionKeys(),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(() => controller.getCloudDataStats()).thenAnswer(
          (_) async => const SettingsCloudDataStats(
            conversationCount: 2,
            messageCount: 4,
          ),
        );
        when(
          () => controller.resetFailedDecryptionAttempts(),
        ).thenAnswer((_) async {});
        when(() => controller.setSyncEnabled(true)).thenAnswer((_) async {});
        when(() => controller.setSyncEnabled(false)).thenAnswer((_) async {});
        when(
          () => controller.pullApiKeysAndInvalidate(),
        ).thenAnswer((_) async => true);
        when(() => controller.subscribeToRealtimeUpdates()).thenAnswer((
          _,
        ) async {
          realtimeActive = !fenced;
          return realtimeActive;
        });
        when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await fixture.db
            .into(fixture.db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Unsynced device'));
        await pumpScreen(
          tester,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(false),
              isSyncReadyProvider.overrideWithValue(false),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
            child: const SyncSettingsScreen(),
          ),
          overrides: fixture.overrides,
        );
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(SyncPassphraseDialog), findsOneWidget);
        await tester.enterText(find.byType(TextField), 'valid');
        await tester.tap(find.text('Unlock').last);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(InitialSyncChoiceDialog), findsOneWidget);
        // Deliver the other device's notification while the ordinary choice is open.
        if (realtimeActive) {
          await fixture.db
              .into(fixture.db.conversations)
              .insert(ConversationsCompanion.insert(title: 'Remote intrusion'));
        }
        expect(
          (await fixture.db.select(fixture.db.conversations).get()).length,
          1,
        );
        verifyNever(() => controller.setSyncEnabled(true));
        verifyNever(() => controller.subscribeToRealtimeUpdates());
        expect(fenced, isTrue);
        await tester.tap(find.text('Cancel'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(realtimeActive, isFalse);
        expect(fenced, isTrue);
        verify(() => controller.setSyncEnabled(false)).called(1);
        verify(() => controller.clearEncryptionKey()).called(1);
        await drainAnimations(tester);
      },
    );

    Future<void> enableForReset(MockSyncAuthService auth, [Matcher? matcher]) =>
        auth.setSyncEnabled(
          true,
          ownRollback: any(named: 'ownRollback', that: matcher),
        );

    test(
      'device-wins completion enables sync before releasing the reset guard',
      () async {
        final auth = MockSyncAuthService();
        final storage = MockSecureStorageService();
        when(() => storage.read('sync_enabled')).thenAnswer((_) async => null);
        when(() => storage.delete('sync_enabled')).thenAnswer((_) async {});
        final syncService = MockSyncService();
        when(
          () => syncService.beginLocalAccountReset(),
        ).thenAnswer((_) async {});
        when(() => enableForReset(auth)).thenAnswer((_) async {});
        when(() => auth.markReady()).thenReturn(null);
        when(
          () => syncService.subscribeToRealtimeUpdates(),
        ).thenAnswer((_) async => true);
        when(() => syncService.completeLocalAccountReset()).thenReturn(null);

        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            secureStorageProvider.overrideWithValue(storage),
            syncServiceProvider.overrideWithValue(syncService),
          ],
        );
        addTearDown(container.dispose);

        await container
            .read(settingsSyncControllerProvider)
            .completeLocalAccountReset();

        verifyInOrder([
          () => syncService.subscribeToRealtimeUpdates(),
          () => enableForReset(auth, isNotNull),
          () => auth.markReady(),
          () => syncService.completeLocalAccountReset(),
        ]);
        verifyNever(() => auth.setSyncEnabled(false));
      },
    );

    test(
      'realtime failure restores absent consent and cancels reset',
      () async {
        final auth = MockSyncAuthService();
        final storage = MockSecureStorageService();
        when(() => storage.read('sync_enabled')).thenAnswer((_) async => null);
        when(() => storage.delete('sync_enabled')).thenAnswer((_) async {});
        final syncService = MockSyncService();
        when(
          () => syncService.beginLocalAccountReset(),
        ).thenAnswer((_) async {});
        when(() => enableForReset(auth)).thenAnswer((_) async {});
        when(() => auth.markEncryptionNotReady()).thenReturn(null);
        when(
          () => syncService.subscribeToRealtimeUpdates(),
        ).thenAnswer((_) async => false);
        when(
          () => syncService.unsubscribeFromRealtime(),
        ).thenAnswer((_) async {});
        when(
          () => syncService.rollbackLocalAccountResetActivation(),
        ).thenAnswer((_) async {});

        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            secureStorageProvider.overrideWithValue(storage),
            syncServiceProvider.overrideWithValue(syncService),
          ],
        );
        addTearDown(container.dispose);

        await expectLater(
          container
              .read(settingsSyncControllerProvider)
              .completeLocalAccountReset(),
          throwsStateError,
        );

        verifyNever(() => auth.setSyncEnabled(true));
        verifyNever(() => enableForReset(auth));
        verifyNever(() => storage.write('sync_enabled', any()));
        verifyNever(() => storage.delete('sync_enabled'));
        verifyNever(() => auth.markReady());
        verifyNever(() => syncService.completeLocalAccountReset());
        verify(
          () => syncService.rollbackLocalAccountResetActivation(),
        ).called(1);
      },
    );

    test(
      'reusable unlock controller activates sync in the existing order',
      () async {
        final controller = _MockSettingsSyncController();
        final salt = Uint8List.fromList(List<int>.filled(16, 4));
        var backgroundSyncStarts = 0;
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(() => controller.getStoredSalt()).thenAnswer((_) async => salt);
        when(
          () => controller.stageEncryptionCandidate('valid', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.persistVerifiedEncryptionKeys(),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(
          () => controller.resetFailedDecryptionAttempts(),
        ).thenAnswer((_) async {});
        when(() => controller.setSyncEnabled(true)).thenAnswer((_) async {});
        when(() => controller.markReady()).thenReturn(null);
        when(
          () => controller.pullApiKeysAndInvalidate(),
        ).thenAnswer((_) async => true);
        when(
          () => controller.subscribeToRealtimeUpdates(),
        ).thenAnswer((_) async => true);
        final unlockController = SyncUnlockController(
          controller,
          startBackgroundSync: () => backgroundSyncStarts++,
        );

        final result = await unlockController.unlockAndStartSync('valid');

        expect(result.status, SyncUnlockAttemptStatus.unlocked);
        expect(backgroundSyncStarts, 1);
        verifyInOrder([
          () => controller.getCloudAccountState(),
          () => controller.isLockedOut(),
          () => controller.getStoredSalt(),
          () => controller.stageEncryptionCandidate('valid', salt),
          () => controller.verifyPassphrase(),
          () => controller.persistVerifiedEncryptionKeys(),
          () => controller.resetFailedDecryptionAttempts(),
          () => controller.setSyncEnabled(true),
          () => controller.markReady(),
          () => controller.pullApiKeysAndInvalidate(),
          () => controller.subscribeToRealtimeUpdates(),
        ]);
      },
    );

    test(
      'pending identity blocks sync readiness until commit succeeds',
      () async {
        final pendingContainer = ProviderContainer(
          overrides: [
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => true,
            ),
          ],
        );
        addTearDown(pendingContainer.dispose);

        await pendingContainer.read(
          hasPendingSyncEncryptionIdentityProvider.future,
        );

        expect(pendingContainer.read(isSyncReadyProvider), isFalse);

        final configuredContainer = ProviderContainer(
          overrides: [
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );
        addTearDown(configuredContainer.dispose);
        await configuredContainer.read(
          hasPendingSyncEncryptionIdentityProvider.future,
        );

        expect(configuredContainer.read(isSyncReadyProvider), isTrue);
        final gate = configuredContainer.read(
          syncReconciliationPendingProvider.notifier,
        );
        gate.setPending(true);
        expect(configuredContainer.read(isSyncReadyProvider), isFalse);
        gate.setPending(false);
        expect(configuredContainer.read(isSyncReadyProvider), isTrue);
      },
    );

    test(
      'resumes anonymous encryption setup staged before account creation',
      () async {
        final auth = MockSyncAuthService();
        final storage = MockSecureStorageService();
        final salt = Uint8List.fromList(List<int>.generate(16, (i) => i));
        final encryption = _PendingIdentityEncryptionService(
          exactPassphrase: 'phrase-derived-password',
        );
        final pendingSetup = jsonEncode({
          'version': 1,
          'syncChosen': true,
          'email': 'derived@anon.unboundchat.app',
          'password': 'phrase-derived-password',
          'salt': base64Encode(salt),
        });

        when(() => auth.isAuthenticated).thenReturn(true);
        when(() => auth.isAnonymousAccount).thenReturn(true);
        when(() => auth.userEmail).thenReturn('derived@anon.unboundchat.app');
        when(() => auth.userId).thenReturn('anon-user-id');
        final identityOperation = auth.stubEncryptionIdentityOperation(
          owner: 'anon-user-id',
        );

        when(() => auth.getStoredSalt()).thenAnswer((_) async => null);
        when(
          () => auth.getPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer((_) async => null);
        when(
          () => auth.isArgon2idSyncWriteEnabled(),
        ).thenAnswer((_) async => false);
        when(
          () => auth.storeEncryptionIdentity(
            operation: identityOperation,
            salt: salt,
            verifierCiphertext: 'staged-ciphertext',
            verifierNonce: 'staged-nonce',
          ),
        ).thenAnswer((_) async => null);
        when(
          () => storage.readPendingAnonymousAccountSetup(),
        ).thenAnswer((_) async => pendingSetup);
        when(
          () => storage.deletePendingAnonymousAccountSetup(),
        ).thenAnswer((_) async {});

        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            secureStorageProvider.overrideWithValue(storage),
            syncEncryptionProvider.overrideWith(() => encryption),
            ...activationOverrides(auth, MockSyncService()),
          ],
        );
        addTearDown(container.dispose);

        final resumed = await container
            .read(settingsSyncControllerProvider)
            .resumePendingAnonymousEncryptionSetup();

        expect(resumed, isTrue);
        expect(encryption.passphrase, 'phrase-derived-password');
        expect(encryption.observedSalt, orderedEquals(salt));
        verify(
          () => auth.storeEncryptionIdentity(
            operation: identityOperation,
            salt: salt,
            verifierCiphertext: 'staged-ciphertext',
            verifierNonce: 'staged-nonce',
          ),
        ).called(1);
        verify(() => storage.deletePendingAnonymousAccountSetup()).called(1);
        verifyNever(() => auth.signOut());
      },
    );

    test('failed identity commit refreshes retained pending state', () async {
      final auth = MockSyncAuthService();
      final salt = Uint8List.fromList([1, 2, 3, 4]);
      var hasPendingIdentity = false;
      when(() => auth.isAuthenticated).thenReturn(true);
      when(
        () => auth.authStateStream,
      ).thenAnswer((_) => Stream.value(SyncAuthState.authenticated));
      when(() => auth.getPendingEncryptionIdentity()).thenAnswer(
        (_) async => hasPendingIdentity
            ? (
                salt: salt,
                verifierCiphertext: 'staged-ciphertext',
                verifierNonce: 'staged-nonce',
              )
            : null,
      );
      when(
        () => auth.storeEncryptionIdentity(
          salt: salt,
          verifierCiphertext: 'staged-ciphertext',
          verifierNonce: 'staged-nonce',
        ),
      ).thenAnswer((_) async {
        hasPendingIdentity = true;
        return 'initialization and reconciliation failed';
      });
      final container = ProviderContainer(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
      );
      addTearDown(container.dispose);
      expect(
        await container.read(hasPendingSyncEncryptionIdentityProvider.future),
        isFalse,
      );

      final error = await container
          .read(settingsSyncControllerProvider)
          .storeEncryptionIdentity(
            salt: salt,
            verifierCiphertext: 'staged-ciphertext',
            verifierNonce: 'staged-nonce',
          );

      expect(error, contains('failed'));
      expect(
        await container.read(hasPendingSyncEncryptionIdentityProvider.future),
        isTrue,
      );
    });

    test(
      'exact pending passphrase retries the staged identity tuple',
      () async {
        final auth = MockSyncAuthService();
        final encryption = _PendingIdentityEncryptionService(
          exactPassphrase: 'correct horse battery staple',
        );
        final salt = Uint8List.fromList([1, 2, 3, 4]);
        var hasPendingIdentity = true;
        when(() => auth.isAuthenticated).thenReturn(true);
        when(() => auth.userId).thenReturn('user-1');
        final identityOperation = auth.stubEncryptionIdentityOperation(
          owner: 'user-1',
          hasPendingJournal: true,
        );
        when(
          () => auth.authStateStream,
        ).thenAnswer((_) => Stream.value(SyncAuthState.authenticated));
        when(() => auth.getPendingEncryptionIdentity()).thenAnswer(
          (_) async => hasPendingIdentity
              ? (
                  salt: salt,
                  verifierCiphertext: 'staged-ciphertext',
                  verifierNonce: 'staged-nonce',
                )
              : null,
        );
        when(
          () => auth.getPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer(
          (_) async => hasPendingIdentity
              ? (
                  salt: salt,
                  verifierCiphertext: 'staged-ciphertext',
                  verifierNonce: 'staged-nonce',
                )
              : null,
        );
        when(
          () =>
              auth.retryPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer((_) async {
          hasPendingIdentity = false;
          return null;
        });
        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            syncEncryptionProvider.overrideWith(() => encryption),
          ],
        );
        addTearDown(container.dispose);
        expect(
          await container.read(hasPendingSyncEncryptionIdentityProvider.future),
          isTrue,
        );

        final error = await container
            .read(settingsSyncControllerProvider)
            .resumePendingEncryptionIdentity('correct horse battery staple');

        expect(error, isNull);
        expect(encryption.passphrase, 'correct horse battery staple');
        expect(encryption.observedSalt, orderedEquals(salt));
        expect(encryption.verifier?.encryptedContent, 'staged-ciphertext');
        expect(encryption.verifier?.nonce, 'staged-nonce');
        expect(encryption.clearCount, 0);
        verify(
          () =>
              auth.retryPendingEncryptionIdentity(operation: identityOperation),
        ).called(1);
        expect(
          await container.read(hasPendingSyncEncryptionIdentityProvider.future),
          isFalse,
        );
      },
    );

    test(
      'Retry stops when its authority changes during verifier work',
      () async {
        final auth = MockSyncAuthService();
        when(() => auth.isAuthenticated).thenReturn(true);
        final identityOperation = auth.stubEncryptionIdentityOperation(
          owner: 'user-1',
          hasPendingJournal: true,
        );
        final verifyStarted = Completer<void>();
        final releaseVerifier = Completer<void>();
        var current = true;
        when(identityOperation.requireCurrent).thenAnswer((_) {
          if (!current) throw const SyncAuthContextChanged();
        });
        when(
          () => auth.getPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer(
          (_) async => (
            salt: Uint8List(16),
            verifierCiphertext: 'synthetic-verifier',
            verifierNonce: 'synthetic-nonce',
          ),
        );
        final encryption = _PendingIdentityEncryptionService(
          exactPassphrase: 'fixture-passphrase',
          beforeVerify: () {
            verifyStarted.complete();
            return releaseVerifier.future;
          },
        );
        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            syncEncryptionProvider.overrideWith(() => encryption),
          ],
        );
        addTearDown(container.dispose);
        final retry = container
            .read(settingsSyncControllerProvider)
            .resumePendingEncryptionIdentity('fixture-passphrase');
        final refused = expectLater(
          retry,
          throwsA(isA<SyncAuthContextChanged>()),
        );
        await verifyStarted.future;
        current = false;
        releaseVerifier.complete();
        await refused;
        verifyNever(
          () =>
              auth.retryPendingEncryptionIdentity(operation: identityOperation),
        );
        expect(encryption.clearCount, 0);
      },
    );

    test(
      'different pending passphrase is rejected without commit or replacement',
      () async {
        final auth = MockSyncAuthService();
        final encryption = _PendingIdentityEncryptionService(
          exactPassphrase: 'correct horse battery staple',
        );
        final salt = Uint8List.fromList([1, 2, 3, 4]);
        when(() => auth.isAuthenticated).thenReturn(true);
        when(() => auth.userId).thenReturn('user-1');
        final identityOperation = auth.stubEncryptionIdentityOperation(
          owner: 'user-1',
          hasPendingJournal: true,
        );
        when(
          () => auth.authStateStream,
        ).thenAnswer((_) => Stream.value(SyncAuthState.authenticated));
        when(() => auth.getPendingEncryptionIdentity()).thenAnswer(
          (_) async => (
            salt: salt,
            verifierCiphertext: 'staged-ciphertext',
            verifierNonce: 'staged-nonce',
          ),
        );
        when(
          () => auth.getPendingEncryptionIdentity(operation: identityOperation),
        ).thenAnswer(
          (_) async => (
            salt: salt,
            verifierCiphertext: 'staged-ciphertext',
            verifierNonce: 'staged-nonce',
          ),
        );
        final container = ProviderContainer(
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            syncEncryptionProvider.overrideWith(() => encryption),
          ],
        );
        addTearDown(container.dispose);
        expect(
          await container.read(hasPendingSyncEncryptionIdentityProvider.future),
          isTrue,
        );

        final error = await container
            .read(settingsSyncControllerProvider)
            .resumePendingEncryptionIdentity('different passphrase');

        expect(
          error,
          SettingsSyncController.pendingIdentityPassphraseMismatchErrorCode,
        );
        expect(encryption.clearCount, 1);
        verifyNever(
          () =>
              auth.retryPendingEncryptionIdentity(operation: identityOperation),
        );
        verifyNever(
          () => auth.storeEncryptionIdentity(
            operation: identityOperation,
            salt: salt,
            verifierCiphertext: 'staged-ciphertext',
            verifierNonce: 'staged-nonce',
          ),
        );
        expect(
          await container.read(hasPendingSyncEncryptionIdentityProvider.future),
          isTrue,
        );
      },
    );

    testWidgets(
      'malformed pending identity stays visible without unlock auto-prompt',
      (tester) async {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);

        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            hasSyncSaltProvider.overrideWith((_) async => false),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async =>
                  throw StateError('Invalid pending encryption identity state'),
            ),
          ],
        );

        expect(find.text('Sync error'), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        expect(find.text('Set Up Encryption'), findsNothing);

        await tester.pump(const Duration(seconds: 2));

        expect(find.text('Sync error'), findsOneWidget);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'unavailable salt offers retry and never assumes new encryption',
      (tester) async {
        final auth = MockSyncAuthService();
        when(() => auth.isAuthenticated).thenReturn(true);
        when(
          () => auth.getStoredSalt(),
        ).thenAnswer((_) async => throw StateError('salt unavailable'));
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);

        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            syncAuthProvider.overrideWithValue(auth),
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
            isAnonymousSyncAccountProvider.overrideWithValue(false),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );

        expect(find.text('Sync error'), findsOneWidget);
        expect(find.text('Retry'), findsOneWidget);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        expect(find.text('Set Up Encryption'), findsNothing);

        await tester.pump(const Duration(seconds: 2));

        expect(find.text('Sync error'), findsOneWidget);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        verify(() => auth.getStoredSalt()).called(1);
        for (final seconds in [30, 60, 120, 240, 900]) {
          await tester.pump(Duration(seconds: seconds));
          await tester.pump();
          expect(find.text('Sync error'), findsOneWidget);
          expect(find.text('Retry'), findsOneWidget);
          expect(find.text('Loading...'), findsNothing);
          expect(find.text('Set Up Encryption'), findsNothing);
          expect(find.byType(SyncPassphraseDialog), findsNothing);
        }
        verify(() => auth.getStoredSalt()).called(4);
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'a failed auto-prompt salt recheck surfaces retry without an async exception',
      (tester) async {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);

        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.hasPendingEncryptionIdentity(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(() => controller.getStoredSalt()).thenThrow(StateError('offline'));
        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            hasSyncSaltProvider.overrideWith((_) async => true),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );

        expect(find.text('Sync error'), findsWidgets);
        expect(find.text('Retry'), findsOneWidget);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        expect(find.text('Set Up Encryption'), findsNothing);

        await tester.pump(const Duration(seconds: 2));

        expect(find.text('Sync error'), findsWidgets);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        verify(() => controller.getStoredSalt()).called(1);
        expect(tester.takeException(), isNull);
        await drainAnimations(tester);
      },
    );

    for (final automaticRetry in [false, true]) {
      testWidgets(
        'salt retry hides retained errors and setup while the refresh is pending '
        '(${automaticRetry ? 'automatic' : 'manual'})',
        (tester) async {
          var retrying = false;
          final refreshed = Completer<Uint8List?>();
          final auth = MockSyncAuthService();
          when(() => auth.isAuthenticated).thenReturn(true);
          when(() => auth.getStoredSalt()).thenAnswer(
            (_) => retrying
                ? refreshed.future
                : Future<Uint8List?>.error(StateError('salt unavailable')),
          );
          final controller = _MockSettingsSyncController();
          when(
            () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
          ).thenAnswer((_) async => false);
          when(
            () => controller.loadAttachmentSyncSetting(),
          ).thenAnswer((_) async => false);

          await pumpScreen(
            tester,
            child: const SyncSettingsScreen(),
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(false),
              isSyncReadyProvider.overrideWithValue(false),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              syncAuthProvider.overrideWithValue(auth),
              networkStatusProvider.overrideWithValue(NetworkStatus.online),
              isAnonymousSyncAccountProvider.overrideWithValue(false),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
          );

          expect(find.text('Sync error'), findsOneWidget);
          expect(find.text('Retry'), findsOneWidget);
          expect(find.byType(SyncPassphraseDialog), findsNothing);
          expect(find.text('Set Up Encryption'), findsNothing);

          retrying = true;
          if (automaticRetry) {
            await tester.pump(const Duration(seconds: 30));
          } else {
            await tester.tap(find.text('Retry'));
          }
          await tester.pump();
          expect(find.text('Loading...'), findsOneWidget);
          expect(find.text('Sync error'), findsNothing);
          expect(find.text('Retry'), findsNothing);
          expect(find.byType(SyncPassphraseDialog), findsNothing);
          await tester.pump(const Duration(seconds: 60));
          expect(find.text('Loading...'), findsOneWidget);
          expect(find.text('Sync error'), findsNothing);
          expect(find.text('Set Up Encryption'), findsNothing);
          verify(() => auth.getStoredSalt()).called(2);
          await tester.pumpWidget(const SizedBox.shrink());
          refreshed.complete(Uint8List(16));
          await drainAnimations(tester);
        },
      );
    }

    testWidgets(
      'malformed recovery action stays blocked when server is unavailable',
      (tester) async {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.discardMalformedPendingEncryptionIdentity(),
        ).thenAnswer(
          (_) async => (
            result: MalformedPendingIdentityRecoveryResult.serverUnavailable,
            isCurrent: () => false,
          ),
        );

        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            hasSyncSaltProvider.overrideWith((_) async => false),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async =>
                  throw StateError('Invalid pending encryption identity state'),
            ),
          ],
        );

        await tester.tap(find.text('Retry'));
        await tester.pump();

        verify(
          () => controller.discardMalformedPendingEncryptionIdentity(),
        ).called(1);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'malformed recovery opens no prompt for a binding already lost',
      (tester) async {
        final controller = await _pumpRestartedRecovery(tester, () => false);
        final errors = find.text('Sync error').evaluate().length;

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();

        expect(find.byType(SyncPassphraseDialog), findsNothing);
        expect(find.text('Sync error'), findsNWidgets(errors + 1));
        verifyNever(
          () => controller.initializeAndStoreEncryptionIdentity(any()),
        );
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'malformed recovery drops a passphrase entered after the binding is lost',
      (tester) async {
        var current = true;
        final controller = await _pumpRestartedRecovery(tester, () => current);

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.byType(SyncPassphraseDialog), findsOneWidget);
        current = false;
        await _submitNewPassphrase(tester);

        expect(find.byType(SyncPassphraseDialog), findsNothing);
        verifyNever(
          () => controller.initializeAndStoreEncryptionIdentity(any()),
        );
        verifyNever(() => controller.resumePendingEncryptionIdentity(any()));
        verify(() => controller.cancelLocalAccountReset()).called(1);
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'malformed recovery applies the passphrase while the binding is current',
      (tester) async {
        final controller = await _pumpRestartedRecovery(tester, () => true);

        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        expect(find.byType(SyncPassphraseDialog), findsOneWidget);
        await _submitNewPassphrase(tester);

        verify(
          () => controller.initializeAndStoreEncryptionIdentity(_newPassphrase),
        ).called(1);
        await drainAnimations(tester);
      },
    );

    testWidgets('screen exposes retry for a retained pending identity', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      when(
        () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.loadAttachmentSyncSetting(),
      ).thenAnswer((_) async => false);

      await pumpScreen(
        tester,
        child: const SyncSettingsScreen(),
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          isSyncEncryptionReadyProvider.overrideWithValue(true),
          isSyncReadyProvider.overrideWithValue(false),
          syncUserEmailProvider.overrideWithValue('account@example.test'),
          hasSyncSaltProvider.overrideWith((_) async => false),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => true,
          ),
        ],
      );

      expect(find.text('Retry'), findsOneWidget);
      expect(find.text('Password is configured'), findsNothing);
      await drainAnimations(tester);
    });

    testWidgets(
      'failed identity commit leaves a visible retry that transitions configured',
      (tester) async {
        var pendingIdentity = true;
        var retryCount = 0;

        await pumpScreen(
          tester,
          child: Scaffold(
            body: StatefulBuilder(
              builder: (context, setState) => SyncAuthSection(
                isEncryptionReady: true,
                hasSalt: false,
                hasPendingEncryptionIdentity: pendingIdentity,
                onUnlock: () {
                  retryCount++;
                  setState(() => pendingIdentity = false);
                },
                onChangePassphrase: () {},
              ),
            ),
          ),
          overrides: const [],
        );

        expect(find.text('Retry'), findsOneWidget);
        expect(find.text('Password is configured'), findsNothing);

        await tester.tap(find.text('Retry'));
        await tester.pump();

        expect(retryCount, 1);
        expect(find.text('Retry'), findsNothing);
        expect(find.text('Password is configured'), findsOneWidget);
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'successful auth skips passphrase prompt when encryption is initialized',
      (tester) async {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(() => controller.signInWithGoogle()).thenAnswer(
          (_) async =>
              const SettingsSyncAuthResult(success: true, isNewUser: false),
        );

        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            syncEncryptionProvider.overrideWith(
              () => _InitializedEncryptionService(),
            ),
            isSyncAuthenticatedProvider.overrideWithValue(false),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue(null),
            hasSyncSaltProvider.overrideWith((_) async => false),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );

        await tester.tap(find.text('Sign in to Sync').last);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.text('Continue with Google'), findsOneWidget);

        await tester.tap(find.text('Continue with Google'));
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(SyncPassphraseDialog), findsNothing);
        verifyNever(() => controller.getStoredSalt());
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'salt lookup failure after sign-in clears progress and allows another attempt',
      (tester) async {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(() => controller.signInWithGoogle()).thenAnswer(
          (_) async =>
              const SettingsSyncAuthResult(success: true, isNewUser: false),
        );

        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(() => controller.getStoredSalt()).thenThrow(StateError('offline'));
        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            syncEncryptionProvider.overrideWith(
              () => _PendingIdentityEncryptionService(exactPassphrase: 'test'),
            ),
            isSyncAuthenticatedProvider.overrideWithValue(false),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue(null),
            hasSyncSaltProvider.overrideWith((_) async => false),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );

        await tester.tap(find.text('Sign in to Sync').last);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.text('Continue with Google'), findsOneWidget);

        await tester.tap(find.text('Continue with Google'));
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(SyncPassphraseDialog), findsNothing);
        verify(() => controller.getStoredSalt()).called(1);
        expect(find.text('Sync error'), findsWidgets);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('Sign in to Sync').last);
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.text('Continue with Google'), findsOneWidget);
        await drainAnimations(tester);
      },
    );

    testWidgets('pending identity retry dialog has no cloud-wipe affordance', (
      tester,
    ) async {
      await pumpScreen(
        tester,
        child: const Scaffold(
          body: SyncPassphraseDialog(
            isNewUser: true,
            isPendingIdentityRetry: true,
          ),
        ),
        overrides: const [],
      );

      expect(find.text('Retry'), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      expect(find.textContaining('Forgot'), findsNothing);
      expect(find.textContaining('Wipe'), findsNothing);
      await drainAnimations(tester);
    });

    testWidgets('ordinary configured identity has no retry affordance', (
      tester,
    ) async {
      await pumpScreen(
        tester,
        child: Scaffold(
          body: SyncAuthSection(
            isEncryptionReady: true,
            hasSalt: true,
            hasPendingEncryptionIdentity: false,
            onUnlock: () {},
            onChangePassphrase: () {},
          ),
        ),
        overrides: const [],
      );

      expect(find.text('Password is configured'), findsOneWidget);
      expect(find.text('Retry'), findsNothing);
      await drainAnimations(tester);
    });

    testWidgets(
      'reauthentication Sync Now uses the configured passphrase flow and '
      'only clears a wrong derived key',
      (tester) async {
        final controller = _MockSettingsSyncController();
        final salt = Uint8List.fromList([1, 2, 3, 4]);
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(() => controller.sync(userRequested: true)).thenAnswer(
          (_) async => const SettingsSyncResult(
            success: false,
            reason: SyncStatusReason.reauthenticationRequired,
          ),
        );
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(10);
        when(() => controller.getStoredSalt()).thenAnswer((_) async => salt);
        when(
          () => controller.readGenerationReauthenticationIdentity(),
        ).thenAnswer(
          (_) async => SettingsGenerationReauthentication(
            salt: salt,
            fromGeneration: 2,
            toGeneration: 3,
          ),
        );
        when(
          () => controller.stageEncryptionCandidate('wrong', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.verifyPassphrase(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.incrementFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 1);
        when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});
        when(() => controller.cancelLocalAccountReset()).thenReturn(null);

        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await pumpScreen(
          tester,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(true),
              isSyncReadyProvider.overrideWithValue(true),
              syncEnabledProvider.overrideWith((_) async => true),
              deviceSyncAdmissionProvider.overrideWith((_) async => true),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
            child: const SyncSettingsScreen(),
          ),
          overrides: fixture.overrides,
        );

        await tester.ensureVisible(find.text('Sync Now'));
        // Let the scroll-into-view animation settle so the tap lands in-viewport
        // (pumpAndSettle would hang on this screen's looping animations).
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.tap(find.text('Sync Now'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(SyncPassphraseDialog), findsOneWidget);
        expect(find.text('Enter Passphrase'), findsOneWidget);
        verifyNever(() => controller.clearEncryptionKey());
        verifyNever(() => controller.handleCloudAccountWiped());
        verifyNever(() => controller.signOut());

        await tester.enterText(find.byType(TextField), 'wrong');
        await tester.tap(find.text('Unlock'));
        // Allow the wrong-passphrase dialog resubmission to settle to a single
        // instance (old dialog's exit + new dialog's enter transition).
        for (var i = 0; i < 16; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        verify(
          () => controller.stageEncryptionCandidate('wrong', salt),
        ).called(1);
        verify(() => controller.verifyPassphrase()).called(1);
        verify(() => controller.clearEncryptionKey()).called(1);
        verifyNever(() => controller.persistVerifiedEncryptionKeys());
        verifyNever(() => controller.handleCloudAccountWiped());
        verifyNever(() => controller.signOut());
        expect(find.byType(SyncPassphraseDialog), findsOneWidget);
        expect(
          find.text(
            'Failed to decrypt sync data. Please check your passphrase.',
          ),
          findsOneWidget,
        );
        await drainAnimations(tester);
      },
    );

    testWidgets(
      'valid generation reauthentication presents reconciliation before push '
      'and cancel preserves the blocked state',
      (tester) async {
        final controller = _MockSettingsSyncController();
        final salt = Uint8List.fromList(List<int>.filled(16, 7));
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(() => controller.sync(userRequested: true)).thenAnswer(
          (_) async => const SettingsSyncResult(
            success: false,
            reason: SyncStatusReason.reauthenticationRequired,
          ),
        );
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(10);
        when(
          () => controller.readGenerationReauthenticationIdentity(),
        ).thenAnswer(
          (_) async => SettingsGenerationReauthentication(
            salt: salt,
            fromGeneration: 4,
            toGeneration: 5,
          ),
        );
        when(
          () => controller.stageEncryptionCandidate('valid', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.persistVerifiedEncryptionKeys(),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(() => controller.getCloudDataStats()).thenAnswer(
          (_) async => const SettingsCloudDataStats(
            conversationCount: 0,
            messageCount: 0,
          ),
        );

        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        final conversationId = await fixture.db
            .into(fixture.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Preserved local',
                syncId: const Value('pre-reset-conversation'),
                localRevision: const Value(5),
                pendingSync: const Value(true),
              ),
            );
        await fixture.db
            .into(fixture.db.syncQueue)
            .insert(
              SyncQueueCompanion.insert(
                entityType: 'conversation',
                entityId: conversationId,
                operation: SyncOperation.update,
                baseRevision: const Value(4),
              ),
            );
        await pumpScreen(
          tester,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(true),
              isSyncReadyProvider.overrideWithValue(true),
              syncEnabledProvider.overrideWith((_) async => true),
              deviceSyncAdmissionProvider.overrideWith((_) async => true),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
            child: const SyncSettingsScreen(),
          ),
          overrides: fixture.overrides,
        );

        await tester.ensureVisible(find.text('Sync Now'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.tap(find.text('Sync Now'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.enterText(find.byType(TextField), 'valid');
        await tester.tap(find.text('Unlock'));
        for (var i = 0; i < 16; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(InitialSyncChoiceDialog), findsOneWidget);
        expect(find.text('0 conversations, 0 messages'), findsOneWidget);
        expect(
          find.text(
            'Both this device and the cloud have existing data. '
            'Choose which data to keep.',
          ),
          findsNothing,
        );
        verify(() => controller.sync(userRequested: true)).called(1);
        verifyNever(() => controller.markReady());
        verifyNever(() => controller.setSyncEnabled(true));
        verifyNever(() => controller.applyGenerationCloudWins(any()));
        verifyNever(() => controller.wipeAllRemoteData(forIdentityReset: true));

        await tester.tap(find.text('Cancel'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        expect(find.byType(InitialSyncChoiceDialog), findsNothing);
        verifyNever(() => controller.clearEncryptionKey());
        verifyNever(() => controller.resetFailedDecryptionAttempts());
        verifyNever(() => controller.clearQueue());
        verifyNever(() => controller.clearAllSyncIds());
        verifyNever(() => controller.enqueueAllForInitialSync());
        verifyNever(() => controller.applyGenerationCloudWins(any()));
        verifyNever(() => controller.markReady());
        verifyNever(() => controller.setSyncEnabled(true));
        final preservedConversation =
            (await fixture.db.select(fixture.db.conversations).get()).single;
        expect(preservedConversation.syncId, 'pre-reset-conversation');
        expect(preservedConversation.localRevision, 5);
        expect(preservedConversation.pendingSync, isTrue);
        final preservedQueue =
            (await fixture.db.select(fixture.db.syncQueue).get()).single;
        expect(preservedQueue.operation, SyncOperation.update);
        expect(preservedQueue.baseRevision, 4);
        await drainAnimations(tester);
      },
    );

    for (final activationFails in [false, true]) {
      testWidgets(
        'generation device-wins preserves reset rollback failure=$activationFails',
        (tester) async {
          final controller = _MockSettingsSyncController();
          final authority = TestAccountAuthority();
          when(
            controller.captureAccountOperationAuthority,
          ).thenReturn(authority);
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          final salt = Uint8List.fromList(List<int>.filled(16, 8));
          var syncCalls = 0;
          when(
            () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
          ).thenAnswer((_) async => false);
          when(
            () => controller.resumePendingAnonymousEncryptionSetup(),
          ).thenAnswer((_) async => false);
          when(
            () => controller.loadAttachmentSyncSetting(),
          ).thenAnswer((_) async => false);
          when(() => controller.sync(userRequested: true)).thenAnswer((
            _,
          ) async {
            syncCalls++;
            return const SettingsSyncResult(
              success: false,
              reason: SyncStatusReason.reauthenticationRequired,
            );
          });
          // The full upload after reconciliation is automatic, not a tap.
          when(() => controller.sync()).thenAnswer((_) async {
            syncCalls++;
            return const SettingsSyncResult(success: true);
          });
          when(
            () => controller.isSyncEnabled(),
          ).thenAnswer((_) async => !activationFails);
          when(() => controller.isLockedOut()).thenAnswer((_) async => false);
          when(
            () => controller.getFailedDecryptionAttempts(),
          ).thenAnswer((_) async => 0);
          when(() => controller.maxDecryptionAttempts).thenReturn(10);
          when(
            () => controller.readGenerationReauthenticationIdentity(),
          ).thenAnswer(
            (_) async => SettingsGenerationReauthentication(
              salt: salt,
              fromGeneration: 7,
              toGeneration: 8,
            ),
          );
          when(
            () => controller.stageEncryptionCandidate('valid', salt),
          ).thenAnswer((_) async {});
          when(
            () => controller.persistVerifiedEncryptionKeys(),
          ).thenAnswer((_) async {});
          when(
            () => controller.verifyPassphrase(),
          ).thenAnswer((_) async => true);
          when(() => controller.getCloudDataStats()).thenAnswer(
            (_) async => const SettingsCloudDataStats(
              conversationCount: 2,
              messageCount: 4,
            ),
          );
          when(
            () => controller.resetFailedDecryptionAttempts(),
          ).thenAnswer((_) async {});
          when(
            () => controller.wipeAllRemoteData(
              forIdentityReset: true,
              resetAuthority: authority,
            ),
          ).thenAnswer(
            (_) async => const SettingsWipeRemoteResult(
              success: true,
              conversationsDeleted: 2,
              messagesDeleted: 4,
              attachmentsDeleted: 0,
            ),
          );
          when(
            () => controller.storeCurrentEncryptionIdentity(
              salt,
              resetAuthority: authority,
            ),
          ).thenAnswer((_) async => null);
          when(() => controller.clearQueue()).thenAnswer((_) async {});
          when(() => controller.clearAllSyncIds()).thenAnswer((_) async {});
          when(
            () => controller.enqueueAllForInitialSync(),
          ).thenAnswer((_) async {});
          when(() => controller.completeLocalAccountReset()).thenAnswer((
            _,
          ) async {
            if (activationFails) throw StateError('activation failed');
          });
          when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});
          when(() => controller.cancelLocalAccountReset()).thenReturn(null);
          when(() => controller.setSyncEnabled(false)).thenAnswer((_) async {});
          when(() => controller.pushApiKeys()).thenAnswer((_) async {});

          final fixture = createTestOverrides();
          addTearDown(fixture.db.close);
          await fixture.db
              .into(fixture.db.conversations)
              .insert(ConversationsCompanion.insert(title: 'Device copy'));
          await _openGenerationChoice(tester, controller, fixture.overrides);
          await tester.tap(find.text('Keep Device').first);
          await tester.pump();
          await tester.tap(find.text('Keep Device').last);
          await tester.pump(const Duration(milliseconds: 200));
          await tester.tap(find.text('Delete & Continue'));
          for (var i = 0; i < 20; i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }

          if (activationFails) {
            verifyNever(() => controller.setSyncEnabled(false));
            verifyNever(() => controller.pushApiKeys());
            verify(() => controller.clearEncryptionKey()).called(1);
            expect(syncCalls, 1);
            expect(
              logs,
              contains(contains('event=sync.passphrase_setup.failed')),
            );
            await drainAnimations(tester);
            return;
          }
          verifyInOrder([
            () => controller.wipeAllRemoteData(
              forIdentityReset: true,
              resetAuthority: authority,
            ),
            () => controller.storeCurrentEncryptionIdentity(
              salt,
              resetAuthority: authority,
            ),
            () => controller.clearQueue(),
            () => controller.clearAllSyncIds(),
            () => controller.enqueueAllForInitialSync(),
            () => controller.completeLocalAccountReset(),
            () => controller.pushApiKeys(),
          ]);
          expect(syncCalls, 2, reason: 'the second call is the full upload');
          verify(() => controller.sync(userRequested: true)).called(1);
          verify(() => controller.sync()).called(1);
          verifyNever(() => controller.applyGenerationCloudWins(any()));
          await drainAnimations(tester);
        },
      );
    }

    testWidgets('generation cloud-wins clears local state before full pull', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      final salt = Uint8List.fromList(List<int>.filled(16, 9));
      final reauthentication = SettingsGenerationReauthentication(
        salt: salt,
        fromGeneration: 11,
        toGeneration: 12,
      );
      var syncCalls = 0;
      when(
        () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.resumePendingAnonymousEncryptionSetup(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.loadAttachmentSyncSetting(),
      ).thenAnswer((_) async => false);
      when(() => controller.sync(userRequested: true)).thenAnswer((_) async {
        syncCalls++;
        return const SettingsSyncResult(
          success: false,
          reason: SyncStatusReason.reauthenticationRequired,
        );
      });
      // The zero-cursor pull after reconciliation is automatic, not a tap.
      when(() => controller.sync()).thenAnswer((_) async {
        syncCalls++;
        return const SettingsSyncResult(success: true);
      });
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => controller.isLockedOut()).thenAnswer((_) async => false);
      when(
        () => controller.getFailedDecryptionAttempts(),
      ).thenAnswer((_) async => 0);
      when(() => controller.maxDecryptionAttempts).thenReturn(10);
      when(
        () => controller.readGenerationReauthenticationIdentity(),
      ).thenAnswer((_) async => reauthentication);
      when(
        () => controller.stageEncryptionCandidate('valid', salt),
      ).thenAnswer((_) async {});
      when(
        () => controller.persistVerifiedEncryptionKeys(),
      ).thenAnswer((_) async {});
      when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
      when(() => controller.getCloudDataStats()).thenAnswer(
        (_) async =>
            const SettingsCloudDataStats(conversationCount: 3, messageCount: 9),
      );
      when(
        () => controller.resetFailedDecryptionAttempts(),
      ).thenAnswer((_) async {});
      when(
        () => controller.applyGenerationCloudWins(reauthentication),
      ).thenAnswer((_) async {});
      when(() => controller.setSyncEnabled(true)).thenAnswer((_) async {});
      when(() => controller.markReady()).thenReturn(null);
      when(
        () => controller.pullApiKeysAndInvalidate(),
      ).thenAnswer((_) async => true);
      when(
        () => controller.subscribeToRealtimeUpdates(),
      ).thenAnswer((_) async => true);

      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      await fixture.db
          .into(fixture.db.conversations)
          .insert(ConversationsCompanion.insert(title: 'Device copy'));
      await _openGenerationChoice(tester, controller, fixture.overrides);
      await tester.tap(find.text('Keep Cloud').first);
      await tester.pump();
      await tester.tap(find.text('Keep Cloud').last);
      await tester.pump(const Duration(milliseconds: 200));
      await tester.tap(find.text('Delete & Continue'));
      for (var i = 0; i < 20; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      verifyInOrder([
        () => controller.applyGenerationCloudWins(reauthentication),
        () => controller.setSyncEnabled(true),
        () => controller.markReady(),
        () => controller.pullApiKeysAndInvalidate(),
        () => controller.subscribeToRealtimeUpdates(),
      ]);
      expect(syncCalls, 2, reason: 'the second call is the zero-cursor pull');
      verify(() => controller.sync(userRequested: true)).called(1);
      verify(() => controller.sync()).called(1);
      verifyNever(() => controller.wipeAllRemoteData(forIdentityReset: true));
      await drainAnimations(tester);
    });

    testWidgets(
      'engine activity disables Sync Now without producing a failure snackbar',
      (tester) async {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);

        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await pumpScreen(
          tester,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(true),
              isSyncReadyProvider.overrideWithValue(true),
              syncEnabledProvider.overrideWith((_) async => true),
              deviceSyncAdmissionProvider.overrideWith((_) async => true),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
              syncStatusProvider.overrideWithValue(
                AsyncData(SyncStatus(state: SyncState.idle)),
              ),
              isSyncInProgressProvider.overrideWithValue(true),
            ],
            child: const SyncSettingsScreen(),
          ),
          overrides: fixture.overrides,
        );

        await tester.ensureVisible(find.byType(SyncHero));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        final buttonFinder = find.descendant(
          of: find.byType(SyncHero),
          matching: find.byType(OutlinedButton),
        );
        final button = tester.widget<OutlinedButton>(buttonFinder);
        expect(button.onPressed, isNull);
        expect(find.textContaining('Sync failed'), findsNothing);

        await tester.tap(buttonFinder, warnIfMissed: false);
        await tester.pump();

        verifyNever(
          () => controller.sync(userRequested: any(named: 'userRequested')),
        );
        expect(find.textContaining('Sync failed'), findsNothing);
        await tester.scrollUntilVisible(
          find.text(
            'Your data is encrypted before leaving this device. Only you can read it.',
          ),
          250,
          scrollable: find.byType(Scrollable).first,
        );
        expect(
          find.text(
            'Your data is encrypted before leaving this device. Only you can read it.',
          ),
          findsOneWidget,
        );
        await drainAnimations(tester);
      },
    );

    testWidgets('device consent off shows disabled and prevents Sync Now', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      when(
        () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.resumePendingAnonymousEncryptionSetup(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.loadAttachmentSyncSetting(),
      ).thenAnswer((_) async => false);

      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      await pumpScreen(
        tester,
        child: ProviderScope(
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            isSyncReadyProvider.overrideWithValue(true),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            hasSyncSaltProvider.overrideWith((_) async => true),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
            syncStatusProvider.overrideWithValue(
              AsyncData(SyncStatus(state: SyncState.idle)),
            ),
            isSyncInProgressProvider.overrideWithValue(false),
            syncEnabledProvider.overrideWith((_) async => false),
            deviceSyncAdmissionProvider.overrideWith((_) async => false),
          ],
          child: const SyncSettingsScreen(),
        ),
        overrides: fixture.overrides,
      );

      await tester.ensureVisible(find.byType(SyncHero));
      for (var i = 0; i < 10; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      final buttonFinder = find.descendant(
        of: find.byType(SyncHero),
        matching: find.byType(OutlinedButton),
      );
      expect(buttonFinder, findsNothing);
      final hero = tester.widget<SyncHero>(find.byType(SyncHero));
      expect(hero.enabled, isFalse);
      expect(hero.onSyncNow, isNull);
      expect(find.text('Sync disabled'), findsWidgets);

      verifyNever(
        () => controller.sync(userRequested: any(named: 'userRequested')),
      );
      expect(find.textContaining('Sync failed'), findsNothing);
      await tester.scrollUntilVisible(
        find.text(
          'Your data is encrypted before leaving this device. Only you can read it.',
        ),
        250,
        scrollable: find.byType(Scrollable).first,
      );
      expect(
        find.text(
          'Your data is encrypted before leaving this device. Only you can read it.',
        ),
        findsOneWidget,
      );
      await drainAnimations(tester);
    });

    for (final ready in [true, false]) {
      testWidgets('Cloud Sync after Keep Local asks again, ready=$ready', (
        tester,
      ) async {
        final fixture = StagedAnonymousAccount();
        final identity = LocalDataIdentity.authenticated(fixture.auth.userId!);
        final controller = _promptController();
        when(() => controller.setSyncEnabled(true)).thenAnswer((_) async {});
        when(controller.pullApiKeysAndInvalidate).thenAnswer((_) async => true);
        when(
          controller.subscribeToRealtimeUpdates,
        ).thenAnswer((_) async => true);
        var starts = 0;
        late final ProviderContainer container;
        container = await _pumpPromptScreen(
          tester,
          controller,
          ready: ready,
          overrides: [
            syncAuthProvider.overrideWithValue(fixture.auth),
            secureStorageProvider.overrideWithValue(fixture.storage),
            isAnonymousSyncAccountProvider.overrideWithValue(true),
            isSyncInProgressProvider.overrideWithValue(false),
            syncEnabledProvider.overrideWith((_) async => false),
            deviceSyncAdmissionProvider.overrideWith((_) async => false),
            syncUnlockEnablementProvider.overrideWith(
              (_) async => SyncUnlockEnablement.unset,
            ),
            syncUnlockControllerProvider.overrideWithValue(
              SyncUnlockController(
                controller,
                startBackgroundSync: () => starts++,
              ),
            ),
            legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(
              () async {
                await container
                    .read(localDataSyncConfirmationProvider.notifier)
                    .confirm(identity);
                return const LegacyGuestSyncConfirmationResult(
                  outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
                  enqueuedCount: 1,
                );
              },
            ),
          ],
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        await tester.pumpAndSettle();
        for (final answer in ['Keep Local', 'Sync Now']) {
          expect(
            container.read(localDataSyncConfirmationProvider).isRequired,
            isTrue,
          );
          expect(find.text('Set Up Encryption'), findsNothing);
          final action = find.text(ready ? 'Sync Now' : 'Retry');
          expect(action, findsOneWidget);
          await tester.ensureVisible(action);
          await tester.tap(action);
          await tester.pumpAndSettle();
          expect(find.text('Sync imported data?'), findsOneWidget);
          verifyNever(() => controller.setSyncEnabled(any()));
          verifyNever(() => controller.sync(userRequested: true));
          expect(starts, 0);
          await tester.tap(
            find.descendant(
              of: find.byType(AlertDialog),
              matching: find.text(answer),
            ),
          );
          await tester.pumpAndSettle();
        }
        expect(
          container.read(localDataSyncConfirmationProvider).isRequired,
          isFalse,
        );
        verify(() => controller.setSyncEnabled(true)).called(1);
        expect(starts, ready ? 1 : 0);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
      });
    }

    for (final state in ['staged', 'unreadable', 'other account', 'ready']) {
      testWidgets('failed Guest check on a 12-word account: $state', (
        tester,
      ) async {
        final fixture = StagedAnonymousAccount();
        final auth = fixture.auth;
        final controller = _promptController();
        final identity = LocalDataIdentity.authenticated(auth.userId!);
        final outcome = ValueNotifier<GuestChoiceOutcome?>((
          identity: identity,
          failed: true,
        ));
        addTearDown(outcome.dispose);
        final ready = state == 'ready';
        var inspections = 0;
        if (state == 'other account') {
          when(() => auth.userEmail).thenReturn('other@anon.unboundchat.app');
        }
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final pending = Completer<String?>();
        final journal = await fixture.storage
            .readPendingAnonymousAccountSetup();
        when(
          fixture.storage.readPendingAnonymousAccountSetup,
        ).thenAnswer((_) => pending.future);
        final container = await _pumpPromptScreen(
          tester,
          controller,
          ready: ready,
          overrides: [
            syncAuthProvider.overrideWithValue(auth),
            secureStorageProvider.overrideWithValue(fixture.storage),
            isAnonymousSyncAccountProvider.overrideWithValue(true),
            legacyGuestWorkspaceDetectionProvider.overrideWith((_) async {
              inspections++;
              return const LegacyGuestWorkspaceDetection.completed(
                LegacyGuestWorkspaceChoice.importCompleted,
              );
            }),
            isSyncInProgressProvider.overrideWithValue(false),
            syncEnabledProvider.overrideWith((_) async => false),
            deviceSyncAdmissionProvider.overrideWith((_) async => false),
            syncUnlockEnablementProvider.overrideWith(
              (_) async => SyncUnlockEnablement.disabled,
            ),
          ],
          child: GuestChoiceScope(
            outcome: outcome,
            child: const SyncSettingsScreen(),
          ),
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        await container
            .read(localDataSyncConfirmationProvider.notifier)
            .activate(identity);
        expect(
          container.read(localDataSyncConfirmationProvider).isRequired,
          isFalse,
        );
        await tester.pump();
        expect(find.text('Set Up Encryption'), findsNothing);
        if (state == 'unreadable') {
          pending.completeError(StateError('storage unavailable'));
        } else {
          pending.complete(ready ? null : journal);
        }
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        if (ready) {
          expect(find.text('Sync error'), findsNothing);
          await tester.tap(find.text('Sync Now'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(find.text('Sync error'), findsOneWidget);
          verifyNever(() => controller.setSyncEnabled(any()));
          verifyNever(() => controller.sync(userRequested: true));
        } else if (state == 'unreadable') {
          expect(find.text('Set Up Encryption'), findsNothing);
          expect(find.text('Retry'), findsOneWidget);
          expect(
            lines,
            contains(
              allOf(
                contains(
                  'event=${LogEvents.settingsPendingAnonymousSetupFailed.id}',
                ),
                contains('state=inspect_failed'),
              ),
            ),
          );
        } else if (state == 'staged') {
          expect(find.text('Set Up Encryption'), findsNothing);
          expect(find.text('Sync error'), findsOneWidget);
          expect(find.text('Retry'), findsOneWidget);
          verifyNever(controller.resumePendingAnonymousEncryptionSetup);
          final listener = container.listen(
            legacyGuestWorkspaceDetectionProvider,
            (_, _) {},
          );
          addTearDown(listener.close);
          expect(inspections, 1);
          await tester.ensureVisible(find.text('Retry'));
          await tester.tap(find.text('Retry'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(inspections, 2);
          verifyNever(controller.resumePendingAnonymousEncryptionSetup);
          outcome.value = (identity: identity, failed: false);
          await tester.ensureVisible(find.text('Retry'));
          await tester.tap(find.text('Retry'));
          await tester.pump();
          verify(controller.resumePendingAnonymousEncryptionSetup).called(1);
        } else {
          expect(find.text('Set Up Encryption'), findsOneWidget);
        }
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        await drainAnimations(tester);
      });
    }

    for (final (stored, joining, interruption) in [
      (null, false, null),
      (true, false, null),
      (false, false, null),
      (null, true, null),
      (false, false, 'write'),
      (false, false, 'closed'),
    ]) {
      testWidgets(
        'Sync Now on a stored value of $stored for a 12-word account, joining=$joining, Guest=$interruption',
        (tester) async {
          final controller = _promptController();
          final auth = MockSyncAuthService()
            ..stubEncryptionIdentityOperation(owner: 'account');
          bool? value = stored;
          final setup = joining ? Completer<bool>() : null;
          when(
            () => controller.activeAnonymousSetup,
          ).thenAnswer((_) => setup?.future);
          when(
            auth.readSyncEnabledRaw,
          ).thenAnswer((_) async => value?.toString());
          when(
            controller.resetFailedDecryptionAttempts,
          ).thenAnswer((_) async {});
          when(
            () => controller.setSyncEnabled(true),
          ).thenAnswer((_) async => value = true);
          Future<bool> yes(Invocation _) async => true;
          when(controller.pullApiKeysAndInvalidate).thenAnswer(yes);
          when(controller.subscribeToRealtimeUpdates).thenAnswer(yes);
          when(
            () => controller.sync(userRequested: true),
          ).thenAnswer((_) async => const SettingsSyncResult(success: true));
          if (interruption != null) {
            when(() => auth.userId).thenReturn('account');
            await _interruptGuestSync(tester, controller, auth, interruption);
            expect(value, isFalse);
            verifyNever(() => controller.sync(userRequested: true));
            verifyNever(controller.subscribeToRealtimeUpdates);
            when(
              () => controller.setSyncEnabled(true),
            ).thenAnswer((_) async => value = true);
          }
          final container = await _pumpPromptScreen(
            tester,
            controller,
            child: ProviderScope(
              overrides: [
                syncUnlockControllerProvider.overrideWithValue(
                  SyncUnlockController(
                    controller,
                    startBackgroundSync: () => fail('duplicate sync'),
                  ),
                ),
                syncAuthProvider.overrideWithValue(auth),
                isAnonymousSyncAccountProvider.overrideWithValue(true),
                isSyncEncryptionReadyProvider.overrideWithValue(true),
                isSyncReadyProvider.overrideWithValue(true),
                isSyncInProgressProvider.overrideWithValue(false),
                syncEnabledProvider.overrideWith((_) async => value ?? false),
                deviceSyncAdmissionProvider.overrideWith(
                  (_) async => value != false,
                ),
                syncUnlockEnablementProvider.overrideWith(
                  (_) async => switch (stored) {
                    true => SyncUnlockEnablement.enabled,
                    false => SyncUnlockEnablement.disabled,
                    null => SyncUnlockEnablement.unset,
                  },
                ),
              ],
              child: const SyncSettingsScreen(),
            ),
          );
          expect(
            find.text(stored == true ? 'Sync enabled' : 'Sync disabled'),
            findsWidgets,
          );
          final disclosure = find.text(
            lookupAppLocalizations(
              const Locale('en'),
            ).legacyGuestWorkspaceSyncAccountScope,
          );
          expect(disclosure, stored == true ? findsNothing : findsOneWidget);
          if (stored != true) {
            expect(
              tester.getTopLeft(disclosure).dy,
              greaterThan(tester.getBottomLeft(find.text('Sync Now')).dy),
            );
          }
          expect(value, stored);
          expect(find.byType(SyncPassphraseDialog), findsNothing);
          await tester.tap(find.text('Sync Now'));
          await tester.pump();
          if (setup != null) {
            verifyNever(() => controller.sync(userRequested: true));
            value = true;
            container.invalidate(syncEnabledProvider);
            setup.complete(true);
            await tester.pump();
            verifyNever(() => controller.setSyncEnabled(any()));
            verifyNever(controller.subscribeToRealtimeUpdates);
          }
          await tester.pump(const Duration(milliseconds: 300));
          expect(value, isTrue);
          if (stored == true) {
            verifyNever(() => controller.setSyncEnabled(any()));
          }
          verifyNever(controller.resetFailedDecryptionAttempts);
          expect(find.text('Sync enabled'), findsWidgets);
          expect(disclosure, findsNothing);
          verify(() => controller.sync(userRequested: true)).called(1);
          await drainAnimations(tester);
        },
      );
    }

    for (final signOutBehavior in ['throws', 'times out']) {
      testWidgets(
        '$signOutBehavior sign-out preserves local sync state, reports the '
        'error, and logs exactly one terminal event',
        (tester) async {
          final emittedLines = <String>[];
          AppLogger.instance.installSessionSink(emittedLines.add);
          addTearDown(AppLogger.instance.clearSessionSink);

          final controller = _MockSettingsSyncController();
          when(
            () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
          ).thenAnswer((_) async => false);
          when(
            () => controller.resumePendingAnonymousEncryptionSetup(),
          ).thenAnswer((_) async => false);
          when(
            () => controller.loadAttachmentSyncSetting(),
          ).thenAnswer((_) async => false);
          if (signOutBehavior == 'throws') {
            when(
              () => controller.signOut(),
            ).thenThrow(StateError('sign-out failed'));
          } else {
            when(
              () => controller.signOut(),
            ).thenAnswer((_) => Completer<void>().future);
          }

          await pumpScreen(
            tester,
            child: const SyncSettingsScreen(),
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(true),
              isSyncReadyProvider.overrideWithValue(false),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
          );

          await tester.tap(find.text('Sign Out'));
          await tester.pump();
          await tester.tap(find.widgetWithText(TextButton, 'Sign Out'));
          await tester.pump();
          if (signOutBehavior == 'times out') {
            await tester.pump(InteractionBudgets.network);
            await tester.pump();
          }

          expect(find.text('Sync error'), findsOneWidget);
          verifyNever(() => controller.clearSyncState());
          verifyNever(() => controller.clearEncryptionKey());
          final failedEvents = emittedLines
              .where((line) => line.contains('event=auth.sign_out.failed'))
              .toList();
          if (signOutBehavior == 'throws') {
            expect(failedEvents, hasLength(1));
          } else {
            // A deadline is an unknown outcome, not a failure: one timed-out
            // event that names the sign-out operation, and no failed event.
            expect(failedEvents, isEmpty);
            final timedOutEvents = emittedLines
                .where(
                  (line) =>
                      line.contains(
                        'event=performance.bounded_operation.timed_out',
                      ) &&
                      line.contains('boundedEvent=auth_sign_out_failed'),
                )
                .toList();
            expect(timedOutEvents, hasLength(1));
          }
          await drainAnimations(tester);
        },
      );
    }

    for (final guestAtClear in [false, true]) {
      testWidgets(
        'post-sign-out key clear uses the physical binding after queue clear (Guest=$guestAtClear)',
        (tester) async {
          final controller = _promptController();
          final guest = MockSecureStorageService();
          final account = MockSecureStorageService();
          when(
            () => guest.localDataIdentity,
          ).thenReturn(const LocalDataIdentity.guest());
          when(
            () => account.localDataIdentity,
          ).thenReturn(LocalDataIdentity.authenticated('fixture-owner'));
          when(() => guest.delete(any())).thenAnswer((_) async {});
          when(controller.signOut).thenAnswer((_) async {});
          var storage = guestAtClear ? account : guest;
          late ProviderContainer container;
          when(controller.clearSyncState).thenAnswer((_) async {
            storage = guestAtClear ? guest : account;
            container.invalidate(secureStorageProvider);
          });
          await pumpScreen(
            tester,
            child: const SyncSettingsScreen(),
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(true),
              isSyncReadyProvider.overrideWithValue(false),
              syncUserEmailProvider.overrideWithValue('fixture@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
              secureStorageProvider.overrideWith((_) => storage),
              syncEncryptionProvider.overrideWith(SyncEncryptionService.new),
            ],
          );
          container = ProviderScope.containerOf(
            tester.element(find.byType(SyncSettingsScreen)),
            listen: false,
          );
          final encryption = container.read(syncEncryptionProvider.notifier);
          await tester.tap(find.text('Sign Out'));
          await tester.pump();
          await tester.tap(find.widgetWithText(TextButton, 'Sign Out'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 500));
          verify(controller.clearSyncState).called(1);
          expect(
            container.read(syncEncryptionProvider.notifier),
            same(encryption),
          );
          verifyNever(() => account.delete(any()));
          if (guestAtClear) {
            verify(() => guest.delete('sync_key_material_v2')).called(1);
          } else {
            verifyNever(() => guest.delete(any()));
          }
          await drainAnimations(tester);
        },
      );
    }

    testWidgets(
      'remote wipe timeout reports unknown, releases the reset guard, and '
      'does not open replacement-identity setup',
      (tester) async {
        final emittedLines = <String>[];
        AppLogger.instance.installSessionSink(emittedLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.wipeAllRemoteData(forIdentityReset: true),
        ).thenAnswer((_) => Completer<SettingsWipeRemoteResult>().future);
        when(() => controller.cancelLocalAccountReset()).thenReturn(null);

        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: [
            syncIdentityResetOfferedProvider.overrideWithValue(true),
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            isSyncReadyProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            hasSyncSaltProvider.overrideWith((_) async => true),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
        );

        await tester.tap(find.text('Change Passphrase'));
        await tester.pump();
        await expectDialogScroll(tester);
        await tester.tap(
          find.widgetWithText(FilledButton, 'Change Passphrase'),
        );
        await tester.pump();
        await tester.pump(InteractionBudgets.longOperation);
        await tester.pump();

        expect(
          find.text(
            "Couldn't confirm the cloud wipe finished. Some of your cloud "
            'data may still be there — check your connection and try again.',
          ),
          findsOneWidget,
        );
        verify(() => controller.cancelLocalAccountReset()).called(1);
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        final timedOutEvents = emittedLines
            .where((line) => line.contains('event=sync.remote_wipe.timed_out'))
            .toList();
        expect(timedOutEvents, hasLength(1));
        expect(
          emittedLines.any(
            (line) => line.contains('event=sync.remote_wipe.failed'),
          ),
          isFalse,
        );
        await drainAnimations(tester);
      },
    );

    group('while wiping is paused', () {
      List<Override> readyScreen(_MockSettingsSyncController controller) => [
        settingsSyncControllerProvider.overrideWithValue(controller),
        isSyncAuthenticatedProvider.overrideWithValue(true),
        isSyncEncryptionReadyProvider.overrideWithValue(true),
        isSyncReadyProvider.overrideWithValue(false),
        syncUserEmailProvider.overrideWithValue('account@example.test'),
        hasSyncSaltProvider.overrideWith((_) async => true),
        hasPendingSyncEncryptionIdentityProvider.overrideWith(
          (_) async => false,
        ),
      ];

      _MockSettingsSyncController restoringController() {
        final controller = _MockSettingsSyncController();
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(() => controller.cancelLocalAccountReset()).thenReturn(null);
        return controller;
      }

      void expectNothingWiped(_MockSettingsSyncController controller) {
        verifyNever(
          () => controller.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        );
        verifyNever(() => controller.clearEncryptionKey());
      }

      /// The remote-wipe blocked lines logged while the test runs.
      Iterable<String> Function() captureBlocked() {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        return () => logs.where(
          (line) => line.contains('event=sync.remote_wipe.blocked'),
        );
      }

      Matcher pausedAt(String entry) => allOf(
        contains('reason=identity_reset_paused'),
        contains('entry=$entry'),
      );

      testWidgets('Change Passphrase explains the pause and wipes nothing', (
        tester,
      ) async {
        final blocked = captureBlocked();
        final controller = restoringController();
        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(),
          overrides: readyScreen(controller),
        );

        await tester.tap(find.text('Change Passphrase'));
        await tester.pumpAndSettle();

        expect(find.text('Changing your passphrase is paused'), findsOneWidget);
        expect(
          find.text(
            'Changing it wipes the cloud and starts sync fresh, which can '
            'leave sync stuck right now, so it is paused while we fix it. '
            'Your current passphrase keeps working on all your devices.',
          ),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(FilledButton, 'Change Passphrase'),
          findsNothing,
        );
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        expect(find.text('Changing your passphrase is paused'), findsNothing);
        expectNothingWiped(controller);
        expect(blocked(), [pausedAt('change_passphrase')]);
        await drainAnimations(tester);
      });

      testWidgets('an already-confirmed reset route explains the pause and '
          'wipes nothing', (tester) async {
        final blocked = captureBlocked();
        final controller = restoringController();
        await pumpScreen(
          tester,
          child: const SyncSettingsScreen(confirmedPassphraseReset: true),
          overrides: readyScreen(controller),
        );
        await tester.pumpAndSettle();

        expect(find.text('Forgot Passphrase?'), findsOneWidget);
        expect(find.text('Wipe & Start Fresh'), findsNothing);
        expect(find.text('Wiping cloud data...'), findsNothing);
        // No passphrase field is behind this dialog, so it only closes.
        expect(find.text('Back to passphrase'), findsNothing);
        await tester.tap(find.text('Close'));
        await tester.pumpAndSettle();
        expect(find.text('Forgot Passphrase?'), findsNothing);
        expectNothingWiped(controller);
        expect(blocked(), [pausedAt('old_route')]);
        // The visit continues as an ordinary one.
        verify(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).called(1);
        await drainAnimations(tester);
      });

      testWidgets('first-time setup keeps Keep Device visible but disabled', (
        tester,
      ) async {
        final controller = restoringController();
        final salt = Uint8List(16);
        when(
          () => controller.hasPendingEncryptionIdentity(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(() => controller.getStoredSalt()).thenAnswer((_) async => salt);
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(10);
        when(() => controller.beginInitialSyncReconciliation()).thenAnswer(
          (_) async => SettingsSyncReconciliation(MockSyncService(), () {}),
        );
        when(
          () => controller.stageEncryptionCandidate('valid', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.persistVerifiedEncryptionKeys(),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(() => controller.getCloudDataStats()).thenAnswer(
          (_) async => const SettingsCloudDataStats(
            conversationCount: 2,
            messageCount: 4,
          ),
        );
        when(() => controller.setSyncEnabled(false)).thenAnswer((_) async {});
        when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await fixture.db
            .into(fixture.db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Unsynced device'));
        await pumpScreen(
          tester,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(false),
              isSyncReadyProvider.overrideWithValue(false),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
            child: const SyncSettingsScreen(),
          ),
          overrides: fixture.overrides,
        );
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.enterText(find.byType(TextField), 'valid');
        await tester.tap(find.text('Unlock').last);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        _expectKeepDevicePaused(tester);
        await tester.tap(find.text('Cancel'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        verifyNever(
          () => controller.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        );
        await drainAnimations(tester);
      });

      testWidgets('first-time Keep all keeps both sides and the identity', (
        tester,
      ) async {
        final controller = restoringController();
        final salt = Uint8List(16);
        when(
          () => controller.hasPendingEncryptionIdentity(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(() => controller.getStoredSalt()).thenAnswer((_) async => salt);
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(10);
        when(() => controller.beginInitialSyncReconciliation()).thenAnswer(
          (_) async => SettingsSyncReconciliation(MockSyncService(), () {}),
        );
        when(
          () => controller.stageEncryptionCandidate('valid', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.persistVerifiedEncryptionKeys(),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(() => controller.getCloudDataStats()).thenAnswer(
          (_) async => const SettingsCloudDataStats(
            conversationCount: 2,
            messageCount: 4,
          ),
        );
        // Held open so the progress text can be read while the work runs.
        final clearing = Completer<void>();
        when(
          () => controller.clearAllSyncIds(),
        ).thenAnswer((_) => clearing.future);
        when(
          () => controller.enqueueAllForInitialSync(),
        ).thenAnswer((_) async {});
        when(
          () => controller.resetFailedDecryptionAttempts(),
        ).thenAnswer((_) async {});
        when(() => controller.setSyncEnabled(true)).thenAnswer((_) async {});
        when(() => controller.markReady()).thenReturn(null);
        when(
          () => controller.pullApiKeysAndInvalidate(),
        ).thenAnswer((_) async => true);
        when(
          () => controller.subscribeToRealtimeUpdates(),
        ).thenAnswer((_) async => true);
        when(
          () => controller.sync(),
        ).thenAnswer((_) async => const SettingsSyncResult(success: true));
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await fixture.db
            .into(fixture.db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Unsynced device'));
        await pumpScreen(
          tester,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(false),
              isSyncReadyProvider.overrideWithValue(false),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith((_) async => true),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
            ],
            child: const SyncSettingsScreen(),
          ),
          overrides: fixture.overrides,
        );
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        await tester.enterText(find.byType(TextField), 'valid');
        await tester.tap(find.text('Unlock').last);
        for (var i = 0; i < 20; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        // Keep Device is paused; Keep all is preselected and still offered.
        _expectKeepDevicePaused(tester);
        // The card title comes first; the primary button carries the same
        // label.
        expect(find.text('Keep All Conversations'), findsNWidgets(2));
        await tester.tap(find.text('Keep All Conversations').last);
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.text('Delete & Continue'), findsNothing);
        expect(find.byType(InitialSyncChoiceDialog), findsNothing);
        expect(find.text('Configuring...'), findsOneWidget);
        clearing.complete();
        for (var i = 0; i < 12; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }

        verifyInOrder([
          () => controller.clearAllSyncIds(),
          () => controller.enqueueAllForInitialSync(),
          () => controller.setSyncEnabled(true),
        ]);
        expectNothingWiped(controller);
        verifyNever(() => controller.clearQueue());
        verifyNever(() => controller.clearSyncState());
        // The identity reset starts by capturing the account authority.
        verifyNever(controller.captureAccountOperationAuthority);
        verifyNever(
          () => controller.completeLocalAccountReset(
            activateSync: any(named: 'activateSync'),
          ),
        );
        expect(
          (await fixture.db.select(fixture.db.conversations).get()).map(
            (row) => row.title,
          ),
          ['Unsynced device'],
          reason: 'no local wipe',
        );
        await drainAnimations(tester);
      });

      testWidgets('generation reconciliation keeps Keep Device visible but '
          'disabled', (tester) async {
        final controller = restoringController();
        final salt = Uint8List.fromList(List<int>.filled(16, 8));
        when(() => controller.sync(userRequested: true)).thenAnswer(
          (_) async => const SettingsSyncResult(
            success: false,
            reason: SyncStatusReason.reauthenticationRequired,
          ),
        );
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(10);
        when(
          () => controller.readGenerationReauthenticationIdentity(),
        ).thenAnswer(
          (_) async => SettingsGenerationReauthentication(
            salt: salt,
            fromGeneration: 7,
            toGeneration: 8,
          ),
        );
        when(
          () => controller.stageEncryptionCandidate('valid', salt),
        ).thenAnswer((_) async {});
        when(
          () => controller.persistVerifiedEncryptionKeys(),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(() => controller.getCloudDataStats()).thenAnswer(
          (_) async => const SettingsCloudDataStats(
            conversationCount: 2,
            messageCount: 4,
          ),
        );
        when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await fixture.db
            .into(fixture.db.conversations)
            .insert(ConversationsCompanion.insert(title: 'Device copy'));
        await _openGenerationChoice(
          tester,
          controller,
          fixture.overrides,
          resetOffered: false,
        );

        _expectKeepDevicePaused(tester);
        await tester.tap(find.text('Cancel'));
        for (var i = 0; i < 10; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        verifyNever(
          () => controller.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        );
        verifyNever(() => controller.applyGenerationCloudWins(any()));
        await drainAnimations(tester);
      });
    });

    for (final authenticated in [false, true]) {
      testWidgets(
        'dark S7 leaves the ${authenticated ? 'signed-in' : 'Guest'} screen unchanged',
        (tester) async {
          final baseline = await _pumpS7Scenario(
            tester,
            authenticated: authenticated,
          );
          expect(
            find.text(authenticated ? 'Sync Account' : 'Sign in to Sync'),
            findsOneWidget,
          );
          expect(find.text(_stoppedAccountTitle), findsNothing);
          await tester.pumpWidget(const SizedBox.shrink());

          final closedGate = await _pumpS7Scenario(
            tester,
            authenticated: authenticated,
            flag: SyncStoppedAccountFlag.oldBuildWipe,
          );
          expect(closedGate.hero, baseline.hero);
          expect(closedGate.text, baseline.text);
          expect(find.text(_stoppedAccountTitle), findsNothing);
          if (!authenticated) {
            await tester.pumpWidget(const SizedBox.shrink());
            final noWipe = await _pumpS7Scenario(tester, resetOffered: true);
            expect(noWipe.hero, baseline.hero);
            expect(noWipe.text, baseline.text);
            expect(find.text(_stoppedAccountTitle), findsNothing);
          }
          await drainAnimations(tester);
        },
      );
    }

    testWidgets('the stopped-account row opens the shipped support sheet', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      try {
        await _pumpS7Scenario(
          tester,
          resetOffered: true,
          flag: SyncStoppedAccountFlag.oldBuildWipe,
        );
        final row = find.ancestor(
          of: find.text(_stoppedAccountTitle),
          matching: find.byType(SettingsRow),
        );
        expect(row, findsOneWidget);
        expect(
          tester.getSemantics(row).label,
          allOf(
            contains(_stoppedAccountTitle),
            contains(
              'Contact the developer about Cloud Sync for this account.',
            ),
          ),
        );
        await tester.tap(find.text(_stoppedAccountTitle));
        for (var frame = 0; frame < 8; frame++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(ContactDeveloperSheet), findsOneWidget);
        await drainAnimations(tester);
      } finally {
        semantics.dispose();
      }
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      await renderAndAssertHealthy(
        tester,
        child: const SyncSettingsScreen(),
        overrides: [...overrides, ...streamOverrides()],
        screenName: 'SyncSettingsScreen',
      );
    });
  });
}

const _stoppedAccountTitle = 'Cloud Sync is stopped for this account';

Future<({String hero, List<String> text})> _pumpS7Scenario(
  WidgetTester tester, {
  bool authenticated = false,
  bool resetOffered = false,
  SyncStoppedAccountFlag? flag,
}) async {
  final fixture = createTestOverrides();
  addTearDown(fixture.db.close);
  final controller = _MockSettingsSyncController();
  when(
    () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
  ).thenAnswer((_) async => false);
  when(
    () => controller.resumePendingAnonymousEncryptionSetup(),
  ).thenAnswer((_) async => false);
  when(
    () => controller.loadAttachmentSyncSetting(),
  ).thenAnswer((_) async => false);
  await pumpScreen(
    tester,
    child: ProviderScope(
      overrides: [
        settingsSyncControllerProvider.overrideWithValue(controller),
        isSyncAuthenticatedProvider.overrideWithValue(authenticated),
        isSyncEncryptionReadyProvider.overrideWithValue(authenticated),
        isSyncReadyProvider.overrideWithValue(false),
        syncUserEmailProvider.overrideWithValue(
          authenticated ? 'account@example.test' : null,
        ),
        hasSyncSaltProvider.overrideWith((_) async => authenticated),
        hasPendingSyncEncryptionIdentityProvider.overrideWith(
          (_) async => false,
        ),
        if (resetOffered)
          syncIdentityResetOfferedProvider.overrideWithValue(true),
        if (flag != null)
          syncStoppedAccountFlagProvider.overrideWithBuild((_, _) => flag),
      ],
      child: const SyncSettingsScreen(),
    ),
    overrides: fixture.overrides,
  );
  return (
    hero: tester.widget<SyncHero>(find.byType(SyncHero)).status,
    text: tester
        .widgetList<Text>(
          find.descendant(
            of: find.byType(SyncSettingsScreen),
            matching: find.byType(Text),
          ),
        )
        .map((text) => text.data ?? text.textSpan!.toPlainText())
        .toList(),
  );
}

Future<void> _openGenerationChoice(
  WidgetTester tester,
  _MockSettingsSyncController controller,
  List<Override> fixtureOverrides, {
  bool resetOffered = true,
}) async {
  await pumpScreen(
    tester,
    child: ProviderScope(
      overrides: [
        if (resetOffered)
          syncIdentityResetOfferedProvider.overrideWithValue(true),
        settingsSyncControllerProvider.overrideWithValue(controller),
        isSyncAuthenticatedProvider.overrideWithValue(true),
        isSyncEncryptionReadyProvider.overrideWithValue(true),
        isSyncReadyProvider.overrideWithValue(true),
        syncEnabledProvider.overrideWith((_) async => true),
        deviceSyncAdmissionProvider.overrideWith((_) async => true),
        syncUserEmailProvider.overrideWithValue('account@example.test'),
        hasSyncSaltProvider.overrideWith((_) async => true),
        hasPendingSyncEncryptionIdentityProvider.overrideWith(
          (_) async => false,
        ),
      ],
      child: const SyncSettingsScreen(),
    ),
    overrides: fixtureOverrides,
  );
  await tester.ensureVisible(find.text('Sync Now'));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.tap(find.text('Sync Now'));
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.enterText(find.byType(TextField), 'valid');
  await tester.tap(find.text('Unlock'));
  for (var i = 0; i < 16; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  expect(find.byType(InitialSyncChoiceDialog), findsOneWidget);
}

const _newPassphrase = 'Fixture-passphrase-1';

/// Pumps the malformed pending identity state with a recovery that restarts
/// under a binding whose liveness the test controls.
Future<_MockSettingsSyncController> _pumpRestartedRecovery(
  WidgetTester tester,
  bool Function() isCurrent,
) async {
  final controller = _MockSettingsSyncController();
  when(
    () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
  ).thenAnswer((_) async => false);
  when(
    () => controller.loadAttachmentSyncSetting(),
  ).thenAnswer((_) async => false);
  when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
  when(() => controller.cancelLocalAccountReset()).thenReturn(null);
  when(() => controller.discardMalformedPendingEncryptionIdentity()).thenAnswer(
    (_) async => (
      result: MalformedPendingIdentityRecoveryResult.restarted,
      isCurrent: isCurrent,
    ),
  );
  // A refused store ends the apply path right after the call under test.
  when(() => controller.initializeAndStoreEncryptionIdentity(any())).thenAnswer(
    (_) async => SettingsSyncController.syncServerWriteDeniedErrorCode,
  );
  when(
    () => controller.hasPendingEncryptionIdentity(),
  ).thenAnswer((_) async => true);

  await pumpScreen(
    tester,
    child: const SyncSettingsScreen(),
    overrides: [
      settingsSyncControllerProvider.overrideWithValue(controller),
      isSyncAuthenticatedProvider.overrideWithValue(true),
      isSyncEncryptionReadyProvider.overrideWithValue(false),
      isSyncReadyProvider.overrideWithValue(false),
      syncUserEmailProvider.overrideWithValue('account@example.test'),
      hasSyncSaltProvider.overrideWith((_) async => false),
      hasPendingSyncEncryptionIdentityProvider.overrideWith(
        (_) async =>
            throw StateError('Invalid pending encryption identity state'),
      ),
    ],
  );
  return controller;
}

Future<void> _submitNewPassphrase(WidgetTester tester) async {
  final fields = find.descendant(
    of: find.byType(SyncPassphraseDialog),
    matching: find.byType(TextField),
  );
  await tester.enterText(fields.at(0), _newPassphrase);
  await tester.enterText(fields.at(1), _newPassphrase);
  final acknowledge = find.text('I understand I must remember this passphrase');
  await tester.ensureVisible(acknowledge);
  await tester.tap(acknowledge);
  await tester.pump();
  final submit = find.text('Create & Continue');
  await tester.ensureVisible(submit);
  await tester.tap(submit);
  await tester.pumpAndSettle();
}

/// The open choice dialog came from the screen with Keep Device disabled.
void _expectKeepDevicePaused(WidgetTester tester) {
  final dialog = find.byType(InitialSyncChoiceDialog);
  expect(dialog, findsOneWidget);
  expect(
    tester.widget<InitialSyncChoiceDialog>(dialog).keepDeviceOffered,
    isFalse,
  );
  expect(find.text('Keep Device'), findsOneWidget);
  expect(
    find.textContaining('so it is paused while we fix it. Cancel keeps sync'),
    findsOneWidget,
  );
  // Keep Cloud still replaces this device's chats, so its warning stays;
  // only the preselected Keep all of initial setup hides it.
  final initialSetup =
      tester.widget<InitialSyncChoiceDialog>(dialog).mode ==
      InitialSyncChoiceMode.initialSetup;
  expect(
    find.text(
      "The data you don't choose will be permanently deleted. "
      'This cannot be undone.',
    ),
    initialSetup ? findsNothing : findsOneWidget,
  );
}

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {
  _MockSettingsSyncController() {
    when(
      () => resumePendingAnonymousEncryptionSetup(),
    ).thenAnswer((_) async => false);
  }
}

Future<void> _interruptGuestSync(
  WidgetTester tester,
  SettingsSyncController controller,
  MockSyncAuthService auth,
  String interruption,
) async {
  final lines = <String>[];
  AppLogger.instance.installSessionSink(lines.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  final identity = LocalDataIdentity.authenticated('account');
  final confirmed = Completer<void>();
  late final ProviderContainer container;
  container = ProviderContainer(
    overrides: [
      settingsSyncControllerProvider.overrideWithValue(controller),
      syncAuthProvider.overrideWithValue(auth),
      isAnonymousSyncAccountProvider.overrideWithValue(true),
      syncUnlockEnablementProvider.overrideWith(
        (_) async => SyncUnlockEnablement.disabled,
      ),
      isSyncReadyProvider.overrideWithValue(false),
      legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(() async {
        await container
            .read(localDataSyncConfirmationProvider.notifier)
            .confirm(identity);
        if (interruption == 'closed') await confirmed.future;
        return const LegacyGuestSyncConfirmationResult(
          outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
          enqueuedCount: 1,
        );
      }),
    ],
  );
  addTearDown(container.dispose);
  container.read(localDataIdentityProvider.notifier).setForTesting(identity);
  when(
    () => controller.setSyncEnabled(true),
  ).thenThrow(StateError('write failed'));
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: Consumer(
          builder: (context, ref, _) => Scaffold(
            body: TextButton(
              onPressed: () =>
                  showLegacyGuestSyncConfirmation(context: context, ref: ref),
              child: const Text('Guest'),
            ),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('Guest'));
  await tester.pumpAndSettle();
  await tester.tap(find.text('Sync Now'));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 350));
  expect(container.read(localDataSyncConfirmationProvider).isRequired, isFalse);
  if (interruption == 'closed') {
    await tester.pumpWidget(const SizedBox.shrink());
    confirmed.complete();
    await tester.pump();
    verifyNever(() => controller.setSyncEnabled(true));
  } else {
    expect(find.text('Sync error'), findsOneWidget);
    expect(
      lines,
      contains(
        allOf(
          contains(
            'event=${LogEvents.settingsLegacyGuestWorkspacePromptDegraded.id}',
          ),
          contains('phase=enable_sync'),
        ),
      ),
    );
    await tester.pumpWidget(const SizedBox.shrink());
  }
}

_MockSettingsSyncController _promptController({bool pending = false}) {
  final controller = _MockSettingsSyncController();
  when(
    controller.tryRestoreEncryptionKeyAndPullApiKeys,
  ).thenAnswer((_) async => false);
  when(controller.loadAttachmentSyncSetting).thenAnswer((_) async => false);
  when(
    controller.hasPendingEncryptionIdentity,
  ).thenAnswer((_) async => pending);
  when(controller.getStoredSalt).thenAnswer((_) async => null);
  when(controller.isSyncEnabled).thenAnswer((_) async => false);
  when(controller.handleCloudAccountWiped).thenAnswer((_) async {});
  return controller;
}

Future<ProviderContainer> _pumpPromptScreen(
  WidgetTester tester,
  SettingsSyncController controller, {
  Widget child = const SyncSettingsScreen(),
  bool Function()? authenticated,
  bool ready = false,
  List<Override> overrides = const [],
}) async {
  await pumpScreen(
    tester,
    child: child,
    overrides: [
      settingsSyncControllerProvider.overrideWithValue(controller),
      isSyncAuthenticatedProvider.overrideWith(
        (_) => authenticated?.call() ?? true,
      ),
      isSyncEncryptionReadyProvider.overrideWithValue(ready),
      isSyncReadyProvider.overrideWithValue(ready),
      hasSyncSaltProvider.overrideWith((_) async => false),
      hasPendingSyncEncryptionIdentityProvider.overrideWith((_) async => false),
      ...overrides,
    ],
  );
  return ProviderScope.containerOf(
    tester.element(find.byType(SyncSettingsScreen)),
    listen: false,
  );
}

class _PendingIdentityEncryptionService extends SyncEncryptionService {
  _PendingIdentityEncryptionService({
    required this.exactPassphrase,
    this.beforeVerify,
  });

  final String exactPassphrase;
  final Future<void> Function()? beforeVerify;
  String? passphrase;
  Uint8List? observedSalt;
  EncryptedSyncData? verifier;
  int clearCount = 0;

  @override
  SyncEncryptionState build() => const SyncEncryptionState();

  @override
  Future<void> initializeWithPassphrase(
    String passphrase,
    Uint8List salt, {
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    this.passphrase = passphrase;
    observedSalt = Uint8List.fromList(salt);
  }

  @override
  Future<EncryptedSyncData> encryptVerifier({
    SyncCiphertextContext? context,
  }) async {
    return EncryptedSyncData(
      encryptedContent: 'staged-ciphertext',
      nonce: 'staged-nonce',
    );
  }

  @override
  Future<bool> tryDecryptVerifier(
    EncryptedSyncData verifier, {
    SyncCiphertextContext? context,
  }) async {
    this.verifier = verifier;
    await beforeVerify?.call();
    return passphrase == exactPassphrase;
  }

  @override
  Future<void> clearKey({
    Future<void> Function(SecureStorageService)? checkWrite,
  }) async {
    clearCount++;
    passphrase = null;
    observedSalt = null;
  }
}

class _InitializedEncryptionService extends SyncEncryptionService {
  @override
  SyncEncryptionState build() => const SyncEncryptionState();

  @override
  bool get isInitialized => true;
}
