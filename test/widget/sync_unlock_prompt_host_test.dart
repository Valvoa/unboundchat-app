// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/sync_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/widgets/sync_locked_banner.dart';

import '../helpers/design_golden_harness.dart';
import '../helpers/test_app.dart';
import '../helpers/test_provider_overrides.dart';

final _encryptionReadySourceProvider = StateProvider<bool>((_) => false);

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

void main() {
  setUpAll(loadDesignGoldenFonts);

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  Widget buildSubject({
    Future<SyncUnlockAttemptResult> Function(String)? attemptUnlock,
    SyncUnlockNudgeService? nudgeService,
    SyncCloudAccountState cloudAccount = SyncCloudAccountState.current,
    SyncUnlockEnablement enablement = SyncUnlockEnablement.enabled,
    bool syncEnabled = true,
    bool pendingIdentity = false,
    bool hostEnabled = true,
    void Function(BuildContext context, WidgetRef ref)? onBuilt,
  }) {
    return createTestApp(
      overrides: [
        syncAccessDecisionProvider.overrideWithValue(
          EntitlementDecision.granted,
        ),
        isSyncAuthenticatedProvider.overrideWithValue(true),
        syncEnabledProvider.overrideWith((_) async => syncEnabled),
        syncUnlockEnablementProvider.overrideWith((_) async => enablement),
        isSyncEncryptionReadyProvider.overrideWith(
          (ref) => ref.watch(_encryptionReadySourceProvider),
        ),
        syncKeyRestoreOutcomeProvider.overrideWithValue(
          SyncKeyRestoreOutcome.materialAbsent,
        ),
        syncCloudAccountStateProvider.overrideWith((_) async => cloudAccount),
        hasPendingSyncEncryptionIdentityProvider.overrideWith(
          (_) async => pendingIdentity,
        ),
        if (attemptUnlock != null)
          syncUnlockAttemptHandlerProvider.overrideWithValue(attemptUnlock),
        if (nudgeService != null)
          syncUnlockNudgeServiceProvider.overrideWithValue(nudgeService),
      ],
      child: Consumer(
        builder: (context, ref, _) {
          onBuilt?.call(context, ref);
          return Scaffold(
            body: SyncUnlockPromptHost(
              enabled: hostEnabled,
              child: SyncLockedBanner(onAction: () {}),
            ),
          );
        },
      ),
    );
  }

  testWidgets(
    'owned reset shows recovery prompt and persistent accessible banner',
    (tester) async {
      final semantics = tester.ensureSemantics();
      await tester.pumpWidget(
        buildSubject(cloudAccount: SyncCloudAccountState.ownedResetPending),
      );
      await tester.pumpAndSettle();
      const description =
          'Set up sync encryption again to resume syncing. Your local data is safe on this device.';
      expect(find.text(description), findsWidgets);
      expect(find.byType(SyncPassphraseDialog), findsNothing);
      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('sync-locked-banner')), findsOneWidget);
      expect(
        find.bySemanticsLabel(RegExp('Set up sync encryption again')),
        findsWidgets,
      );
      await tester.pump(const Duration(seconds: 1));
      expect(find.byType(AlertDialog), findsNothing);
      semantics.dispose();
    },
  );

  testWidgets('unlock-required state shows the root prompt', (tester) async {
    await tester.pumpWidget(buildSubject());
    await tester.pumpAndSettle();

    expect(find.text('Enter Passphrase'), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(SyncPassphraseDialog),
        matching: find.text('Unlock'),
      ),
      findsOneWidget,
    );
  });

  testWidgets(
    'skipping keeps the persistent indicator without reopening the prompt',
    (tester) async {
      await tester.pumpWidget(buildSubject());
      await tester.pumpAndSettle();

      await tester.tap(find.text('Cancel'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 1));

      expect(find.byKey(const ValueKey('sync-locked-banner')), findsOneWidget);
      expect(find.text('Enter Passphrase'), findsNothing);
    },
  );

  testWidgets('successful unlock clears the indicator and proceeds', (
    tester,
  ) async {
    late ProviderContainer container;
    var attempts = 0;
    await tester.pumpWidget(
      buildSubject(
        attemptUnlock: (passphrase) async {
          attempts++;
          expect(passphrase, 'correct horse battery staple');
          container.read(_encryptionReadySourceProvider.notifier).state = true;
          return const SyncUnlockAttemptResult(
            status: SyncUnlockAttemptStatus.unlocked,
          );
        },
      ),
    );
    await tester.pumpAndSettle();
    container = ProviderScope.containerOf(
      tester.element(find.byType(SyncUnlockPromptHost)),
    );

    await tester.enterText(
      find.byType(TextField),
      'correct horse battery staple',
    );
    await tester.tap(
      find.descendant(
        of: find.byType(SyncPassphraseDialog),
        matching: find.text('Unlock'),
      ),
    );
    await tester.pumpAndSettle();

    expect(attempts, 1);
    expect(find.byKey(const ValueKey('sync-locked-banner')), findsNothing);
    expect(find.text('Enter Passphrase'), findsNothing);
  });

  testWidgets('attempt-result recovery keeps the prompt claim', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    late BuildContext promptContext;
    late WidgetRef promptRef;
    await tester.pumpWidget(
      buildSubject(
        attemptUnlock: (_) async => const SyncUnlockAttemptResult(
          status: SyncUnlockAttemptStatus.encryptionNotConfigured,
        ),
        onBuilt: (context, ref) {
          promptContext = context;
          promptRef = ref;
        },
      ),
    );
    await tester.pumpAndSettle();

    await tester.enterText(
      find.byType(TextField),
      'correct horse battery staple',
    );
    await tester.tap(
      find.descendant(
        of: find.byType(SyncPassphraseDialog),
        matching: find.text('Unlock'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Encryption not set up'), findsOneWidget);
    expect(
      promptRef.read(syncUnlockPromptCoordinatorProvider).promptOpen,
      isTrue,
    );

    final duplicate = showSyncUnlockPrompt(
      context: promptContext,
      ref: promptRef,
    );
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(await duplicate, SyncUnlockPromptResult.alreadyOpen);
    expect(tester.takeException(), isNull);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('cadence waits while the locked indicator remains visible', (
    tester,
  ) async {
    var now = DateTime.utc(2026, 8, 5);
    final nudgeService = SyncUnlockNudgeService(now: () => now);
    await tester.pumpWidget(buildSubject(nudgeService: nudgeService));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SyncUnlockPromptHost)),
    );

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    for (
      var launch = 1;
      launch < SyncUnlockNudgeService.repromptLaunchInterval;
      launch++
    ) {
      await nudgeService.recordAppOpen();
      container.read(syncUnlockNudgeEpochProvider.notifier).bump();
      await tester.pump();
      expect(find.text('Enter Passphrase'), findsNothing);
      expect(find.byKey(const ValueKey('sync-locked-banner')), findsOneWidget);
    }

    now = now.add(SyncUnlockNudgeService.minimumPromptInterval);
    await nudgeService.recordAppOpen();
    container.read(syncUnlockNudgeEpochProvider.notifier).bump();
    await tester.pumpAndSettle();

    expect(find.text('Enter Passphrase'), findsOneWidget);
    expect(find.byKey(const ValueKey('sync-locked-banner')), findsOneWidget);
  });

  testWidgets(
    'authoritative new account neither prompts nor shows a locked banner',
    (tester) async {
      late BuildContext promptContext;
      late WidgetRef promptRef;
      final nudgeService = SyncUnlockNudgeService();
      await tester.pumpWidget(
        buildSubject(
          nudgeService: nudgeService,
          cloudAccount: SyncCloudAccountState.setupRequired,
          enablement: SyncUnlockEnablement.unset,
          syncEnabled: false,
          onBuilt: (context, ref) {
            promptContext = context;
            promptRef = ref;
          },
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Enter Passphrase'), findsNothing);
      expect(find.byKey(const ValueKey('sync-locked-banner')), findsNothing);

      final result = await showSyncUnlockPrompt(
        context: promptContext,
        ref: promptRef,
      );
      expect(result, SyncUnlockPromptResult.notRequired);
      expect(find.byType(SyncPassphraseDialog), findsNothing);
      expect(await nudgeService.shouldShowPrompt(), isTrue);
    },
  );

  testWidgets('coordinator suppression keeps existing-account prompt closed', (
    tester,
  ) async {
    await tester.pumpWidget(buildSubject(hostEnabled: false));
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SyncUnlockPromptHost)),
    );
    container.read(syncUnlockPromptCoordinatorProvider.notifier).suppress();

    await tester.pumpWidget(buildSubject());
    await tester.pump(const Duration(seconds: 1));

    expect(find.byKey(const ValueKey('sync-locked-banner')), findsOneWidget);
    expect(find.text('Enter Passphrase'), findsNothing);

    container
        .read(syncUnlockPromptCoordinatorProvider.notifier)
        .releaseSuppression();
    await tester.pumpAndSettle();
    expect(find.text('Enter Passphrase'), findsOneWidget);
  });

  testWidgets('pending identity routes through settings recovery and retry', (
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
    late BuildContext promptContext;
    late WidgetRef promptRef;
    var oldUnlockAttempts = 0;
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides,
          settingsSyncControllerProvider.overrideWithValue(controller),
          syncAccessDecisionProvider.overrideWithValue(
            EntitlementDecision.granted,
          ),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          syncEnabledProvider.overrideWith((_) async => false),
          syncUnlockEnablementProvider.overrideWith(
            (_) async => SyncUnlockEnablement.unset,
          ),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          syncKeyRestoreOutcomeProvider.overrideWithValue(
            SyncKeyRestoreOutcome.materialAbsent,
          ),
          syncCloudAccountStateProvider.overrideWith(
            (_) async => SyncCloudAccountState.setupRequired,
          ),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => true,
          ),
          hasSyncSaltProvider.overrideWith((_) async => false),
          syncUserEmailProvider.overrideWithValue('account@example.test'),
          passphrasePromptShownProvider.overrideWithBuild(
            (ref, notifier) => true,
          ),
          syncUnlockAttemptHandlerProvider.overrideWithValue((_) async {
            oldUnlockAttempts++;
            return const SyncUnlockAttemptResult(
              status: SyncUnlockAttemptStatus.wrongPassphrase,
            );
          }),
        ],
        child: Consumer(
          builder: (context, ref, _) {
            promptContext = context;
            promptRef = ref;
            return Scaffold(
              body: SyncUnlockPromptHost(
                child: SyncLockedBanner(onAction: () {}),
              ),
            );
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(SyncUnlockPromptHost)),
    );

    expect(find.byType(AlertDialog), findsOneWidget);
    expect(find.text('Encryption not set up'), findsOneWidget);
    expect(find.byType(SyncPassphraseDialog), findsNothing);
    final duplicate = showSyncUnlockPrompt(
      context: promptContext,
      ref: promptRef,
    );
    await tester.pump();
    expect(find.byType(AlertDialog), findsOneWidget);
    expect(await duplicate, SyncUnlockPromptResult.alreadyOpen);
    expect(tester.takeException(), isNull);

    await tester.tap(find.widgetWithText(TextButton, 'Cancel'));
    await tester.pumpAndSettle();
    expect(
      container.read(hasPendingSyncEncryptionIdentityProvider).value,
      isTrue,
    );
    expect(oldUnlockAttempts, 0);

    final direct = showSyncUnlockPrompt(context: promptContext, ref: promptRef);
    await tester.pumpAndSettle();
    expect(find.text('Encryption not set up'), findsOneWidget);
    expect(find.byType(SyncPassphraseDialog), findsNothing);

    await tester.tap(find.widgetWithText(FilledButton, 'Cloud Sync'));
    await tester.pumpAndSettle();
    expect(await direct, SyncUnlockPromptResult.directedToSettings);
    expect(find.byType(SyncSettingsScreen), findsOneWidget);
    expect(find.text('Retry'), findsOneWidget);

    await tester.tap(find.text('Retry'));
    await tester.pumpAndSettle();
    final retryDialog = tester.widget<SyncPassphraseDialog>(
      find.byType(SyncPassphraseDialog),
    );
    expect(retryDialog.isNewUser, isTrue);
    expect(retryDialog.isPendingIdentityRetry, isTrue);
    expect(find.text('Enter Passphrase'), findsOneWidget);
    expect(find.text('Forgot passphrase?'), findsNothing);
    expect(tester.takeException(), isNull);

    await tester.tap(find.text('Cancel'));
    await tester.pumpAndSettle();
    expect(
      container.read(hasPendingSyncEncryptionIdentityProvider).value,
      isTrue,
    );
    expect(oldUnlockAttempts, 0);
    verify(() => controller.cancelLocalAccountReset()).called(1);
    verifyNever(() => controller.initializeAndStoreEncryptionIdentity(any()));
    verifyNever(() => controller.setSyncEnabled(any()));
    expect(tester.takeException(), isNull);
  });
}
