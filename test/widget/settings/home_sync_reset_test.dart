// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/services/sync/sync_unlock_nudge_service.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import '../../helpers/mock_settings_sync_controller.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  for (final outcome in [
    'success',
    'failure',
    'timeout',
    'cancel',
    'denied',
    'key failure',
  ]) {
    testWidgets('home confirmed reset: $outcome', (tester) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final controller = MockSettingsSyncController();
      var wipes = 0;
      var keyKept = true;
      when(
        controller.tryRestoreEncryptionKeyAndPullApiKeys,
      ).thenAnswer((_) async => false);
      when(
        controller.resumePendingAnonymousEncryptionSetup,
      ).thenAnswer((_) async => false);
      when(controller.loadAttachmentSyncSetting).thenAnswer((_) async => false);
      when(controller.isSyncEnabled).thenAnswer((_) async => true);
      when(controller.cancelLocalAccountReset).thenReturn(null);
      when(controller.clearEncryptionKey).thenAnswer((_) async {
        if (outcome == 'key failure') throw StateError('synthetic key failure');
        keyKept = false;
      });
      when(
        () => controller.wipeAllRemoteData(forIdentityReset: true),
      ).thenAnswer((_) async {
        wipes++;
        if (outcome == 'timeout') {
          return Completer<SettingsWipeRemoteResult>().future;
        }
        if (outcome == 'failure') throw StateError('synthetic failure');
        return const SettingsWipeRemoteResult(
          success: true,
          conversationsDeleted: 1,
          messagesDeleted: 1,
          attachmentsDeleted: 0,
        );
      });
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      // Native database initialization must not depend on widget clock ticks.
      final before = (await tester.runAsync(() async {
        await fixture.db
            .into(fixture.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Local sentinel',
                syncId: const Value('old-sync-id'),
                localRevision: const Value(5),
              ),
            );
        return fixture.db.select(fixture.db.conversations).getSingle();
      }))!;
      late ProviderContainer container;
      // Denial may arrive after a user has already opened the recovery dialog.
      var decision = EntitlementDecision.granted;
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            // The confirmed reset itself, as it runs once wiping is offered.
            syncIdentityResetOfferedProvider.overrideWithValue(true),
            syncUnlockNudgeServiceProvider.overrideWithValue(
              SyncUnlockNudgeService(now: () => DateTime.utc(2026, 1, 1)),
            ),
            settingsSyncControllerProvider.overrideWithValue(controller),
            syncAccessDecisionProvider.overrideWith((_) => decision),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            syncEnabledProvider.overrideWith((_) async => true),
            syncUnlockEnablementProvider.overrideWith(
              (_) async => SyncUnlockEnablement.enabled,
            ),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            syncKeyRestoreOutcomeProvider.overrideWithValue(
              SyncKeyRestoreOutcome.materialAbsent,
            ),
            syncCloudAccountStateProvider.overrideWith(
              (_) async => SyncCloudAccountState.current,
            ),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
            hasSyncSaltProvider.overrideWith((_) async => true),
            passphrasePromptShownProvider.overrideWithBuild(
              (ref, notifier) => true,
            ),
          ],
          child: const Scaffold(body: SyncUnlockPromptHost(child: SizedBox())),
        ),
      );
      await tester.pumpAndSettle();
      container = ProviderScope.containerOf(
        tester.element(find.byType(SyncUnlockPromptHost)),
      );
      await tester.tap(find.text('Forgot passphrase?'));
      await tester.pumpAndSettle();
      if (outcome == 'denied') {
        decision = EntitlementDecision.denied;
        container.invalidate(syncAccessDecisionProvider);
        await tester.pump();
      }
      if (outcome == 'cancel') {
        await tester.tap(find.text('Cancel').last);
        await tester.pumpAndSettle();
        expect(wipes, 0);
      } else {
        await tester.tap(find.text('Wipe & Start Fresh'));
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
        expect(
          wipes,
          1,
          reason: 'Home confirmation must invoke the real reset',
        );
        if (outcome == 'timeout') {
          await tester.pump(InteractionBudgets.longOperation);
          await tester.pump();
        }
        if (outcome == 'success' || outcome == 'denied') {
          await tester.pump(const Duration(seconds: 1));
          await tester.pump();
          expect(keyKept, isFalse);
          expect(
            tester
                .widget<SyncPassphraseDialog>(find.byType(SyncPassphraseDialog))
                .isNewUser,
            isTrue,
          );
        } else {
          expect(keyKept, isTrue);
          expect(find.byType(SyncPassphraseDialog), findsNothing);
          expect(
            find.text(
              outcome == 'key failure'
                  ? 'Sync error'
                  : "Couldn't confirm the cloud wipe finished. Some of your cloud data may still be there — check your connection and try again.",
            ),
            findsOneWidget,
          );
          expect(
            lines.where(
              (line) => line.contains(
                outcome == 'key failure'
                    ? 'event=ui.guarded_action.failed'
                    : 'event=sync.remote_wipe.${outcome == 'timeout' ? 'timed_out' : 'failed'}',
              ),
            ),
            hasLength(1),
          );
          if (outcome != 'key failure') {
            verifyNever(controller.clearEncryptionKey);
          }
          if (outcome == 'timeout') {
            verify(controller.cancelLocalAccountReset).called(1);
          }
        }
      }
      final after = (await tester.runAsync(
        () => fixture.db.select(fixture.db.conversations).getSingle(),
      ))!;
      expect(after, before);
      expect(after.id, before.id);
      if (outcome == 'cancel') expect(keyKept, isTrue);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
      expect(tester.takeException(), isNull);
    });
  }

  for (final lockedOut in [false, true]) {
    testWidgets(
      'home ${lockedOut ? 'locked-out' : 'forgot'} prompt offers no wipe '
      'while wiping is paused',
      (tester) async {
        prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
        final controller = MockSettingsSyncController();
        when(
          () => controller.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        ).thenAnswer(
          (_) async => const SettingsWipeRemoteResult(
            success: true,
            conversationsDeleted: 0,
            messagesDeleted: 0,
            attachmentsDeleted: 0,
          ),
        );
        final fixture = createTestOverrides();
        addTearDown(fixture.db.close);
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              ...fixture.overrides,
              syncUnlockNudgeServiceProvider.overrideWithValue(
                SyncUnlockNudgeService(now: () => DateTime.utc(2026, 1, 1)),
              ),
              settingsSyncControllerProvider.overrideWithValue(controller),
              syncUnlockAttemptHandlerProvider.overrideWithValue(
                (_) async => const SyncUnlockAttemptResult(
                  status: SyncUnlockAttemptStatus.lockedOut,
                  remainingAttempts: 0,
                ),
              ),
              syncAccessDecisionProvider.overrideWith(
                (_) => EntitlementDecision.granted,
              ),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              syncEnabledProvider.overrideWith((_) async => true),
              syncUnlockEnablementProvider.overrideWith(
                (_) async => SyncUnlockEnablement.enabled,
              ),
              isSyncEncryptionReadyProvider.overrideWithValue(false),
              syncKeyRestoreOutcomeProvider.overrideWithValue(
                SyncKeyRestoreOutcome.materialAbsent,
              ),
              syncCloudAccountStateProvider.overrideWith(
                (_) async => SyncCloudAccountState.current,
              ),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => false,
              ),
              hasSyncSaltProvider.overrideWith((_) async => true),
              passphrasePromptShownProvider.overrideWithBuild(
                (ref, notifier) => true,
              ),
            ],
            child: const Scaffold(
              body: SyncUnlockPromptHost(child: SizedBox()),
            ),
          ),
        );
        await tester.pumpAndSettle();

        if (lockedOut) {
          await tester.enterText(find.byType(TextField).first, 'wrong');
          await tester.tap(find.text('Unlock'));
          await tester.pumpAndSettle();
          expect(find.text('Too Many Attempts'), findsOneWidget);
          expect(
            find.text(
              'Too many wrong passphrases were entered, so sync is locked '
              'for this account. Unlocking it means wiping the cloud and '
              'starting fresh, which can leave sync stuck right now, so it '
              'is paused while we fix it.',
            ),
            findsOneWidget,
          );
          expect(find.text('Wipe & Start Fresh'), findsNothing);
          await tester.tap(find.text('Close'));
          await tester.pumpAndSettle();
          expect(find.text('Too Many Attempts'), findsNothing);
        } else {
          await tester.tap(find.text('Forgot passphrase?'));
          await tester.pumpAndSettle();
          expect(find.text('Forgot Passphrase?'), findsOneWidget);
          expect(find.text('Wipe & Start Fresh'), findsNothing);
          await tester.tap(find.text('Back to passphrase'));
          await tester.pumpAndSettle();
          // Back on the passphrase entry; no route to a reset was opened.
          expect(find.text('Forgot Passphrase?'), findsNothing);
          expect(find.byType(SyncPassphraseDialog), findsOneWidget);
          expect(find.byType(SyncSettingsScreen), findsNothing);
        }

        verifyNever(
          () => controller.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        );
        verifyNever(controller.clearEncryptionKey);
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 1));
        expect(tester.takeException(), isNull);
      },
    );
  }
}
