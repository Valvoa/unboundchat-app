// SPDX-License-Identifier: MIT
/// Paid-feature reminders in Settings hinge on one switch,
/// `AppConfig.kSubscriptionsEnabled` (surfaced to presentation as
/// [PaywallCopy.showPaidFeatureReminders]). Apple App Store builds
/// sell no subscription (guideline 3.1.1), so every subscription / Pro /
/// upgrade / trial / pricing reminder must be hidden there — and nothing may
/// be deleted, so flipping that one switch must bring every surface back.
///
/// Each surface is therefore pumped in three configurations:
///   * Apple build            -> no paywall copy at all;
///   * non-Apple build        -> the existing copy, unchanged;
///   * Apple + reminders on   -> the existing copy returns (the restore path).
library;

import 'package:unboundchat/services/sync/sync_unlock_state.dart';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/database/tables.dart'
    show SubscriptionPlanStatus;
import 'package:unboundchat/features/settings/data/providers/ai_transfer_review_provider.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/app_version_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/about_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/danger_zone_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/security_privacy_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_grace_period_banner.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_status_header.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/subscription/premium_features.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_providers.dart'
    hide SettingsSyncResult;

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

/// Words that must never reach a build that sells nothing. Matched on word
/// boundaries so "provider" / "process" are not false positives.
final _forbiddenCopy = RegExp(
  r'\b(subscription|subscriptions|subscribe|subscribed|pro|upgrade|upgraded|'
  r'upgrades|trial|pricing|price)\b',
  caseSensitive: false,
);

/// The two configurations in which the paid-feature copy must still render:
/// today's non-Apple builds, and a future Apple build where subscriptions are
/// switched back on without any code change.
const _remindersOnModes = <String, ({bool apple, bool? reminders})>{
  'non-Apple build': (apple: false, reminders: null),
  'Apple build with subscriptions switched back on': (
    apple: true,
    reminders: true,
  ),
};

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

void main() {
  setUp(initTestPreferences);
  tearDown(() {
    AppConfig.debugApplePureByokOverride = null;
    PaywallCopy.debugShowPaidFeatureRemindersOverride = null;
  });

  AppLocalizations l10n() => lookupAppLocalizations(const Locale('en'));

  void configure({required bool apple, bool? reminders}) {
    AppConfig.debugApplePureByokOverride = apple;
    PaywallCopy.debugShowPaidFeatureRemindersOverride = reminders;
  }

  void expectNoPaywallCopy(WidgetTester tester) {
    final offenders = <String>[];
    for (final text in tester.widgetList<Text>(find.byType(Text))) {
      final data = text.data;
      if (data != null && _forbiddenCopy.hasMatch(data)) offenders.add(data);
    }
    for (final semantics in tester.widgetList<Semantics>(
      find.byType(Semantics),
    )) {
      final label = semantics.properties.label;
      if (label != null && _forbiddenCopy.hasMatch(label)) offenders.add(label);
    }
    expect(
      offenders,
      isEmpty,
      reason: 'This build sells nothing; found paywall copy: $offenders',
    );
  }

  group('sync status header', () {
    Future<void> pumpHeader(
      WidgetTester tester,
      SyncStatusReason reason,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.ready(),
            ),
            syncStatusProvider.overrideWithValue(
              AsyncData(SyncStatus(state: SyncState.error, reason: reason)),
            ),
            isSyncInProgressProvider.overrideWithValue(false),
          ],
          child: const Scaffold(body: SyncControls()),
        ),
      );
      await tester.pump();
    }

    testWidgets('Apple: entitlement denial renders neutral copy', (
      tester,
    ) async {
      configure(apple: true);
      await pumpHeader(tester, SyncStatusReason.subscriptionRequired);

      expect(find.text(l10n().syncServerWriteDenied), findsOneWidget);
      expectNoPaywallCopy(tester);
    });

    testWidgets('Apple: server write denial renders neutral copy', (
      tester,
    ) async {
      configure(apple: true);
      await pumpHeader(tester, SyncStatusReason.serverWriteDenied);

      expect(find.text(l10n().syncServerWriteDenied), findsOneWidget);
      expectNoPaywallCopy(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: entitlement denial keeps subscription copy', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpHeader(tester, SyncStatusReason.subscriptionRequired);

        expect(find.text(l10n().syncSubscriptionRequired), findsOneWidget);
      });
    });

    test('reason localizer follows the paid-reminder switch', () {
      configure(apple: true);
      expect(
        localizedSyncReason(l10n(), SyncStatusReason.subscriptionRequired),
        l10n().syncServerWriteDenied,
      );

      configure(apple: false);
      expect(
        localizedSyncReason(l10n(), SyncStatusReason.subscriptionRequired),
        l10n().syncSubscriptionRequired,
      );

      configure(apple: true, reminders: true);
      expect(
        localizedSyncReason(l10n(), SyncStatusReason.subscriptionRequired),
        l10n().syncSubscriptionRequired,
      );
    });
  });

  group('sync grace period banner', () {
    Future<void> pumpBanner(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            effectiveProProvider.overrideWithValue(false),
            syncGracePeriodRemainingProvider.overrideWithValue(null),
            syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
            generalGracePeriodRemainingProvider.overrideWithValue(null),
          ],
          child: Scaffold(body: SyncGracePeriodBanner(onUpgrade: () {})),
        ),
      );
      await tester.pump();
    }

    testWidgets('Apple: banner is absent entirely', (tester) async {
      configure(apple: true);
      await pumpBanner(tester);

      expect(find.byType(Text), findsNothing);
      expectNoPaywallCopy(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: banner keeps its upgrade call to action', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpBanner(tester);

        expect(find.text(l10n().syncRequiresSubscription), findsOneWidget);
        expect(find.text(l10n().upgradeToProTitle), findsOneWidget);
      });
    });
  });

  group('danger zone', () {
    Future<void> openDeleteDialog(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            isSyncAuthenticatedProvider.overrideWithValue(true),
            syncAuthStateProvider.overrideWith(
              (_) => Stream.value(SyncAuthState.authenticated),
            ),
            subscriptionStatusProvider.overrideWithValue(
              AsyncData(
                SubscriptionStatus(
                  userId: 'payer',
                  isPro: true,
                  planId: 'pro_monthly',
                  status: SubscriptionPlanStatus.active,
                  expiresAt: DateTime.now().add(const Duration(days: 20)),
                  autoRenewEnabled: true,
                  verification: EntitlementVerification.reconciled,
                ),
              ),
            ),
          ],
          child: Scaffold(body: ListView(children: dangerZoneSectionTiles())),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Delete Account'));
      await tester.pumpAndSettle();
    }

    testWidgets('Apple: no billing warning and no paywall entry point', (
      tester,
    ) async {
      configure(apple: true);
      await openDeleteDialog(tester);

      expect(
        find.widgetWithText(TextButton, l10n().manageSubscription),
        findsNothing,
      );
      expectNoPaywallCopy(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: active payer still sees the billing warning', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await openDeleteDialog(tester);

        expect(
          find.textContaining(
            'Deleting your account does not cancel your store subscription',
          ),
          findsOneWidget,
        );
        expect(
          find.widgetWithText(TextButton, l10n().manageSubscription),
          findsOneWidget,
        );
      });
    });
  });

  group('security and privacy section', () {
    Future<void> pumpSection(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            aiTransferSavedScopesProvider.overrideWith((_) async => []),
            effectiveProProvider.overrideWithValue(false),
            featureUnlockedProvider(
              PremiumFeature.zeroDataRetention,
            ).overrideWithValue(false),
          ],
          child: Scaffold(
            body: ListView(children: securityPrivacySectionTiles()),
          ),
        ),
      );
      await tester.pump();
    }

    testWidgets('Apple: free privacy toggle shows no PRO pill', (tester) async {
      configure(apple: true);
      await pumpSection(tester);

      expect(find.text('PRO'), findsNothing);
      expectNoPaywallCopy(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: free privacy toggle shows no PRO pill', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpSection(tester);

        expect(find.text('PRO'), findsNothing);
      });
    });
  });

  group('about section', () {
    Future<void> pumpSection(WidgetTester tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            appVersionProvider.overrideWith((_) async => '1.5.136'),
            isDebugBuildProvider.overrideWithValue(true),
            debugProActiveProvider.overrideWith((_) async => true),
            debugProExpirationProvider.overrideWith(
              (_) async => DateTime.now().add(const Duration(days: 3)),
            ),
          ],
          child: Scaffold(body: ListView(children: aboutSectionTiles())),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('Apple: version row never mentions Pro', (tester) async {
      configure(apple: true);
      await pumpSection(tester);

      expect(find.textContaining('1.5.136'), findsOneWidget);
      expectNoPaywallCopy(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: debug build keeps the Pro suffix', (tester) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpSection(tester);

        expect(find.textContaining('Pro:'), findsOneWidget);
      });
    });
  });

  group('sync settings screen', () {
    _MockSettingsSyncController screenController() {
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
      return controller;
    }

    _MockSettingsSyncController deniedManualSyncController() {
      final controller = screenController();
      when(() => controller.sync(userRequested: true)).thenAnswer(
        (_) async => const SettingsSyncResult(
          success: false,
          reason: SyncStatusReason.subscriptionRequired,
          error: 'subscription_required',
        ),
      );
      return controller;
    }

    _MockSettingsSyncController deniedIdentityController() {
      final controller = screenController();
      when(() => controller.isSyncEnabled()).thenAnswer((_) async => false);
      when(() => controller.resumePendingEncryptionIdentity(any())).thenAnswer(
        (_) async => SettingsSyncController.syncRequiresSubscriptionErrorCode,
      );
      when(
        () => controller.hasPendingEncryptionIdentity(),
      ).thenAnswer((_) async => true);
      when(() => controller.cancelLocalAccountReset()).thenReturn(null);
      return controller;
    }

    Future<void> pumpScreen(
      WidgetTester tester,
      SettingsSyncController controller, {
      required bool isReady,
      required bool hasPendingIdentity,
    }) async {
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      await tester.pumpWidget(
        createTestApp(
          overrides: fixture.overrides,
          child: ProviderScope(
            overrides: [
              settingsSyncControllerProvider.overrideWithValue(controller),
              isSyncAuthenticatedProvider.overrideWithValue(true),
              isSyncEncryptionReadyProvider.overrideWithValue(true),
              isSyncReadyProvider.overrideWithValue(isReady),
              deviceSyncAdmissionProvider.overrideWith((_) async => true),
              syncUserEmailProvider.overrideWithValue('account@example.test'),
              hasSyncSaltProvider.overrideWith(
                (_) async => !hasPendingIdentity,
              ),
              hasPendingSyncEncryptionIdentityProvider.overrideWith(
                (_) async => hasPendingIdentity,
              ),
              syncUnlockStateProvider.overrideWithValue(
                const SyncUnlockState.ready(),
              ),
              syncStatusProvider.overrideWithValue(
                AsyncData(SyncStatus(state: SyncState.idle)),
              ),
              isSyncInProgressProvider.overrideWithValue(false),
              passphrasePromptShownProvider.overrideWithBuild(
                (ref, notifier) => true,
              ),
              conflictCountProvider.overrideWith((_) async => 0),
            ],
            child: const SyncSettingsScreen(),
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    Future<void> drain(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    }

    Future<void> tapSyncNow(WidgetTester tester) async {
      await tester.ensureVisible(find.text('Sync Now'));
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.tap(find.text('Sync Now'));
      await tester.pump();
    }

    Future<void> enterPassphraseForPendingIdentity(WidgetTester tester) async {
      await tester.tap(find.text('Retry').first);
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'secret passphrase');
      await tester.tap(find.text('Retry').last);
      await tester.pump();
    }

    testWidgets('Apple: manual sync denial warns with neutral copy', (
      tester,
    ) async {
      configure(apple: true);
      await pumpScreen(
        tester,
        deniedManualSyncController(),
        isReady: true,
        hasPendingIdentity: false,
      );
      await tapSyncNow(tester);

      expect(find.text(l10n().syncServerWriteDenied), findsWidgets);
      expectNoPaywallCopy(tester);
      await drain(tester);
    });

    testWidgets('Apple: encryption setup denial shows neutral copy', (
      tester,
    ) async {
      configure(apple: true);
      await pumpScreen(
        tester,
        deniedIdentityController(),
        isReady: false,
        hasPendingIdentity: true,
      );
      await enterPassphraseForPendingIdentity(tester);

      expect(find.text(l10n().syncServerWriteDenied), findsWidgets);
      expectNoPaywallCopy(tester);
      await drain(tester);
    });

    _remindersOnModes.forEach((name, mode) {
      testWidgets('$name: manual sync denial keeps subscription copy', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpScreen(
          tester,
          deniedManualSyncController(),
          isReady: true,
          hasPendingIdentity: false,
        );
        await tapSyncNow(tester);

        expect(find.text(l10n().syncSubscriptionRequired), findsWidgets);
        await drain(tester);
      });

      testWidgets('$name: encryption setup denial keeps subscription copy', (
        tester,
      ) async {
        configure(apple: mode.apple, reminders: mode.reminders);
        await pumpScreen(
          tester,
          deniedIdentityController(),
          isReady: false,
          hasPendingIdentity: true,
        );
        await enterPassphraseForPendingIdentity(tester);

        expect(find.text(l10n().syncRequiresSubscription), findsWidgets);
        await drain(tester);
      });
    });
  });
}
