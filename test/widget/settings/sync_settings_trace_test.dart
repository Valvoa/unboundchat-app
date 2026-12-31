// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart' show User;
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    hide SettingsSyncResult;
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_provider_overrides.dart';

final _encryptionReadyProbeProvider = StateProvider<bool>((_) => false);

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUpAll(() => registerFallbackValue(Uint8List(0)));
  setUp(initTestPreferences);

  testWidgets(
    'sync settings trace logs the observed tuple only when it changes',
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

      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final container = ProviderContainer(
        overrides: [
          ...fixture.overrides,
          settingsSyncControllerProvider.overrideWithValue(controller),
          isSyncEncryptionReadyProvider.overrideWith(
            (ref) => ref.watch(_encryptionReadyProbeProvider),
          ),
          hasSyncSaltProvider.overrideWithValue(const AsyncData(false)),
          hasPendingSyncEncryptionIdentityProvider.overrideWithValue(
            const AsyncData(false),
          ),
          passphrasePromptShownProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
          conflictCountProvider.overrideWithValue(const AsyncData(0)),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: UncontrolledProviderScope(
            container: container,
            child: const SyncSettingsScreen(),
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      List<String> traceLines() => emittedLines
          .where((line) => line.contains('event=ui.sync_settings.trace'))
          .toList();

      expect(traceLines(), hasLength(1));

      tester.view.physicalSize = const Size(900, 700);
      addTearDown(tester.view.resetPhysicalSize);
      await tester.pump();
      expect(traceLines(), hasLength(1));

      container.read(_encryptionReadyProbeProvider.notifier).state = true;
      await tester.pump();
      expect(traceLines(), hasLength(2));
      expect(traceLines().last, contains('encryptionReady=true'));
    },
  );

  for (final (handoff, pending, notApplicable) in [
    (false, false, false),
    (true, false, false),
    (false, true, false),
    (true, false, true),
  ]) {
    testWidgets(
      'failed anonymous resume shows existing retry UI, handoff=$handoff pending=$pending declined=$notApplicable',
      (tester) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final controller = _MockSettingsSyncController();
        var attempts = 0;
        when(
          () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async {
          final attempt = attempts++;
          if (notApplicable && attempt == 0) return false;
          if (attempt < (handoff ? 2 : 1)) {
            throw StateError('fixture resume unavailable');
          }
          return false;
        });
        when(
          () => controller.loadAttachmentSyncSetting(),
        ).thenAnswer((_) async => false);
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.setupRequired);
        when(
          () => controller.hasPendingEncryptionIdentity(),
        ).thenAnswer((_) async => pending);
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
        when(() => controller.cancelLocalAccountReset()).thenReturn(null);
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        final container = ProviderContainer(
          overrides: [
            ...fixture.overrides,
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.setupRequired(),
            ),
            syncUserEmailProvider.overrideWithValue(
              'fixture@anon.unboundchat.app',
            ),
            hasSyncSaltProvider.overrideWithValue(const AsyncData(false)),
            hasPendingSyncEncryptionIdentityProvider.overrideWithValue(
              AsyncData(pending),
            ),
            pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(
              'fixture-user',
            ),
          ],
        );
        addTearDown(container.dispose);
        final identity = LocalDataIdentity.authenticated('fixture-user');
        if (handoff) {
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identity);
          await container
              .read(localDataSyncConfirmationProvider.notifier)
              .confirm(identity);
          container
              .read(pendingIdentityActionProvider.notifier)
              .record(
                PendingIdentityAction(
                  kind: PendingIdentityActionKind.enableSync,
                  requestedFromIdentity: const LocalDataIdentity.guest(),
                  requestedAt: DateTime.now(),
                  anonymousAccountEmail: 'fixture@anon.unboundchat.app',
                  anonymousAccountSetupOnly: true,
                ),
              );
        }
        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: createTestApp(
              overrides: const [],
              child: handoff
                  ? PendingIdentityActionResumer(
                      child: Builder(
                        builder: (context) {
                          final settled = (identity: identity, failed: false);
                          GuestChoiceScope.report(context, settled);
                          return const Scaffold(body: Text('ready'));
                        },
                      ),
                    )
                  : const SyncSettingsScreen(),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.text('Sync error'),
          pending ? findsNothing : findsOneWidget,
        );
        expect(find.byType(SyncPassphraseDialog), findsNothing);
        expect(
          lines,
          contains(
            allOf(
              contains('event=settings.pending_anonymous_setup.failed'),
              contains('errorCode=pending_identity_action_resume_failed'),
              contains('errorRuntimeType='),
            ),
          ),
        );
        if (handoff) {
          expect(
            lines,
            contains(
              allOf(
                contains('event=ui.guarded_action.failed'),
                contains('errorCode=pending_identity_action_resume_failed'),
                contains('errorRuntimeType='),
              ),
            ),
          );
        }
        await tester.tap(find.text('Retry'));
        await tester.pumpAndSettle();
        if (pending) {
          final dialog = tester.widget<SyncPassphraseDialog>(
            find.byType(SyncPassphraseDialog),
          );
          expect(dialog.isPendingIdentityRetry, isTrue);
          expect(attempts, 1);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
          return;
        }
        expect(attempts, handoff ? 3 : 2);
        expect(find.text('Sync error'), findsNothing);
      },
    );
  }

  for (final recovered in [true, false]) {
    testWidgets(
      'automatic prompt waits for a pending recovery, recovered=$recovered',
      (tester) async {
        const email = 'fixture@anon.unboundchat.app';
        final salt = Uint8List.fromList(List.filled(16, 5));
        final controller = _MockSettingsSyncController();
        final mirror = Completer<LegacyGuestSyncConfirmationResult>();
        late final ProviderContainer container;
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
        when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
        when(() => controller.cancelLocalAccountReset()).thenReturn(null);
        when(
          () => controller.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.current);
        when(
          () => controller.getFailedDecryptionAttempts(),
        ).thenAnswer((_) async => 0);
        when(() => controller.maxDecryptionAttempts).thenReturn(5);
        when(() => controller.getStoredSalt()).thenAnswer(
          (_) async =>
              recovered ? salt : Uint8List.fromList(List.filled(16, 7)),
        );
        when(() => controller.isLockedOut()).thenAnswer((_) async => false);
        when(
          () => controller.stageEncryptionCandidate(any(), any()),
        ).thenAnswer((_) async {});
        when(() => controller.verifyPassphrase()).thenAnswer((_) async => true);
        when(() => controller.persistVerifiedEncryptionKeys()).thenAnswer((
          _,
        ) async {
          container.read(_encryptionReadyProbeProvider.notifier).state = true;
        });
        when(
          () => controller.resetFailedDecryptionAttempts(),
        ).thenAnswer((_) async {});
        when(() => controller.setSyncEnabled(any())).thenAnswer((_) async {});
        when(() => controller.markReady()).thenReturn(null);
        when(
          () => controller.pullApiKeysAndInvalidate(),
        ).thenAnswer((_) async => true);
        when(
          () => controller.subscribeToRealtimeUpdates(),
        ).thenAnswer((_) async => true);

        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        container = ProviderContainer(
          overrides: [
            ...fixture.overrides,
            settingsSyncControllerProvider.overrideWithValue(controller),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => const LegacyGuestWorkspaceDetection(
                hasLegacyData: true,
                rowCount: 7,
                targetIsEmpty: false,
                choice: LegacyGuestWorkspaceChoice.automaticImportCompleted,
              ),
            ),
            legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
              () => mirror.future,
            ),
            syncUnlockControllerProvider.overrideWith(
              (ref) => SyncUnlockController(
                ref.watch(settingsSyncControllerProvider),
                startBackgroundSync: () {},
              ),
            ),
            currentUserProvider.overrideWithValue(
              const User(
                id: 'fixture-user',
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                email: email,
                createdAt: '2026-07-29T12:00:00Z',
              ),
            ),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWith(
              (ref) => ref.watch(_encryptionReadyProbeProvider),
            ),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.unlockRequired(
                SyncUnlockReason.keyMaterialAbsent,
              ),
            ),
            syncUserEmailProvider.overrideWithValue(email),
            hasSyncSaltProvider.overrideWithValue(const AsyncData(true)),
            hasPendingSyncEncryptionIdentityProvider.overrideWithValue(
              const AsyncData(false),
            ),
            passphrasePromptShownProvider.overrideWithBuild(
              (ref, notifier) => false,
            ),
            conflictCountProvider.overrideWithValue(const AsyncData(0)),
            pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(
              'fixture-user',
            ),
          ],
        );
        addTearDown(container.dispose);
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated('fixture-user'));
        final action = PendingIdentityAction(
          kind: PendingIdentityActionKind.enableSync,
          requestedFromIdentity: const LocalDataIdentity.guest(),
          requestedAt: DateTime.now(),
          anonymousAccountEmail: email,
          anonymousAccountSetupOnly: true,
          anonymousAccountRecovery: true,
        );
        container.read(pendingIdentityActionProvider.notifier)
          ..record(action)
          ..stageRecoveryCredentials(
            expected: action,
            password: 'recovered-password-fixture',
            salt: salt,
          );

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: createTestApp(
              overrides: const [],
              child: const PendingIdentityActionResumer(
                child: LegacyGuestWorkspaceOffer(
                  child: Scaffold(body: Text('shell')),
                ),
              ),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        unawaited(
          Navigator.of(tester.element(find.text('shell'))).push(
            MaterialPageRoute<void>(builder: (_) => const SyncSettingsScreen()),
          ),
        );
        Future<void> expectNoPromptFor(Duration duration) async {
          const frame = Duration(milliseconds: 50);
          for (var at = Duration.zero; at < duration; at += frame) {
            await tester.pump(frame);
            expect(
              find.byType(SyncPassphraseDialog),
              findsNothing,
              reason: '$at',
            );
          }
        }

        await expectNoPromptFor(const Duration(seconds: 2));
        final reservation = container.read(passphrasePromptReservationProvider);
        expect(find.byType(SyncSettingsScreen), findsOneWidget);
        expect(action.hasRecoveryCredentials, isTrue);
        expect(reservation.owner, isNotNull);

        await container
            .read(localDataSyncConfirmationProvider.notifier)
            .confirm(LocalDataIdentity.authenticated('fixture-user'));
        mirror.complete(
          const LegacyGuestSyncConfirmationResult(
            outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
            enqueuedCount: 7,
          ),
        );
        if (!recovered) {
          await tester.pumpAndSettle();
          // The screen waits 500 ms between its notice and its dialog.
          await tester.pump(const Duration(milliseconds: 500));
          await tester.pumpAndSettle();
          expect(find.byType(SyncPassphraseDialog), findsOneWidget);
          await tester.tap(find.text('Cancel'));
          await tester.pumpAndSettle();
        }
        await expectNoPromptFor(const Duration(seconds: 2));
        expect(container.read(_encryptionReadyProbeProvider), recovered);
        expect(reservation.owner, isNull);
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'owned reset automatically offers replacement setup, then can be reopened',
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
      when(
        () => controller.hasPendingEncryptionIdentity(),
      ).thenAnswer((_) async => false);
      when(
        () => controller.getCloudAccountState(),
      ).thenAnswer((_) async => SyncCloudAccountState.ownedResetPending);
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);
      when(
        () => controller.initializeAndStoreEncryptionIdentity(any()),
      ).thenAnswer((_) async => null);
      when(() => controller.clearAllSyncIds()).thenAnswer((_) async {});
      when(
        () => controller.enqueueAllForInitialSync(),
      ).thenAnswer((_) async {});
      when(
        () => controller.completeLocalAccountReset(),
      ).thenAnswer((_) async {});
      when(() => controller.pushApiKeys()).thenAnswer((_) async {});
      when(
        () => controller.sync(),
      ).thenAnswer((_) async => const SettingsSyncResult(success: true));

      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            settingsSyncControllerProvider.overrideWithValue(controller),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.unlockRequired(
                SyncUnlockReason.ownedResetPending,
              ),
            ),
            syncUserEmailProvider.overrideWithValue('account@example.test'),
            hasSyncSaltProvider.overrideWith((_) async => false),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
            passphrasePromptShownProvider.overrideWithBuild(
              (ref, notifier) => false,
            ),
          ],
          child: const SyncSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(SyncPassphraseDialog), findsOneWidget);
      expect(
        tester
            .widget<SyncPassphraseDialog>(find.byType(SyncPassphraseDialog))
            .isNewUser,
        isTrue,
      );
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Set Up Encryption'));
      await tester.pumpAndSettle();
      expect(find.byType(SyncPassphraseDialog), findsOneWidget);
      final fields = find.descendant(
        of: find.byType(SyncPassphraseDialog),
        matching: find.byType(TextField),
      );
      await tester.enterText(fields.at(0), 'Synthetic-Passphrase-42');
      await tester.enterText(fields.at(1), 'Synthetic-Passphrase-42');
      // The frame-bounded dialog scrolls long setup content above fixed actions.
      final acknowledgement = find.text(
        'I understand I must remember this passphrase',
      );
      await tester.ensureVisible(acknowledgement);
      await tester.pumpAndSettle();
      await tester.tap(acknowledgement);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Create & Continue'));
      await tester.pumpAndSettle();
      verifyInOrder([
        () => controller.initializeAndStoreEncryptionIdentity(
          'Synthetic-Passphrase-42',
        ),
        () => controller.clearAllSyncIds(),
        () => controller.enqueueAllForInitialSync(),
        () => controller.completeLocalAccountReset(),
        () => controller.pushApiKeys(),
        () => controller.sync(),
      ]);
    },
  );

  testWidgets('new-account setup can be cancelled without enabling sync', (
    tester,
  ) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);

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
    when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
    when(() => controller.cancelLocalAccountReset()).thenReturn(null);

    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides,
          settingsSyncControllerProvider.overrideWithValue(controller),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.setupRequired(),
          ),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          syncUserEmailProvider.overrideWithValue('account@example.test'),
          hasSyncSaltProvider.overrideWith((_) async => false),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => false,
          ),
          passphrasePromptShownProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
        ],
        child: const SyncSettingsScreen(),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Set Up Encryption'), findsOneWidget);
    await expectLater(
      find.byType(SyncSettingsScreen),
      matchesGoldenFile('goldens/f2c_sync_setup_light_mobile.png'),
    );
    await tester.tap(find.text('Set Up Encryption'));
    await tester.pumpAndSettle();

    expect(find.text('Create Passphrase'), findsOneWidget);
    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();

    expect(find.byType(SyncPassphraseDialog), findsNothing);
    verify(() => controller.cancelLocalAccountReset()).called(1);
    verifyNever(() => controller.initializeAndStoreEncryptionIdentity(any()));
    verifyNever(() => controller.setSyncEnabled(any()));
  });
}
