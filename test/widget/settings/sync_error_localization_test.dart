// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:unboundchat/shared/widgets/app_feedback.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_conflicts_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/device_management_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_options_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_status_header.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_status_indicator.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    hide SettingsSyncResult;
import 'package:unboundchat/services/sync/sync_queue_manager.dart'
    show SyncQueueStats;
import 'package:unboundchat/services/sync/sync_types.dart'
    show SyncQuarantinedRow, SyncResult;

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/mock_services.dart' show MockSyncService;
import '../../helpers/open_rail_golden_harness.dart';
import '../../helpers/settings_account_authority.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _marker = 'RAW_SYNC_FAILURE_MARKER_7C2B';

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(initTestPreferences);

  group('status surfaces', () {
    testWidgets('indicator hides a status error detail', (tester) async {
      await _pumpIndicator(
        tester,
        AsyncData(SyncStatus(state: SyncState.error, errorMessage: _marker)),
      );

      _expectLocalizedFailure('Sync error');
    });

    testWidgets('indicator hides an AsyncValue stream error', (tester) async {
      await _pumpIndicator(
        tester,
        AsyncError<SyncStatus>(StateError(_marker), StackTrace.current),
      );

      _expectLocalizedFailure('Sync error');
    });

    testWidgets('header hides an AsyncValue provider error', (tester) async {
      await _pumpControls(
        tester,
        AsyncError<SyncStatus>(StateError(_marker), StackTrace.current),
      );

      _expectLocalizedFailure('Sync error');
    });

    testWidgets('header localizes an offline service message', (tester) async {
      await _pumpControls(
        tester,
        AsyncData(
          SyncStatus(
            state: SyncState.offline,
            message: _marker,
            pendingChanges: 0,
          ),
        ),
      );

      _expectLocalizedFailure('Offline');
    });

    for (final count in [1, 4]) {
      testWidgets('header pluralizes $count pending offline changes', (
        tester,
      ) async {
        await _pumpControls(
          tester,
          AsyncData(
            SyncStatus(
              state: SyncState.offline,
              message: _marker,
              pendingChanges: count,
            ),
          ),
        );

        final l10n = lookupAppLocalizations(const Locale('en'));
        expect(
          find.text('${l10n.syncOffline} · ${l10n.pendingChanges(count)}'),
          findsOneWidget,
        );
        expect(find.textContaining(_marker), findsNothing);
      });
    }

    testWidgets('header hides a generic status error detail', (tester) async {
      await _pumpControls(
        tester,
        AsyncData(SyncStatus(state: SyncState.error, errorMessage: _marker)),
      );

      _expectLocalizedFailure('Sync error');
    });
  });

  group('chatapp-3w4u: localized copy in a non-English locale', () {
    // The reported symptom: a Dart exception string rendered verbatim inside
    // the Russian Settings > Cloud sync card.
    const rawDartException = 'Bad state: Attachment uploads incomplete';
    const ru = Locale('ru');

    testWidgets('header status error shows Russian copy, not the exception', (
      tester,
    ) async {
      await _pumpControls(
        tester,
        AsyncData(
          SyncStatus(state: SyncState.error, errorMessage: rawDartException),
        ),
        locale: ru,
      );

      _expectRussianFailure(lookupAppLocalizations(ru).syncError);
    });

    testWidgets('header provider error shows Russian copy, not the exception', (
      tester,
    ) async {
      await _pumpControls(
        tester,
        AsyncError<SyncStatus>(
          StateError('Attachment uploads incomplete'),
          StackTrace.current,
        ),
        locale: ru,
      );

      _expectRussianFailure(lookupAppLocalizations(ru).syncError);
    });

    testWidgets('drawer status error shows Russian copy, not the exception', (
      tester,
    ) async {
      await _pumpIndicator(
        tester,
        AsyncData(
          SyncStatus(state: SyncState.error, errorMessage: rawDartException),
        ),
        locale: ru,
      );

      _expectRussianFailure(lookupAppLocalizations(ru).syncError);
    });

    testWidgets('drawer provider error shows Russian copy, not the exception', (
      tester,
    ) async {
      await _pumpIndicator(
        tester,
        AsyncError<SyncStatus>(
          StateError('Attachment uploads incomplete'),
          StackTrace.current,
        ),
        locale: ru,
      );

      _expectRussianFailure(lookupAppLocalizations(ru).syncError);
    });

    testWidgets('header loading row is localized, not hardcoded English', (
      tester,
    ) async {
      await _pumpControls(tester, const AsyncLoading<SyncStatus>(), locale: ru);

      final russian = lookupAppLocalizations(ru);
      expect(find.text(russian.checkingSyncStatus), findsOneWidget);
      expect(
        find.text(
          lookupAppLocalizations(const Locale('en')).checkingSyncStatus,
        ),
        findsNothing,
      );
    });

    test('every sync reason resolves to distinct translated copy', () {
      final russian = lookupAppLocalizations(ru);
      final english = lookupAppLocalizations(const Locale('en'));

      for (final reason in [...SyncStatusReason.values, null]) {
        final translated = localizedSyncReason(
          russian,
          reason,
          pendingChanges: 3,
        );
        expect(translated, isNotEmpty, reason: '${reason?.code}');
        // An English leak — a raw message, a hardcoded literal, or a key that
        // was never translated — would compare equal to the English bundle.
        expect(
          translated,
          isNot(localizedSyncReason(english, reason, pendingChanges: 3)),
          reason: '${reason?.code} is not translated',
        );
      }
    });
  });

  group('settings gestures', () {
    testWidgets('attachment delete result hides its raw error', (tester) async {
      final controller = _MockSettingsSyncController();
      when(
        controller.captureAccountOperationAuthority,
      ).thenReturn(TestAccountAuthority());
      when(() => controller.deleteAllRemoteAttachments()).thenAnswer(
        (_) async => const SettingsAttachmentDeleteResult(
          success: false,
          error: _marker,
          deletedCount: 0,
        ),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
            attachmentSyncEnabledProvider.overrideWithBuild(
              (ref, notifier) => true,
            ),
          ],
          child: Scaffold(
            body: DeviceManagementSection(
              userEmail: 'account@example.test',
              onSignOut: () {},
              showAttachmentToggle: true,
            ),
          ),
        ),
      );

      await tester.tap(find.text('Sync Attachments'));
      await tester.pump();
      await expectDialogScroll(tester);
      await tester.tap(find.widgetWithText(FilledButton, 'Delete'));
      await tester.pump();

      _expectLocalizedFailure(
        "Couldn't delete the synced attachments. Try again.",
      );
    });

    testWidgets('cloud wipe result hides its raw error', (tester) async {
      final controller = _MockSettingsSyncController();
      when(
        controller.captureAccountOperationAuthority,
      ).thenReturn(TestAccountAuthority());
      when(() => controller.wipeAllRemoteData()).thenAnswer(
        (_) async => const SettingsWipeRemoteResult(
          success: false,
          error: _marker,
          conversationsDeleted: 0,
          messagesDeleted: 0,
          attachmentsDeleted: 0,
        ),
      );

      await _pumpOptions(tester, controller);
      await tester.tap(find.text('Wipe Cloud Data'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Wipe & Sign Out All'));
      await tester.pump();

      _expectLocalizedFailure("Couldn't erase the cloud data. Try again.");
    });

    testWidgets('thrown cloud wipe reports an unknown outcome', (tester) async {
      final controller = _MockSettingsSyncController();
      when(
        controller.captureAccountOperationAuthority,
      ).thenReturn(TestAccountAuthority());
      when(() => controller.wipeAllRemoteData()).thenThrow(StateError(_marker));

      await _pumpOptions(tester, controller, disableAnimations: true);
      await tester.tap(find.text('Wipe Cloud Data'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Wipe & Sign Out All'));
      await tester.pump();

      _expectLocalizedFailure(
        "Couldn't confirm the cloud wipe finished. Some of your cloud data "
        'may still be there — check your connection and try again.',
      );
    });

    testWidgets('single conflict failure hides its exception', (tester) async {
      final controller = _MockSettingsSyncController();
      final conflict = _conflict();
      when(
        () => controller.getAllConflicts(),
      ).thenAnswer((_) async => [conflict]);
      when(
        () => controller.resolveConflict(
          conflict,
          SettingsConflictResolution.keepLocal,
        ),
      ).thenThrow(StateError(_marker));

      await _pumpConflicts(tester, controller);
      await tester.tap(find.text('Keep Local'));
      await tester.pump();

      _expectLocalizedFailure(
        "Couldn't resolve the settings conflicts. Try again.",
      );
    });

    testWidgets('resolve-all failure hides its exception', (tester) async {
      final controller = _MockSettingsSyncController();
      when(
        () => controller.getAllConflicts(),
      ).thenAnswer((_) async => [_conflict()]);
      when(
        () => controller.resolveAllConflicts(
          SettingsConflictResolution.keepLocal,
        ),
      ).thenThrow(StateError(_marker));

      await _pumpConflicts(tester, controller);
      tester
          .widget<PopupMenuButton<SettingsConflictResolution>>(
            find.byType(PopupMenuButton<SettingsConflictResolution>),
          )
          .onSelected!(SettingsConflictResolution.keepLocal);
      await tester.pumpAndSettle();
      await expectDialogScroll(tester, keyboard: 280);
      await tester.tap(find.text('Resolve'));
      await tester.pump();

      _expectLocalizedFailure(
        "Couldn't resolve the settings conflicts. Try again.",
      );
    });
  });

  group('sync settings screen', () {
    testWidgets(
      'manual offline bootstrap result shows the localized network reason',
      (tester) async {
        const locale = Locale('ru');
        final controller = _screenController();
        when(() => controller.sync(userRequested: true)).thenAnswer(
          (_) async => const SettingsSyncResult(
            success: false,
            reason: SyncStatusReason.networkErrorWillRetry,
          ),
        );
        await _pumpScreen(
          tester,
          controller,
          isEncryptionReady: true,
          isReady: true,
          hasSalt: true,
          hasPendingIdentity: false,
          locale: locale,
        );
        await _tapSyncNow(tester, locale: locale);
        await tester.pumpAndSettle();
        final l10n = lookupAppLocalizations(locale);
        expect(find.text(l10n.syncNetworkErrorWillRetry), findsOneWidget);
        expect(find.textContaining(l10n.unknownError), findsNothing);
        await _drain(tester);
      },
    );

    for (final recovery in ['success', 'unrelated', 'dispose']) {
      testWidgets('sync error notice closes on $recovery', (tester) async {
        const locale = Locale('ru');
        final l10n = lookupAppLocalizations(locale);
        final controller = _screenController();
        when(() => controller.sync(userRequested: true)).thenAnswer(
          (_) async => const SettingsSyncResult(
            success: false,
            reason: SyncStatusReason.serverWriteDenied,
          ),
        );
        final statuses = StreamController<SyncStatus>.broadcast();
        addTearDown(statuses.close);
        await _pumpScreen(
          tester,
          controller,
          isEncryptionReady: true,
          isReady: true,
          hasSalt: true,
          hasPendingIdentity: false,
          locale: locale,
          statuses: statuses.stream,
          openOnRoute: true,
        );
        statuses.add(
          SyncStatus(
            state: SyncState.idle,
            reason: SyncStatusReason.complete,
            lastSyncTime: DateTime.utc(2026),
          ),
        );
        await tester.pump();
        await tester.ensureVisible(find.text(l10n.syncNow));
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text(l10n.syncNow));
        await tester.pumpAndSettle();
        expect(find.byType(MaterialBanner), findsOneWidget);
        expect(find.text(l10n.syncServerWriteDenied), findsOneWidget);
        expect(find.textContaining(l10n.unknownError), findsNothing);
        final context = tester.element(find.byType(SyncSettingsScreen));
        if (recovery == 'dispose') {
          Navigator.of(context).pop();
        } else {
          if (recovery == 'unrelated') {
            AppFeedback.error(context, 'Unrelated error');
            await tester.pumpAndSettle();
          }
          // Re-emitting the old success must not clear the notice.
          statuses.add(
            SyncStatus(
              state: SyncState.idle,
              reason: SyncStatusReason.complete,
              lastSyncTime: DateTime.utc(2026),
            ),
          );
          await tester.pump();
          if (recovery == 'success') {
            expect(find.byType(MaterialBanner), findsOneWidget);
          }
          statuses.add(SyncStatus(state: SyncState.syncing));
          await tester.pump();
          statuses.add(
            SyncStatus(
              state: SyncState.idle,
              reason: SyncStatusReason.complete,
              lastSyncTime: DateTime.utc(2026, 1, 1, 0, 1),
            ),
          );
        }
        await tester.pumpAndSettle();
        if (recovery == 'unrelated') {
          expect(find.text('Unrelated error'), findsOneWidget);
          expect(find.byType(MaterialBanner), findsOneWidget);
        } else {
          expect(find.byType(MaterialBanner), findsNothing);
        }
        expect(tester.takeException(), isNull);
        await _drain(tester);
      });
    }

    for (final locale in [const Locale('en'), const Locale('ru')]) {
      testWidgets('manual degraded sync shows a dismissible quarantine banner '
          '(${locale.languageCode})', (tester) async {
        final l10n = lookupAppLocalizations(locale);
        final captureGolden = locale.languageCode == 'en';
        final controller = _screenController();
        when(() => controller.sync(userRequested: true)).thenAnswer(
          (_) async => SettingsSyncResult.fromService(
            SyncResult.partial(
              quarantined: const [
                SyncQuarantinedRow(
                  entityType: 'settings',
                  syncRef: 'fixture',
                  step: 'settings_retry',
                  summary: 'sync',
                ),
              ],
            ),
          ),
        );
        final statuses = StreamController<SyncStatus>.broadcast();
        addTearDown(statuses.close);
        await _pumpScreen(
          tester,
          controller,
          isEncryptionReady: true,
          isReady: true,
          hasSalt: true,
          hasPendingIdentity: false,
          locale: locale,
          statuses: statuses.stream,
          openOnRoute: true,
          accountEmail: null,
          captureGolden: captureGolden,
          overrides: [
            syncEnabledProvider.overrideWithValue(const AsyncData(true)),
            syncQueueStatsProvider.overrideWithValue(
              AsyncData(
                SyncQueueStats(
                  pendingCount: 0,
                  failedCount: 0,
                  totalCount: 0,
                  countByEntityType: const {},
                  countByOperation: const {},
                ),
              ),
            ),
          ],
        );
        const reason = SyncStatusReason.quarantinedItems;
        statuses.add(
          SyncStatus(
            state: SyncState.error,
            reason: reason,
            errorMessage: reason.code,
          ),
        );
        await tester.pump();
        final banner = find.byType(MaterialBanner);
        final message = find.descendant(
          of: banner,
          matching: find.text(l10n.syncQuarantinedItems),
        );
        final dismiss = find.descendant(
          of: banner,
          matching: find.widgetWithText(TextButton, l10n.dismiss),
        );
        final previousDisableShadows = debugDisableShadows;
        try {
          // The banner shadow otherwise paints as a solid rectangle.
          if (captureGolden) debugDisableShadows = false;
          await _tapSyncNow(tester, locale: locale);
          await tester.pumpAndSettle();
          expect(
            message.evaluate().length,
            1,
            reason: l10n.syncQuarantinedItems,
          );
          expect(dismiss.evaluate().length, 1, reason: l10n.dismiss);
          expect(find.text(l10n.syncComplete).evaluate().isEmpty, isTrue);
          if (captureGolden) {
            tester
                .state<ScrollableState>(find.byType(Scrollable))
                .position
                .jumpTo(0);
            await tester.pumpAndSettle();
            await expectLater(
              find.byType(SyncSettingsScreen),
              matchesGoldenFile('goldens/sync_now_degraded_phone_light_en.png'),
            );
          }
        } finally {
          debugDisableShadows = previousDisableShadows;
        }

        await tester.tap(dismiss);
        await tester.pumpAndSettle();
        expect(banner.evaluate().isEmpty, isTrue);
        await _drain(tester);
      });
    }

    testWidgets('manual sync result hides its raw error', (tester) async {
      final controller = _screenController();
      when(() => controller.sync(userRequested: true)).thenAnswer(
        (_) async => const SettingsSyncResult(success: false, error: _marker),
      );

      await _pumpReadyScreen(tester, controller);
      await _tapSyncNow(tester);

      _expectLocalizedFailure('Sync error');
      await _drain(tester);
    });

    testWidgets('manual pending sync renders retry count, not completion', (
      tester,
    ) async {
      const count = 4;
      final controller = _screenController();
      when(() => controller.sync(userRequested: true)).thenAnswer(
        (_) async => const SettingsSyncResult(
          success: false,
          reason: SyncStatusReason.pendingRetry,
          error: 'pending_retry',
          remainingPendingCount: count,
        ),
      );

      await _pumpReadyScreen(tester, controller);
      await _tapSyncNow(tester);

      final l10n = lookupAppLocalizations(const Locale('en'));
      expect(find.text(l10n.syncPendingRetry(count)), findsOneWidget);
      expect(find.text(l10n.syncComplete), findsNothing);
      await _drain(tester);
    });

    testWidgets('manual sync exception is localized', (tester) async {
      final controller = _screenController();
      when(
        () => controller.sync(userRequested: true),
      ).thenThrow(StateError(_marker));

      await _pumpReadyScreen(tester, controller);
      await _tapSyncNow(tester);

      _expectLocalizedFailure('Sync error');
      await _drain(tester);
    });

    testWidgets('forgot-passphrase wipe result hides its raw error', (
      tester,
    ) async {
      final controller = _screenController();
      when(
        () => controller.wipeAllRemoteData(forIdentityReset: true),
      ).thenAnswer(
        (_) async => const SettingsWipeRemoteResult(
          success: false,
          error: _marker,
          conversationsDeleted: 0,
          messagesDeleted: 0,
          attachmentsDeleted: 0,
        ),
      );

      await _pumpReadyScreen(tester, controller);
      await tester.ensureVisible(find.text('Change Passphrase'));
      await tester.tap(find.text('Change Passphrase'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilledButton, 'Change Passphrase'));
      await tester.pump();

      _expectLocalizedFailure("Couldn't erase the cloud data. Try again.");
      await _drain(tester);
    });

    for (final refusal in SettingsWipeRefusal.values) {
      testWidgets('forgot-passphrase wipe refused as ${refusal.name} keeps the '
          'local identity and says why', (tester) async {
        final controller = _screenController();
        when(
          () => controller.wipeAllRemoteData(forIdentityReset: true),
        ).thenAnswer(
          (_) async => SettingsWipeRemoteResult.refused(
            refusal,
            errorCode: 'refused_marker',
          ),
        );
        when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});

        await _pumpReadyScreen(tester, controller);
        await tester.ensureVisible(find.text('Change Passphrase'));
        await tester.tap(find.text('Change Passphrase'));
        await tester.pump();
        await tester.tap(
          find.widgetWithText(FilledButton, 'Change Passphrase'),
        );
        await tester.pump();

        final l10n = lookupAppLocalizations(const Locale('en'));
        _expectLocalizedFailure(switch (refusal) {
          SettingsWipeRefusal.notEntitled => localizedSyncReason(
            l10n,
            SyncStatusReason.subscriptionRequired,
          ),
          SettingsWipeRefusal.entitlementCheckFailed =>
            l10n.syncAccountCheckFailed,
          SettingsWipeRefusal.identityResetPaused =>
            l10n.syncWipeCloudPausedTitle,
        });
        expect(find.text(l10n.cloudDataWiped), findsNothing);
        verifyNever(() => controller.clearEncryptionKey());
        await _drain(tester);
      });
    }

    testWidgets('pending identity result hides its raw error', (tester) async {
      final controller = _screenController();
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
      when(
        () => controller.resumePendingEncryptionIdentity(any()),
      ).thenAnswer((_) async => _marker);
      when(
        () => controller.hasPendingEncryptionIdentity(),
      ).thenAnswer((_) async => true);
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);

      await _pumpPendingIdentityScreen(tester, controller);
      await tester.tap(find.text('Retry').first);
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'secret passphrase');
      await tester.tap(find.text('Retry').last);
      await tester.pump();

      _expectLocalizedFailure('Sync error');
      await _drain(tester);
    });

    testWidgets('pending identity entitlement denial uses subscription copy', (
      tester,
    ) async {
      final controller = _screenController();
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
      when(() => controller.resumePendingEncryptionIdentity(any())).thenAnswer(
        (_) async => SettingsSyncController.syncRequiresSubscriptionErrorCode,
      );
      when(
        () => controller.hasPendingEncryptionIdentity(),
      ).thenAnswer((_) async => true);
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);

      await _pumpPendingIdentityScreen(tester, controller);
      await tester.tap(find.text('Retry').first);
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'secret passphrase');
      await tester.tap(find.text('Retry').last);
      await tester.pump();

      final l10n = lookupAppLocalizations(const Locale('en'));
      _expectLocalizedFailure(l10n.syncRequiresSubscription);
      await _drain(tester);
    });

    testWidgets('pending identity exception is localized', (tester) async {
      final controller = _screenController();
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
      when(
        () => controller.resumePendingEncryptionIdentity(any()),
      ).thenThrow(StateError(_marker));
      when(() => controller.clearEncryptionKey()).thenAnswer((_) async {});
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);
      when(() => controller.setSyncEnabled(false)).thenAnswer((_) async {});

      await _pumpPendingIdentityScreen(tester, controller);
      await tester.tap(find.text('Retry').first);
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'secret passphrase');
      await tester.tap(find.text('Retry').last);
      await tester.pump();

      _expectLocalizedFailure('Sync error');
      await _drain(tester);
    });

    testWidgets('missing salt hides the auth service error', (tester) async {
      final controller = _screenController();
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => true);
      when(() => controller.isLockedOut()).thenAnswer((_) async => false);
      when(
        () => controller.getFailedDecryptionAttempts(),
      ).thenAnswer((_) async => 0);
      when(() => controller.maxDecryptionAttempts).thenReturn(10);
      when(() => controller.getStoredSalt()).thenAnswer((_) async => null);
      when(() => controller.lastAuthError).thenReturn(_marker);
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);

      await _pumpConfiguredButLockedScreen(tester, controller);
      await tester.tap(find.text('Enter Passphrase').first);
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'secret passphrase');
      await tester.tap(find.text('Unlock'));
      await tester.pump();

      _expectLocalizedFailure('Sync error');
      await _drain(tester);
    });
  });
}

void _expectRussianFailure(String message) {
  expect(find.text(message), findsWidgets);
  expect(find.textContaining('Bad state'), findsNothing);
  expect(find.textContaining('Attachment uploads incomplete'), findsNothing);
}

void _expectLocalizedFailure(String message) {
  expect(find.text(message), findsWidgets);
  expect(find.textContaining(_marker), findsNothing);
}

Future<void> _pumpIndicator(
  WidgetTester tester,
  AsyncValue<SyncStatus> status, {
  Locale locale = const Locale('en'),
}) async {
  await tester.pumpWidget(
    createTestApp(
      locale: locale,
      overrides: [
        isSyncReadyProvider.overrideWithValue(true),
        syncUnlockStateProvider.overrideWithValue(
          const SyncUnlockState.ready(),
        ),
        syncStatusProvider.overrideWithValue(status),
        pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
        syncGracePeriodRemainingProvider.overrideWithValue(null),
        syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
        isSyncInProgressProvider.overrideWithValue(false),
      ],
      child: const Scaffold(body: SyncStatusIndicator()),
    ),
  );
  await tester.pump();
}

Future<void> _pumpControls(
  WidgetTester tester,
  AsyncValue<SyncStatus> status, {
  Locale locale = const Locale('en'),
}) async {
  await tester.pumpWidget(
    createTestApp(
      locale: locale,
      overrides: [
        syncUnlockStateProvider.overrideWithValue(
          const SyncUnlockState.ready(),
        ),
        syncStatusProvider.overrideWithValue(status),
        isSyncInProgressProvider.overrideWithValue(false),
      ],
      child: const Scaffold(body: SyncControls()),
    ),
  );
  await tester.pump();
}

Future<void> _pumpOptions(
  WidgetTester tester,
  SettingsSyncController controller, {
  bool disableAnimations = false,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        // These cases cover the wipe's own failure copy.
        syncIdentityResetOfferedProvider.overrideWithValue(true),
        settingsSyncControllerProvider.overrideWithValue(controller),
        conflictCountProvider.overrideWith((_) async => 0),
      ],
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(disableAnimations: disableAnimations),
          child: Scaffold(
            body: SyncOptionsSection(
              onConflictsTap: () {},
              onSyncingChanged: (_) {},
              onWipeCleanup: () {},
            ),
          ),
        ),
      ),
    ),
  );
  await tester.pump();
}

Future<void> _pumpConflicts(
  WidgetTester tester,
  SettingsSyncController controller,
) async {
  tester.view.physicalSize = const Size(1200, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  await tester.pumpWidget(
    createTestApp(
      overrides: [settingsSyncControllerProvider.overrideWithValue(controller)],
      child: const SyncConflictsScreen(),
    ),
  );
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 300));
}

SettingsSyncConflict _conflict() {
  return SettingsSyncConflict(
    id: 1,
    entityType: 'conversation',
    localId: 7,
    localTitle: 'Local title',
    remoteTitle: 'Remote title',
    localUpdatedAt: DateTime(2026),
    remoteUpdatedAt: DateTime(2026),
    hasConflictCopy: false,
  );
}

_MockSettingsSyncController _screenController() {
  final controller = _MockSettingsSyncController();
  when(
    controller.captureAccountOperationAuthority,
  ).thenReturn(TestAccountAuthority());
  when(
    () => controller.tryRestoreEncryptionKeyAndPullApiKeys(),
  ).thenAnswer((_) async => false);
  when(
    () => controller.resumePendingAnonymousEncryptionSetup(),
  ).thenAnswer((_) async => false);
  when(
    () => controller.loadAttachmentSyncSetting(),
  ).thenAnswer((_) async => false);
  when(controller.beginInitialSyncReconciliation).thenAnswer(
    (_) async => SettingsSyncReconciliation(MockSyncService(), () {}),
  );
  return controller;
}

Future<void> _pumpReadyScreen(
  WidgetTester tester,
  SettingsSyncController controller,
) {
  return _pumpScreen(
    tester,
    controller,
    isEncryptionReady: true,
    isReady: true,
    hasSalt: true,
    hasPendingIdentity: false,
  );
}

Future<void> _pumpPendingIdentityScreen(
  WidgetTester tester,
  SettingsSyncController controller,
) {
  return _pumpScreen(
    tester,
    controller,
    isEncryptionReady: true,
    isReady: false,
    hasSalt: false,
    hasPendingIdentity: true,
  );
}

Future<void> _pumpConfiguredButLockedScreen(
  WidgetTester tester,
  SettingsSyncController controller,
) {
  return _pumpScreen(
    tester,
    controller,
    isEncryptionReady: false,
    isReady: false,
    hasSalt: true,
    hasPendingIdentity: false,
  );
}

Future<void> _pumpScreen(
  WidgetTester tester,
  SettingsSyncController controller, {
  required bool isEncryptionReady,
  required bool isReady,
  required bool hasSalt,
  required bool hasPendingIdentity,
  Locale locale = const Locale('en'),
  Stream<SyncStatus>? statuses,
  bool openOnRoute = false,
  String? accountEmail = 'account@example.test',
  bool captureGolden = false,
  List<Override> overrides = const [],
}) async {
  final fixture = createTestOverrides();
  addTearDown(fixture.db.close);
  final screen = ProviderScope(
    overrides: [
      // These cases cover the wipe's own failure copy.
      syncIdentityResetOfferedProvider.overrideWithValue(true),
      settingsSyncControllerProvider.overrideWithValue(controller),
      isSyncAuthenticatedProvider.overrideWithValue(true),
      isSyncEncryptionReadyProvider.overrideWithValue(isEncryptionReady),
      isSyncReadyProvider.overrideWithValue(isReady),
      deviceSyncAdmissionProvider.overrideWith((_) async => true),
      syncUserEmailProvider.overrideWithValue(accountEmail),
      hasSyncSaltProvider.overrideWith((_) async => hasSalt),
      hasPendingSyncEncryptionIdentityProvider.overrideWith(
        (_) async => hasPendingIdentity,
      ),
      syncUnlockStateProvider.overrideWithValue(const SyncUnlockState.ready()),
      if (statuses == null)
        syncStatusProvider.overrideWithValue(
          AsyncData(SyncStatus(state: SyncState.idle)),
        )
      else
        syncStatusProvider.overrideWith((_) => statuses),
      isSyncInProgressProvider.overrideWithValue(false),
      passphrasePromptShownProvider.overrideWithBuild((ref, notifier) => true),
      conflictCountProvider.overrideWith((_) async => 0),
      ...overrides,
    ],
    child: openOnRoute
        ? Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => UncontrolledProviderScope(
                      container: ProviderScope.containerOf(context),
                      child: const SyncSettingsScreen(),
                    ),
                  ),
                ),
                child: const Text('Open sync'),
              ),
            ),
          )
        : const SyncSettingsScreen(),
  );
  if (captureGolden) {
    await pumpOpenRailGolden(
      tester,
      home: screen,
      overrides: fixture.overrides,
      brightness: Brightness.light,
      locale: locale,
    );
  } else {
    await tester.pumpWidget(
      createTestApp(
        child: screen,
        overrides: fixture.overrides,
        locale: locale,
      ),
    );
  }
  if (openOnRoute) {
    await tester.tap(find.text('Open sync'));
    await tester.pump(const Duration(milliseconds: 400));
  }
  for (var i = 0; i < 5; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _tapSyncNow(
  WidgetTester tester, {
  Locale locale = const Locale('en'),
}) async {
  final label = lookupAppLocalizations(locale).syncNow;
  await tester.ensureVisible(find.text(label));
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
  await tester.tap(find.text(label));
  await tester.pump();
}

Future<void> _drain(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump(const Duration(milliseconds: 1));
}
