// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart'
    show FlutterAuthClientOptions, Supabase, User;
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/core/config/app_config.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/models/data/repositories/model_repository.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/anon_email_display_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/features/settings/domain/entities/api_key.dart';
import 'package:unboundchat/features/settings/domain/repositories/api_key_repository.dart';
import 'package:unboundchat/features/settings/presentation/providers/api_key_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/api_key_setup_screen.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_identity_guard.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';
import 'package:unboundchat/shared/widgets/upgrade_gate.dart';
import 'package:unboundchat/shared/widgets/upgrade_launch_prompt.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

import '../helpers/design_golden_harness.dart';
import '../helpers/mock_services.dart' show MockSyncAuthService;
import '../helpers/sync_switch_on.dart';

final _authenticatedUserIdStateProvider = StateProvider<String?>((_) => null);

final class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

/// These flows save keys but load no catalog; a key change's reload is idle.
final class _IdleModels extends ModelsNotifier {
  @override
  Future<void> fetchModels({
    bool forceRefresh = false,
    bool isAppStart = false,
  }) async {}
}

final class _MockSharedSubscriptionController extends Mock
    implements SharedSubscriptionController {}

final class _StorageApiKeyRepository implements ApiKeyRepository {
  _StorageApiKeyRepository(this.storage, {this.failSaves = false});

  final SecureStorageService storage;
  final bool failSaves;
  int saveCount = 0;

  @override
  Future<void> saveApiKey(ApiProvider provider, String key) async {
    saveCount++;
    if (failSaves) {
      throw StateError('forced destination API-key save failure');
    }
    await storage.saveApiKey(provider, key);
  }

  @override
  Future<String?> getApiKey(ApiProvider provider) {
    return storage.getApiKey(provider);
  }

  @override
  Future<void> deleteApiKey(ApiProvider provider) {
    return storage.deleteApiKey(provider);
  }

  @override
  Future<bool> hasApiKey(ApiProvider provider) {
    return storage.hasApiKey(provider);
  }

  @override
  Future<ApiKeyValidationResult> validateApiKey(
    ApiProvider provider,
    String key,
  ) async {
    return const ApiKeyValid();
  }

  @override
  Future<List<ApiKey>> getConfiguredKeys() async {
    final providers = await storage.getConfiguredProviders();
    return [
      for (final provider in providers)
        ApiKey(provider: provider, addedAt: DateTime(2026, 7, 29)),
    ];
  }
}

const _yearlyPackage = BillingPackage(
  r'$rc_annual',
  BillingPeriod.annual,
  BillingProduct(
    'pro_subscription:yearly-plan',
    'Yearly Pro',
    'Yearly Pro',
    96,
    r'$96.00',
    'USD',
    subscriptionPeriod: 'P1Y',
    hasIntroductoryPrice: true,
  ),
);

const _recoveryEmail = 'recovered@anon.unboundchat.app';
const _recoveryPassword = 'recovered-password-fixture';
final _recoverySalt = Uint8List.fromList(List.filled(16, 5));
final _recoveryKeyReadyProvider = StateProvider<bool>((_) => false);

const _emptyGuest = LegacyGuestWorkspaceDetection(
  hasLegacyData: false,
  rowCount: 0,
  targetIsEmpty: true,
  choice: null,
);
const _importableGuest = LegacyGuestWorkspaceDetection(
  hasLegacyData: true,
  rowCount: 7,
  targetIsEmpty: true,
  choice: null,
  automaticImportEligible: true,
);
const _importedGuest = LegacyGuestWorkspaceDetection(
  hasLegacyData: true,
  rowCount: 7,
  targetIsEmpty: false,
  choice: LegacyGuestWorkspaceChoice.importCompleted,
);
const _automaticallyImportedGuest = LegacyGuestWorkspaceDetection(
  hasLegacyData: true,
  rowCount: 7,
  targetIsEmpty: false,
  choice: LegacyGuestWorkspaceChoice.automaticImportCompleted,
);
const _mirrorConfirmed = LegacyGuestSyncConfirmationResult(
  outcome: LegacyGuestSyncConfirmationOutcome.confirmed,
  enqueuedCount: 7,
);

/// A signed-in session with a staged recovery. The resumer, Guest offer,
/// unlock controller and prompt host are real and share [container]; the
/// server, the import and the checkout are stand-ins.
final class _RecoverySession {
  _RecoverySession(
    this.tester, {
    this.kind = PendingIdentityActionKind.startTrial,
    bool newAccount = false,
    bool ready = false,
    String email = _recoveryEmail,
    List<Override> overrides = const [],
  }) {
    _enableLaunchPromptConfig();
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    when(() => subscription.isSignedIn).thenReturn(true);
    when(() => subscription.currentUserId).thenReturn('account');
    when(() => subscription.purchase(_yearlyPackage)).thenAnswer(
      (_) async =>
          SharedSubscriptionActionResult.fromService(const PurchaseCancelled()),
    );
    _stubServer();
    final database = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated('account'),
    );
    addTearDown(database.close);
    container = ProviderContainer(
      overrides: [
        ...overrides,
        databaseProvider.overrideWithValue(database),
        hasAnyApiKeyProvider.overrideWith((_) async => true),
        isSyncReadyProvider.overrideWithValue(ready),
        syncUnlockEnablementProvider.overrideWith(
          (_) async => SyncUnlockEnablement.unset,
        ),
        sharedEffectiveProProvider.overrideWithValue(false),
        legacyGuestWorkspaceDetectionProvider.overrideWith((_) => detect()),
        legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
          bool manualRetry = false,
        }) {
          importCalls++;
          return importGuest();
        }),
        legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(() {
          mirrorCalls++;
          return mirror();
        }),
        settingsSyncControllerProvider.overrideWithValue(settings),
        syncUnlockControllerProvider.overrideWith(
          (ref) => SyncUnlockController(
            ref.watch(settingsSyncControllerProvider),
            startBackgroundSync: () => backgroundStarts++,
          ),
        ),
        isSyncEncryptionReadyProvider.overrideWith(
          (ref) => ref.watch(_recoveryKeyReadyProvider),
        ),
        syncUnlockStateProvider.overrideWith(
          (ref) => ref.watch(_recoveryKeyReadyProvider)
              ? const SyncUnlockState.ready()
              : newAccount
              ? const SyncUnlockState.setupRequired()
              : const SyncUnlockState.unlockRequired(
                  SyncUnlockReason.keyMaterialAbsent,
                ),
        ),
        currentUserProvider.overrideWithValue(
          User(
            id: 'account',
            appMetadata: const {},
            userMetadata: const {},
            aud: 'authenticated',
            email: email,
            createdAt: '2026-07-29T12:00:00Z',
          ),
        ),
        pendingIdentityAuthenticatedUserIdProvider.overrideWithValue('account'),
        pendingIdentityActionClockProvider.overrideWithValue(
          () => DateTime(2026, 7, 29, 12, 1),
        ),
        sharedSubscriptionControllerProvider.overrideWithValue(subscription),
        sharedMonthlyPackageProvider.overrideWith((_) async => null),
        sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
        sharedSubscriptionPackagesProvider.overrideWith(
          (_) async => [_yearlyPackage],
        ),
        sharedTrialAvailableProvider.overrideWithValue(true),
        sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
        sharedSubscriptionLinkedProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
  }

  final WidgetTester tester;

  /// A trial goes on to the checkout; a plain purchase only opens the sheet.
  final PendingIdentityActionKind kind;
  final settings = _MockSettingsSyncController();
  final subscription = _MockSharedSubscriptionController();
  final lines = <String>[];
  late final ProviderContainer container;
  late final PendingIdentityAction action;
  int backgroundStarts = 0;
  int importCalls = 0;
  int mirrorCalls = 0;
  Future<LegacyGuestWorkspaceDetection> Function() detect = () async =>
      _emptyGuest;
  Future<LegacyGuestImportResult> Function() importGuest = () =>
      throw StateError('unexpected import');
  Future<LegacyGuestSyncConfirmationResult> Function() mirror = () async =>
      const LegacyGuestSyncConfirmationResult(
        outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
        enqueuedCount: 0,
      );

  Future<void> stageRecoveredSetup() =>
      settings.stagePendingAnonymousEncryptionSetup(
        email: _recoveryEmail,
        password: _recoveryPassword,
        salt: _recoverySalt,
        syncChosen: true,
      );

  void _stubServer() {
    when(stageRecoveredSetup).thenAnswer((_) async {});
    when(
      () => settings.getCloudAccountState(),
    ).thenAnswer((_) async => SyncCloudAccountState.current);
    when(
      () => settings.getStoredSalt(),
    ).thenAnswer((_) async => Uint8List.fromList(_recoverySalt));
    when(() => settings.isLockedOut()).thenAnswer((_) async => false);
    when(
      () => settings.stageEncryptionCandidate(any(), any()),
    ).thenAnswer((_) async {});
    when(() => settings.verifyPassphrase()).thenAnswer((_) async => true);
    when(() => settings.persistVerifiedEncryptionKeys()).thenAnswer((_) async {
      container.read(_recoveryKeyReadyProvider.notifier).state = true;
    });
    when(() => settings.clearEncryptionKey()).thenAnswer((_) async {});
    when(
      () => settings.incrementFailedDecryptionAttempts(),
    ).thenAnswer((_) async => 1);
    when(() => settings.maxDecryptionAttempts).thenReturn(5);
    when(
      () => settings.resetFailedDecryptionAttempts(),
    ).thenAnswer((_) async {});
    when(() => settings.setSyncEnabled(any())).thenAnswer((_) async {});
    when(() => settings.markReady()).thenReturn(null);
    when(
      () => settings.pullApiKeysAndInvalidate(),
    ).thenAnswer((_) async => true);
    when(
      () => settings.subscribeToRealtimeUpdates(),
    ).thenAnswer((_) async => true);
  }

  Iterable<String> get failures => lines.where(
    (line) => line.contains('event=${LogEvents.uiActionFailed.id}'),
  );

  void setAccess(LocalDataPartitionAccess access) => container
      .read(localDataPartitionAccessProvider.notifier)
      .setAccess(access);

  Future<void> confirmSync() => container
      .read(localDataSyncConfirmationProvider.notifier)
      .confirm(LocalDataIdentity.authenticated('account'));

  /// Signs in with the recovery staged and shows the shell.
  Future<void> open({bool confirmed = true, String? stagedApiKey}) async {
    final notifier = container.read(pendingIdentityActionProvider.notifier);
    final original = _guestAction(kind);
    notifier.record(original);
    if (stagedApiKey != null) {
      notifier.stageInFlightApiKey(
        expected: original,
        provider: ApiProvider.openRouter,
        key: stagedApiKey,
      );
    }
    action = original.withAnonymousAccountEmail(
      _recoveryEmail,
      anonymousAccountRecovery: true,
    );
    notifier.replace(original, action);
    notifier.stageRecoveryCredentials(
      expected: action,
      password: _recoveryPassword,
      salt: _recoverySalt,
    );
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('account'));
    if (confirmed) await confirmSync();
    await showShell();
  }

  Future<void> showShell() async {
    await tester.pumpWidget(
      _app(
        container,
        Consumer(
          builder: (_, ref, _) =>
              ref.watch(localDataPartitionAccessProvider) ==
                  LocalDataPartitionAccess.ready
              ? PendingIdentityActionResumer(
                  child: LegacyGuestWorkspaceOffer(
                    child: Scaffold(
                      body: Consumer(
                        builder: (context, ref, _) => FilledButton(
                          onPressed: () => unawaited(
                            showSyncUnlockPrompt(context: context, ref: ref),
                          ),
                          child: const Text('unlock manually'),
                        ),
                      ),
                    ),
                  ),
                )
              : const Scaffold(body: Text('partition-boundary')),
        ),
      ),
    );
  }

  /// Checks every frame, past the prompt host's 750 ms retry.
  Future<void> expectNoPromptFor(Duration duration) async {
    const frame = Duration(milliseconds: 50);
    for (var at = Duration.zero; at < duration; at += frame) {
      await tester.pump(frame);
      expect(find.byType(SyncPassphraseDialog), findsNothing, reason: '$at');
    }
  }

  /// The ordinary prompt opens once and stays closed after Cancel.
  Future<void> expectOnePromptThenCancel() async {
    for (var i = 0; i < 35; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.byType(SyncPassphraseDialog), findsOneWidget);
    await tester.tap(find.text(AppLocalizationsEn().cancel));
    await tester.pumpAndSettle();
    await expectNoPromptFor(const Duration(milliseconds: 1750));
  }

  /// Unclaimed and untouched; only the automatic settings prompt is reserved.
  void expectWaiting() {
    expect(container.read(pendingIdentityActionProvider), same(action));
    expect(action.hasRecoveryCredentials, isTrue);
    verifyNever(() => settings.getCloudAccountState());
    verifyNever(() => subscription.purchase(_yearlyPackage));
    expectNoAttempt();
    expect(
      container.read(passphrasePromptReservationProvider).owner,
      isNotNull,
    );
    expect(
      container.read(syncUnlockPromptCoordinatorProvider).suppressionCount,
      0,
    );
  }

  void expectNoAttempt() =>
      verifyNever(() => settings.stageEncryptionCandidate(any(), any()));

  void expectNothingHeld() {
    expect(
      container.read(syncUnlockPromptCoordinatorProvider).suppressionCount,
      0,
    );
    expect(container.read(passphrasePromptReservationProvider).owner, isNull);
  }

  void expectPhase(String phase, {required bool failed}) {
    final event = failed
        ? LogEvents.uiActionFailed
        : LogEvents.uiAnonymousSetupObserved;
    final outcomes = lines.where((line) => line.contains('phase=recovery_key'));
    expect(
      outcomes.single,
      allOf(contains('event=${event.id}'), contains('phase=$phase')),
    );
    if (!failed) expect(failures, isEmpty);
  }

  /// The purchase resumed exactly once with every hold released. After it the
  /// ordinary prompt opens only when [thenPrompts], and then only once.
  Future<void> expectContinuedOnce({bool thenPrompts = false}) async {
    expect(find.byType(UpgradePromptSheet), findsOneWidget);
    expect(find.byType(AnonEmailDisplayDialog), findsNothing);
    if (kind == PendingIdentityActionKind.startTrial) {
      verify(() => subscription.purchase(_yearlyPackage)).called(1);
    }
    expect(action.hasRecoveryCredentials, isFalse);
    expect(container.read(pendingIdentityActionProvider), isNull);
    expectNothingHeld();

    Navigator.of(tester.element(find.byType(UpgradePromptSheet))).pop();
    if (thenPrompts) await expectOnePromptThenCancel();
    await expectNoPromptFor(const Duration(milliseconds: 1750));
    verifyNever(() => subscription.purchase(_yearlyPackage));
    expectNothingHeld();
    await close();
  }

  Future<void> close() async {
    final joined = lines.join('\n');
    expect(joined, isNot(contains(_recoveryEmail)));
    expect(joined, isNot(contains(_recoveryPassword)));
    expect(joined, isNot(contains(base64Encode(_recoverySalt))));
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump();
  }
}

PendingIdentityAction _guestAction(PendingIdentityActionKind kind) {
  return PendingIdentityAction(
    kind: kind,
    requestedFromIdentity: const LocalDataIdentity.guest(),
    requestedAt: DateTime(2026, 7, 29, 12),
    packageIdentifier: _yearlyPackage.identifier,
  );
}

Widget _app(
  ProviderContainer container,
  Widget child, {
  ThemeData? theme,
  Locale? locale,
  bool largeText = false,
}) {
  return UncontrolledProviderScope(
    container: container,
    child: MaterialApp(
      theme: theme ?? AppTheme.light,
      locale: locale,
      builder: largeText
          ? (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: child!,
            )
          : null,
      localizationsDelegates: AppLocalizations.localizationsDelegates,
      supportedLocales: AppLocalizations.supportedLocales,
      home: child,
    ),
  );
}

/// Sells Pro on a phone layout so the startup nudge and the sheet can open.
void _enableLaunchPromptConfig() {
  AppConfig.debugSubscriptionsEnabledOverride = true;
  AppConfig.debugApplePureByokOverride = false;
  PaywallCopy.debugShowPaidFeatureRemindersOverride = true;
  PlatformUI.debugIsDesktopOverride = false;
  addTearDown(() {
    AppConfig.debugSubscriptionsEnabledOverride = null;
    AppConfig.debugApplePureByokOverride = null;
    PaywallCopy.debugShowPaidFeatureRemindersOverride = null;
    PlatformUI.debugIsDesktopOverride = null;
  });
}

/// A free user whose launch-nudge cadence is due on every check.
_MockSharedSubscriptionController _dueLaunchPromptController() {
  final controller = _MockSharedSubscriptionController();
  when(() => controller.isSignedIn).thenReturn(false);
  when(
    () => controller.shouldShowLaunchPrompt(isPro: false),
  ).thenAnswer((_) async => true);
  when(() => controller.recordLaunchPromptShown()).thenAnswer((_) async {});
  return controller;
}

ProviderContainer _launchPromptContainer(
  _MockSharedSubscriptionController controller,
) {
  return ProviderContainer(
    overrides: [
      sharedSubscriptionControllerProvider.overrideWithValue(controller),
      sharedEffectiveProProvider.overrideWithValue(false),
      hasAnyApiKeyProvider.overrideWith((_) async => true),
      sharedMonthlyPackageProvider.overrideWith((_) async => null),
      sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
      sharedSubscriptionPackagesProvider.overrideWith(
        (_) async => [_yearlyPackage],
      ),
      sharedTrialAvailableProvider.overrideWithValue(true),
      sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
      sharedSubscriptionLinkedProvider.overrideWithValue(true),
    ],
  );
}

/// Pumps a shell stand-in and returns the context and ref the home shell
/// hands to [UpgradeLaunchPrompt.maybeShow].
Future<(BuildContext, WidgetRef)> _pumpShell(
  WidgetTester tester,
  ProviderContainer container,
) async {
  late BuildContext shellContext;
  late WidgetRef shellRef;
  await tester.pumpWidget(
    _app(
      container,
      Consumer(
        builder: (context, ref, _) {
          shellContext = context;
          shellRef = ref;
          return const Scaffold(body: SizedBox.shrink());
        },
      ),
    ),
  );
  await tester.pumpAndSettle();
  return (shellContext, shellRef);
}

final class _PartitionBoundaryHarness extends ConsumerWidget {
  const _PartitionBoundaryHarness({this.authWait});

  final Completer<bool?>? authWait;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final access = ref.watch(localDataPartitionAccessProvider);
    if (access != LocalDataPartitionAccess.ready) {
      return const Scaffold(body: Text('partition-boundary'));
    }

    return PendingIdentityActionResumer(
      child: Scaffold(
        body: FilledButton(
          key: const ValueKey('begin-identity-action'),
          onPressed: authWait == null
              ? null
              : () {
                  unawaited(
                    signInThenContinue(
                      context: context,
                      ref: ref,
                      action: _guestAction(
                        PendingIdentityActionKind.startTrial,
                      ),
                      showAuthDialog: (_) => authWait!.future,
                      continueAction: () {},
                    ),
                  );
                },
          child: const Text('begin'),
        ),
      ),
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadDesignGoldenFonts);

  setUp(() {
    FlutterSecureStorage.setMockInitialValues({});
  });

  testWidgets(
    'anonymous billing handoff does not wait for paid sync provisioning',
    (tester) async {
      final controller = _MockSettingsSyncController();
      final blockedSetup = Completer<bool>();
      when(
        () => controller.resumePendingAnonymousEncryptionSetup(),
      ).thenAnswer((_) => blockedSetup.future);
      final container = ProviderContainer(
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
          pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(
            'account',
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(pendingIdentityActionProvider.notifier)
          .record(
            _guestAction(
              PendingIdentityActionKind.purchase,
            ).withAnonymousAccountEmail('fixture@anon.unboundchat.app'),
          );
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account'));
      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      await tester.pumpAndSettle();
      expect(find.byType(AnonEmailDisplayDialog), findsOneWidget);
      verifyNever(() => controller.resumePendingAnonymousEncryptionSetup());
    },
  );

  testWidgets(
    'failed purchase continuation offers recovery without replaying checkout',
    (tester) async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var attempts = 0;
      final container = ProviderContainer(
        overrides: [
          pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(
            'account',
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          pendingIdentityActionContinuationProvider.overrideWithValue((
            context,
            ref,
            action,
          ) async {
            attempts++;
            throw StateError('private-continuation-failure-sentinel');
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(pendingIdentityActionProvider.notifier)
          .record(_guestAction(PendingIdentityActionKind.purchase));
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account'));
      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      await tester.pumpAndSettle();

      final l10n = AppLocalizationsEn();
      expect(find.text(l10n.purchaseFailed), findsOneWidget);
      expect(find.text(l10n.subscription), findsOneWidget);
      expect(container.read(pendingIdentityActionProvider), isNull);
      expect(attempts, 1);
      expect(
        lines,
        contains(
          allOf(
            contains('event=ui.guarded_action.failed'),
            contains('errorCode=pending_identity_action_resume_failed'),
            contains('errorRuntimeType=StateError'),
          ),
        ),
      );
      expect(
        lines.join(),
        isNot(contains('private-continuation-failure-sentinel')),
      );
      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      await tester.pump();
      expect(attempts, 1);
    },
  );

  testWidgets('signed-out trial asks for the account before API-key setup', (
    tester,
  ) async {
    AppConfig.debugApplePureByokOverride = false;
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() {
      AppConfig.debugApplePureByokOverride = null;
      PlatformUI.debugIsDesktopOverride = null;
    });
    final repository = _StorageApiKeyRepository(SecureStorageService());
    final controller = _MockSharedSubscriptionController();
    when(() => controller.isSignedIn).thenReturn(false);
    var authLaunchCount = 0;
    var keyWasStagedAtAuthLaunch = false;
    late final ProviderContainer container;
    container = ProviderContainer(
      overrides: [
        apiKeyRepositoryProvider.overrideWithValue(repository),
        isSyncReadyProvider.overrideWithValue(false),
        identityDialogLauncherProvider.overrideWithValue((_) async {
          authLaunchCount++;
          keyWasStagedAtAuthLaunch =
              container
                  .read(pendingIdentityActionProvider)
                  ?.hasInFlightApiKey ??
              false;
          return false;
        }),
        hasAnyApiKeyProvider.overrideWith((_) async => false),
        sharedSubscriptionControllerProvider.overrideWithValue(controller),
        sharedMonthlyPackageProvider.overrideWith((_) async => null),
        sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
        sharedSubscriptionPackagesProvider.overrideWith(
          (_) async => [_yearlyPackage],
        ),
        sharedTrialAvailableProvider.overrideWithValue(true),
        sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
        sharedSubscriptionLinkedProvider.overrideWithValue(true),
      ],
    );
    addTearDown(container.dispose);
    final l10n = AppLocalizationsEn();

    await tester.pumpWidget(
      _app(container, const Scaffold(body: UpgradePromptSheet())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text(l10n.startFreeTrial));
    await tester.pumpAndSettle();
    expect(find.text(l10n.cloudGateTitle), findsOneWidget);
    expect(find.text(l10n.setUpApiKey), findsNothing);
    final pending = container.read(pendingIdentityActionProvider)!;
    expect(pending.accountGate, true);
    expect(pending.kind, PendingIdentityActionKind.purchase);
    expect(pending.packageIdentifier, 'yearly');
    await tester.tap(find.text(l10n.signIn));
    await tester.pumpAndSettle();

    expect(authLaunchCount, 1);
    expect(keyWasStagedAtAuthLaunch, isFalse);
    expect(repository.saveCount, 0);
    expect(await repository.getApiKey(ApiProvider.openRouter), isNull);
    expect(container.read(pendingIdentityActionProvider), isNull);
    verifyNever(() => controller.purchase(_yearlyPackage));
  });

  testWidgets(
    'an in-flow key reaches the rebuilt account before the trial resumes',
    (tester) async {
      const apiKey = 'inflight-secret-material-for-regression';
      const accountId = 'signed-in-account';
      final emittedLines = <String>[];
      AppLogger.instance.installSessionSink(emittedLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      const guestIdentity = LocalDataIdentity.guest();
      final accountIdentity = LocalDataIdentity.authenticated(accountId);
      final guestRepository = _StorageApiKeyRepository(
        SecureStorageService(localDataIdentity: guestIdentity),
      );
      final accountRepository = _StorageApiKeyRepository(
        SecureStorageService(localDataIdentity: accountIdentity),
      );
      final repositories = <LocalDataIdentity, _StorageApiKeyRepository>{
        guestIdentity: guestRepository,
        accountIdentity: accountRepository,
      };
      var resumedTrialCount = 0;
      var apiKeyRepromptCount = 0;
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWith(
            (ref) =>
                repositories[ref.watch(localDataIdentityProvider)] ??
                (throw StateError('missing partition repository')),
          ),
          isSyncReadyProvider.overrideWithValue(false),
          modelsNotifierProvider.overrideWith(_IdleModels.new),
          pendingIdentityAuthenticatedUserIdProvider.overrideWith(
            (ref) => ref.watch(_authenticatedUserIdStateProvider),
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          pendingIdentityActionContinuationProvider.overrideWithValue((
            context,
            ref,
            action,
          ) async {
            final key = await ref
                .read(apiKeyRepositoryProvider)
                .getApiKey(ApiProvider.openRouter);
            if (key == null) {
              apiKeyRepromptCount++;
            } else {
              resumedTrialCount++;
            }
          }),
        ],
      );
      addTearDown(container.dispose);
      final action = _guestAction(PendingIdentityActionKind.startTrial);
      container.read(pendingIdentityActionProvider.notifier).record(action);

      final result = await container
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(ApiProvider.openRouter, apiKey);

      expect(result, isA<ApiKeyValid>());
      expect(action.hasInFlightApiKey, isTrue);
      expect(await guestRepository.getApiKey(ApiProvider.openRouter), apiKey);

      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pump();
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountIdentity);
      container.read(_authenticatedUserIdStateProvider.notifier).state =
          accountId;
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pump();
      await tester.pump();

      expect(await accountRepository.getApiKey(ApiProvider.openRouter), apiKey);
      expect(await guestRepository.getApiKey(ApiProvider.openRouter), apiKey);
      expect(resumedTrialCount, 1);
      expect(apiKeyRepromptCount, 0);
      expect(guestRepository.saveCount, 1);
      expect(accountRepository.saveCount, 1);
      expect(action.hasInFlightApiKey, isFalse);
      expect(emittedLines.where((line) => line.contains(apiKey)), isEmpty);

      // This external container owns providers read before the scope mounted.
      // Retire it before Flutter verifies that widget disposal left no timers.
      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'an ordinary Settings key is not inherited by a later account switch',
    (tester) async {
      const apiKey = 'ordinary-settings-key-stays-with-guest';
      const accountId = 'later-account';
      const guestIdentity = LocalDataIdentity.guest();
      final accountIdentity = LocalDataIdentity.authenticated(accountId);
      final guestRepository = _StorageApiKeyRepository(
        SecureStorageService(localDataIdentity: guestIdentity),
      );
      final accountRepository = _StorageApiKeyRepository(
        SecureStorageService(localDataIdentity: accountIdentity),
      );
      final repositories = <LocalDataIdentity, _StorageApiKeyRepository>{
        guestIdentity: guestRepository,
        accountIdentity: accountRepository,
      };
      var apiKeyRepromptCount = 0;
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWith(
            (ref) =>
                repositories[ref.watch(localDataIdentityProvider)] ??
                (throw StateError('missing partition repository')),
          ),
          isSyncReadyProvider.overrideWithValue(false),
          modelsNotifierProvider.overrideWith(_IdleModels.new),
          pendingIdentityAuthenticatedUserIdProvider.overrideWith(
            (ref) => ref.watch(_authenticatedUserIdStateProvider),
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          pendingIdentityActionContinuationProvider.overrideWithValue((
            context,
            ref,
            action,
          ) async {
            final hasKey = await ref
                .read(apiKeyRepositoryProvider)
                .hasApiKey(ApiProvider.openRouter);
            if (!hasKey) apiKeyRepromptCount++;
          }),
        ],
      );
      addTearDown(container.dispose);

      final result = await container
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(ApiProvider.openRouter, apiKey);
      expect(result, isA<ApiKeyValid>());
      expect(container.read(pendingIdentityActionProvider), isNull);

      final laterAction = _guestAction(PendingIdentityActionKind.startTrial);
      container
          .read(pendingIdentityActionProvider.notifier)
          .record(laterAction);
      expect(laterAction.hasInFlightApiKey, isFalse);

      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pump();
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountIdentity);
      container.read(_authenticatedUserIdStateProvider.notifier).state =
          accountId;
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pump();
      await tester.pump();

      expect(await guestRepository.getApiKey(ApiProvider.openRouter), apiKey);
      expect(await accountRepository.getApiKey(ApiProvider.openRouter), isNull);
      expect(guestRepository.saveCount, 1);
      expect(accountRepository.saveCount, 0);
      expect(apiKeyRepromptCount, 1);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump();
    },
  );

  testWidgets(
    'identity mismatch drops and clears the staged key without writing it',
    (tester) async {
      const apiKey = 'mismatch-secret-must-be-cleared';
      const localAccountId = 'local-account';
      final emittedLines = <String>[];
      AppLogger.instance.installSessionSink(emittedLines.add);
      addTearDown(AppLogger.instance.clearSessionSink);

      const guestIdentity = LocalDataIdentity.guest();
      final accountIdentity = LocalDataIdentity.authenticated(localAccountId);
      final guestRepository = _StorageApiKeyRepository(
        SecureStorageService(localDataIdentity: guestIdentity),
      );
      final accountRepository = _StorageApiKeyRepository(
        SecureStorageService(localDataIdentity: accountIdentity),
      );
      var resumed = 0;
      final container = ProviderContainer(
        overrides: [
          apiKeyRepositoryProvider.overrideWithValue(guestRepository),
          isSyncReadyProvider.overrideWithValue(false),
          modelsNotifierProvider.overrideWith(_IdleModels.new),
          isOnlineProvider.overrideWithValue(true),
          pendingIdentityAuthenticatedUserIdProvider.overrideWith(
            (ref) => ref.watch(_authenticatedUserIdStateProvider),
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          pendingIdentityActionContinuationProvider.overrideWithValue((
            context,
            ref,
            action,
          ) async {
            resumed++;
          }),
        ],
      );
      addTearDown(container.dispose);
      final action = _guestAction(PendingIdentityActionKind.startTrial);
      container.read(pendingIdentityActionProvider.notifier).record(action);
      await container
          .read(apiKeyNotifierProvider.notifier)
          .saveAndValidate(ApiProvider.openRouter, apiKey);
      expect(action.hasInFlightApiKey, isTrue);

      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(accountIdentity);
      container.read(_authenticatedUserIdStateProvider.notifier).state =
          'different-auth-account';
      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      await tester.pump();

      expect(container.read(pendingIdentityActionProvider), isNull);
      expect(action.hasInFlightApiKey, isFalse);
      expect(await accountRepository.getApiKey(ApiProvider.openRouter), isNull);
      expect(resumed, 0);

      container.read(_authenticatedUserIdStateProvider.notifier).state =
          localAccountId;
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pump();
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pump();
      await tester.pump();

      expect(await accountRepository.getApiKey(ApiProvider.openRouter), isNull);
      expect(resumed, 0);
      expect(emittedLines.where((line) => line.contains(apiKey)), isEmpty);
    },
  );

  for (final largeGerman in [false, true]) {
    testWidgets(
      'destination save failure offers key setup (large German: $largeGerman)',
      (tester) async {
        tester.view.physicalSize = largeGerman
            ? const Size(360, 780)
            : const Size(1280, 900);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final AppLocalizations l10n = largeGerman
            ? AppLocalizationsDe()
            : AppLocalizationsEn();
        const apiKey = 'failure-path-secret-never-log';
        const accountId = 'failing-account';
        final emittedLines = <String>[];
        AppLogger.instance.installSessionSink(emittedLines.add);
        addTearDown(AppLogger.instance.clearSessionSink);

        const guestIdentity = LocalDataIdentity.guest();
        final accountIdentity = LocalDataIdentity.authenticated(accountId);
        final guestRepository = _StorageApiKeyRepository(
          SecureStorageService(localDataIdentity: guestIdentity),
        );
        final accountRepository = _StorageApiKeyRepository(
          SecureStorageService(localDataIdentity: accountIdentity),
          failSaves: true,
        );
        final repositories = <LocalDataIdentity, _StorageApiKeyRepository>{
          guestIdentity: guestRepository,
          accountIdentity: accountRepository,
        };
        var resumed = 0;
        final container = ProviderContainer(
          overrides: [
            apiKeyRepositoryProvider.overrideWith(
              (ref) =>
                  repositories[ref.watch(localDataIdentityProvider)] ??
                  (throw StateError('missing partition repository')),
            ),
            isSyncReadyProvider.overrideWithValue(false),
            modelsNotifierProvider.overrideWith(_IdleModels.new),
            isOnlineProvider.overrideWithValue(true),
            pendingIdentityAuthenticatedUserIdProvider.overrideWith(
              (ref) => ref.watch(_authenticatedUserIdStateProvider),
            ),
            pendingIdentityActionClockProvider.overrideWithValue(
              () => DateTime(2026, 7, 29, 12, 1),
            ),
            pendingIdentityActionContinuationProvider.overrideWithValue((
              context,
              ref,
              action,
            ) async {
              resumed++;
            }),
          ],
        );
        addTearDown(container.dispose);
        final action = _guestAction(PendingIdentityActionKind.startTrial);
        container.read(pendingIdentityActionProvider.notifier).record(action);
        await container
            .read(apiKeyNotifierProvider.notifier)
            .saveAndValidate(ApiProvider.openRouter, apiKey);

        await tester.pumpWidget(
          _app(
            container,
            const _PartitionBoundaryHarness(),
            theme: largeGerman ? AppTheme.dark : AppTheme.light,
            locale: largeGerman ? const Locale('de') : const Locale('en'),
            largeText: largeGerman,
          ),
        );
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(accountIdentity);
        container.read(_authenticatedUserIdStateProvider.notifier).state =
            accountId;
        await tester.pump();
        await tester.pump();

        expect(accountRepository.saveCount, 1);
        expect(action.hasInFlightApiKey, isFalse);
        expect(resumed, 0);
        await tester.pump(const Duration(milliseconds: 300));
        expect(find.text(l10n.pendingIdentityApiKeyMoveFailed), findsOneWidget);
        expect(find.byType(MaterialBanner), findsNothing);
        expect(find.text(l10n.openApiKeys), findsOneWidget);
        expect(
          l10n.openApiKeys,
          largeGerman ? 'API-Schlüssel öffnen' : 'Open API keys',
        );
        expect(
          tester.widget<SnackBar>(find.byType(SnackBar)).duration,
          const Duration(seconds: 4),
        );
        await tester.pump(const Duration(seconds: 2));
        expect(find.text(l10n.pendingIdentityApiKeyMoveFailed), findsOneWidget);

        final failureLines = emittedLines
            .where(
              (line) =>
                  line.contains(
                    'event=${LogEvents.settingsApiKeySaveFailed.id}',
                  ) &&
                  line.contains('provider=open_router'),
            )
            .toList();
        expect(failureLines, hasLength(1));
        expect(
          failureLines.single,
          contains('errorCode=pending_identity_api_key_apply_failed'),
        );
        expect(emittedLines.where((line) => line.contains(apiKey)), isEmpty);
        expect(tester.takeException(), isNull);
        if (largeGerman) {
          await tester.sendKeyEvent(LogicalKeyboardKey.tab);
          await tester.pump();
          await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        } else {
          await tester.tap(find.text(l10n.openApiKeys));
        }
        await tester.pumpAndSettle();
        expect(find.byType(ApiKeySetupScreen), findsOneWidget);
        expect(
          tester
              .widget<ApiKeySetupScreen>(find.byType(ApiKeySetupScreen))
              .provider,
          ApiProvider.openRouter,
        );
        expect(
          tester.widget<TextField>(find.byType(TextField)).controller!.text,
          isEmpty,
        );
        expect(tester.takeException(), isNull);
      },
    );
  }

  testWidgets(
    'router teardown leaves the intent for the rebuilt ready shell to resume',
    (tester) async {
      AppConfig.debugApplePureByokOverride = false;
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() {
        AppConfig.debugApplePureByokOverride = null;
        PlatformUI.debugIsDesktopOverride = null;
      });
      final authWait = Completer<bool?>();
      final controller = _MockSharedSubscriptionController();
      when(() => controller.isSignedIn).thenReturn(true);
      when(() => controller.purchase(_yearlyPackage)).thenAnswer(
        (_) async => SharedSubscriptionActionResult.fromService(
          const PurchaseFailure('forced test failure', errorCode: 'forced'),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          pendingIdentityAuthenticatedUserIdProvider.overrideWith(
            (ref) => ref.watch(_authenticatedUserIdStateProvider),
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          hasAnyApiKeyProvider.overrideWith((_) async => true),
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
          sharedSubscriptionPackagesProvider.overrideWith(
            (_) async => [_yearlyPackage],
          ),
          sharedTrialAvailableProvider.overrideWithValue(true),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
        ],
      );
      addTearDown(container.dispose);

      await tester.pumpWidget(
        _app(container, _PartitionBoundaryHarness(authWait: authWait)),
      );
      await tester.tap(find.byKey(const ValueKey('begin-identity-action')));
      await tester.pump();
      expect(container.read(pendingIdentityActionProvider), isNotNull);

      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pump();
      expect(find.text('partition-boundary'), findsOneWidget);

      const userId = 'signed-in-account';
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated(userId));
      container.read(_authenticatedUserIdStateProvider.notifier).state = userId;
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pump();
      await tester.pump();
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      verify(() => controller.purchase(_yearlyPackage)).called(1);
      expect(container.read(pendingIdentityActionProvider), isNull);
    },
  );

  testWidgets(
    'a paywall opened elsewhere leaves the resumed trial to the resumer sheet',
    (tester) async {
      _enableLaunchPromptConfig();
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final controller = _MockSharedSubscriptionController();
      when(() => controller.isSignedIn).thenReturn(true);
      when(() => controller.currentUserId).thenReturn('account');
      when(() => controller.purchase(_yearlyPackage)).thenAnswer(
        (_) async => SharedSubscriptionActionResult.fromService(
          const PurchaseCancelled(),
        ),
      );
      final lookup = Completer<List<BillingPackage>>();
      final container = ProviderContainer(
        overrides: [
          pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(
            'account',
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          hasAnyApiKeyProvider.overrideWith((_) async => true),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
          sharedSubscriptionPackagesProvider.overrideWith((_) => lookup.future),
          sharedTrialAvailableProvider.overrideWithValue(true),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
        ],
      );
      addTearDown(container.dispose);
      Future<void> settle() async {
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
      }

      final action = _guestAction(PendingIdentityActionKind.startTrial);
      container.read(pendingIdentityActionProvider.notifier).record(action);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account'));
      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      await settle();
      // The resumer staged the trial and its own sheet waits on the packages.
      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      expect(container.read(resumingIdentityActionProvider), same(action));

      // Another paywall opens meanwhile, the way the subscription screen
      // (reached from Cloud Sync) opens one: no staged action is handed to it.
      final shellContext = tester.element(
        find.byKey(const ValueKey('begin-identity-action')),
      );
      unawaited(UpgradeGate.show(shellContext, selectedPlanId: 'yearly'));
      await settle();
      expect(find.byType(UpgradePromptSheet), findsNWidgets(2));
      expect(container.read(resumingIdentityActionProvider), same(action));
      verifyNever(() => controller.purchase(_yearlyPackage));

      lookup.complete([_yearlyPackage]);
      await settle();
      expect(container.read(resumingIdentityActionProvider), isNull);
      verify(() => controller.purchase(_yearlyPackage)).called(1);
      expect(
        lines.where(
          (line) =>
              line.contains(
                'event=${LogEvents.uiPendingIdentityActionDropped.id}',
              ) &&
              line.contains('operation=start_trial'),
        ),
        isEmpty,
        reason: 'only the sheet handed the action may try to claim it',
      );
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(const SizedBox.shrink());
      container.dispose();
      await tester.pump();
    },
  );

  testWidgets('mismatched authenticated identity drops the Guest action', (
    tester,
  ) async {
    var resumed = 0;
    final container = ProviderContainer(
      overrides: [
        pendingIdentityAuthenticatedUserIdProvider.overrideWith(
          (ref) => ref.watch(_authenticatedUserIdStateProvider),
        ),
        pendingIdentityActionClockProvider.overrideWithValue(
          () => DateTime(2026, 7, 29, 12, 1),
        ),
        pendingIdentityActionContinuationProvider.overrideWithValue((
          context,
          ref,
          action,
        ) async {
          resumed++;
        }),
      ],
    );
    addTearDown(container.dispose);
    container
        .read(pendingIdentityActionProvider.notifier)
        .record(_guestAction(PendingIdentityActionKind.purchase));
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('local-account'));
    container.read(_authenticatedUserIdStateProvider.notifier).state =
        'different-auth-account';

    await tester.pumpWidget(_app(container, const _PartitionBoundaryHarness()));
    await tester.pump();

    expect(resumed, 0);
    expect(container.read(pendingIdentityActionProvider), isNull);
  });

  testWidgets(
    'a repeated ready transition cannot resume the same action twice',
    (tester) async {
      var resumed = 0;
      final container = ProviderContainer(
        overrides: [
          pendingIdentityAuthenticatedUserIdProvider.overrideWith(
            (ref) => ref.watch(_authenticatedUserIdStateProvider),
          ),
          pendingIdentityActionClockProvider.overrideWithValue(
            () => DateTime(2026, 7, 29, 12, 1),
          ),
          pendingIdentityActionContinuationProvider.overrideWithValue((
            context,
            ref,
            action,
          ) async {
            resumed++;
          }),
        ],
      );
      addTearDown(container.dispose);
      container
          .read(pendingIdentityActionProvider.notifier)
          .record(_guestAction(PendingIdentityActionKind.restorePurchases));
      const userId = 'signed-in-account';
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated(userId));
      container.read(_authenticatedUserIdStateProvider.notifier).state = userId;

      await tester.pumpWidget(
        _app(container, const _PartitionBoundaryHarness()),
      );
      await tester.pump();
      expect(resumed, 1);

      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.switching);
      await tester.pump();
      container
          .read(localDataPartitionAccessProvider.notifier)
          .setAccess(LocalDataPartitionAccess.ready);
      await tester.pump();
      await tester.pump();

      expect(resumed, 1);
    },
  );

  testWidgets('cancelled gate sign-in clears intent without a trial toast', (
    tester,
  ) async {
    AppConfig.debugApplePureByokOverride = false;
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() {
      AppConfig.debugApplePureByokOverride = null;
      PlatformUI.debugIsDesktopOverride = null;
    });
    final controller = _MockSharedSubscriptionController();
    when(() => controller.isSignedIn).thenReturn(false);
    final l10n = AppLocalizationsEn();

    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          identityDialogLauncherProvider.overrideWithValue((_) async => false),
          hasAnyApiKeyProvider.overrideWith((_) async => true),
          sharedSubscriptionControllerProvider.overrideWithValue(controller),
          sharedMonthlyPackageProvider.overrideWith((_) async => null),
          sharedYearlyPackageProvider.overrideWith((_) async => _yearlyPackage),
          sharedTrialAvailableProvider.overrideWithValue(true),
          sharedSubscriptionHasUsedTrialProvider.overrideWithValue(false),
          sharedSubscriptionLinkedProvider.overrideWithValue(true),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: UpgradePromptSheet()),
        ),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }

    await tester.tap(find.text(l10n.startFreeTrial));
    await tester.pumpAndSettle();
    expect(find.text(l10n.cloudGateTitle), findsOneWidget);
    await tester.tap(find.text(l10n.signIn));
    await tester.pumpAndSettle();

    expect(find.text(l10n.signInCancelledTrialNotStarted), findsNothing);
    expect(find.text(l10n.trialRequiresSignIn), findsNothing);
    expect(find.text(l10n.startFreeTrial), findsOneWidget);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(UpgradePromptSheet)),
    );
    expect(container.read(pendingIdentityActionProvider), isNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'startup nudge never opens a second upgrade sheet over an open one',
    (tester) async {
      _enableLaunchPromptConfig();
      final controller = _dueLaunchPromptController();
      final container = _launchPromptContainer(controller);
      addTearDown(container.dispose);
      final (shellContext, shellRef) = await _pumpShell(tester, container);

      // A resumed trial (or a manual upgrade tap) already shows the paywall.
      unawaited(UpgradeGate.show(shellContext));
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsOneWidget);

      // The delayed startup nudge fires while that sheet is still open.
      unawaited(UpgradeLaunchPrompt.maybeShow(shellContext, shellRef));
      await tester.pumpAndSettle();

      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      // A skipped nudge keeps its cadence for a later launch.
      verifyNever(() => controller.recordLaunchPromptShown());
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'startup nudge opens the sheet again once the earlier one has closed',
    (tester) async {
      _enableLaunchPromptConfig();
      final controller = _dueLaunchPromptController();
      final container = _launchPromptContainer(controller);
      addTearDown(container.dispose);
      final (shellContext, shellRef) = await _pumpShell(tester, container);

      unawaited(UpgradeLaunchPrompt.maybeShow(shellContext, shellRef));
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      verify(() => controller.recordLaunchPromptShown()).called(1);

      Navigator.of(tester.element(find.byType(UpgradePromptSheet))).pop();
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsNothing);

      unawaited(UpgradeLaunchPrompt.maybeShow(shellContext, shellRef));
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      verify(() => controller.recordLaunchPromptShown()).called(1);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'startup nudge stands down while an earlier sheet is pushed but not built',
    (tester) async {
      _enableLaunchPromptConfig();
      final controller = _dueLaunchPromptController();
      final container = _launchPromptContainer(controller);
      addTearDown(container.dispose);
      final (shellContext, shellRef) = await _pumpShell(tester, container);

      // No frame runs between the push and the nudge's checks.
      unawaited(UpgradeGate.show(shellContext));
      unawaited(UpgradeLaunchPrompt.maybeShow(shellContext, shellRef));
      await tester.pumpAndSettle();

      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      verifyNever(() => controller.recordLaunchPromptShown());
      expect(container.read(upgradeSheetPresenceProvider), 1);

      // The pop releases the count; the later dispose does not release twice.
      Navigator.of(tester.element(find.byType(UpgradePromptSheet))).pop();
      await tester.pump();
      expect(container.read(upgradeSheetPresenceProvider), 0);
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsNothing);
      expect(container.read(upgradeSheetPresenceProvider), 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a paywall opening while the nudge checks its cadence keeps the cadence',
    (tester) async {
      _enableLaunchPromptConfig();
      final controller = _dueLaunchPromptController();
      final cadenceCheck = Completer<bool>();
      when(
        () => controller.shouldShowLaunchPrompt(isPro: false),
      ).thenAnswer((_) => cadenceCheck.future);
      final container = _launchPromptContainer(controller);
      addTearDown(container.dispose);
      final presenceAtRecord = <Object?>[];
      when(() => controller.recordLaunchPromptShown()).thenAnswer((_) async {
        presenceAtRecord.add(container.read(upgradeSheetPresenceProvider));
      });
      final (shellContext, shellRef) = await _pumpShell(tester, container);

      unawaited(UpgradeLaunchPrompt.maybeShow(shellContext, shellRef));
      await tester.pump();
      verify(() => controller.shouldShowLaunchPrompt(isPro: false)).called(1);

      // A resumed trial pushes the paywall before the cadence check returns.
      unawaited(UpgradeGate.show(shellContext));
      cadenceCheck.complete(true);
      await tester.pumpAndSettle();

      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      verifyNever(() => controller.recordLaunchPromptShown());

      // Once that sheet has closed, the nudge records only after its push.
      Navigator.of(tester.element(find.byType(UpgradePromptSheet))).pop();
      await tester.pumpAndSettle();
      unawaited(UpgradeLaunchPrompt.maybeShow(shellContext, shellRef));
      await tester.pumpAndSettle();
      expect(find.byType(UpgradePromptSheet), findsOneWidget);
      expect(presenceAtRecord, [1]);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'a paywall sheet stops counting as open when its navigator goes away',
    (tester) async {
      _enableLaunchPromptConfig();
      final controller = _dueLaunchPromptController();
      final container = _launchPromptContainer(controller);
      addTearDown(container.dispose);

      // A built sheet: its route never completes once the navigator is gone.
      final (builtContext, _) = await _pumpShell(tester, container);
      unawaited(UpgradeGate.show(builtContext));
      await tester.pumpAndSettle();
      expect(container.read(upgradeSheetPresenceProvider), 1);
      await tester.pumpWidget(const SizedBox.shrink());
      expect(container.read(upgradeSheetPresenceProvider), 0);

      // A pushed sheet whose navigator goes away before its first build.
      final (pushedContext, _) = await _pumpShell(tester, container);
      unawaited(UpgradeGate.show(pushedContext));
      await tester.pumpWidget(const SizedBox.shrink());
      expect(container.read(upgradeSheetPresenceProvider), 0);
      expect(tester.takeException(), isNull);
    },
  );

  group('recovery after the Guest choice', () {
    setUpAll(() async {
      registerFallbackValue(Uint8List(0));
      SharedPreferences.setMockInitialValues({});
      await Supabase.initialize(
        url: 'http://127.0.0.1:54321',
        publishableKey: 'test.anon.key',
        debug: false,
        authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
      );
    });
    setUp(() => SharedPreferences.setMockInitialValues({}));

    testWidgets('recovery without cloud salt resumes staged setup once', (
      tester,
    ) async {
      final session = _RecoverySession(
        tester,
        kind: PendingIdentityActionKind.enableSync,
        newAccount: true,
        overrides: [
          isAnonymousSyncAccountProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      when(session.settings.getStoredSalt).thenAnswer((_) async => null);
      final resume = session.settings.resumePendingAnonymousEncryptionSetup;
      when(resume).thenAnswer((_) async => true);
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 2));
      verifyInOrder([
        session.settings.getStoredSalt,
        session.stageRecoveredSetup,
        resume,
      ]);
      verifyNever(resume);
      await session.close();
    });

    testWidgets('second device stages the words until Guest confirmation', (
      tester,
    ) async {
      final session = _RecoverySession(
        tester,
        kind: PendingIdentityActionKind.enableSync,
        newAccount: true,
        overrides: [
          isAnonymousSyncAccountProvider.overrideWithValue(true),
          syncAccessProvider.overrideWithValue(true),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      when(
        session.settings.getCloudAccountState,
      ).thenAnswer((_) async => SyncCloudAccountState.setupRequired);
      final resume = session.settings.resumePendingAnonymousEncryptionSetup;
      when(resume).thenAnswer((_) async => true);
      session.detect = () async => _importedGuest;
      await session.open(confirmed: false);
      await session.expectNoPromptFor(const Duration(seconds: 1));
      expect(find.text('Sync imported data?'), findsOneWidget);
      verifyNever(resume);
      await tester.tap(find.text('Keep Local'));
      await session.expectNoPromptFor(const Duration(seconds: 1));
      verify(session.stageRecoveredSetup).called(1);
      session.expectPhase('recovery_key_staged', failed: false);
      verifyNever(resume);
      await session.confirmSync();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      verify(resume).called(1);
      await session.close();
    });

    for (final proLater in [false, true]) {
      testWidgets(
        'new account waits for Guest consent and Pro, later=$proLater',
        (tester) async {
          final access = StateProvider<bool>((_) => !proLater);
          final session = _RecoverySession(
            tester,
            newAccount: true,
            overrides: [
              isAnonymousSyncAccountProvider.overrideWithValue(true),
              syncAccessProvider.overrideWith((ref) => ref.watch(access)),
              isOnlineProvider.overrideWithValue(true),
            ],
          );
          final container = session.container;
          final resume = session.settings.resumePendingAnonymousEncryptionSetup;
          when(resume).thenAnswer((_) async => true);
          if (!proLater) {
            final action = _guestAction(PendingIdentityActionKind.enableSync);
            container
                .read(pendingIdentityActionProvider.notifier)
                .record(action.withAnonymousAccountEmail(_recoveryEmail));
          }
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('account'));
          // The import gate starts clear while the Guest decision is open.
          await session.confirmSync();
          final detection = Completer<LegacyGuestWorkspaceDetection>();
          session.detect = () => detection.future;
          await session.showShell();
          await session.expectNoPromptFor(const Duration(seconds: 1));
          verifyNever(resume);
          await container
              .read(localDataSyncConfirmationProvider.notifier)
              .requireConfirmation(container.read(localDataIdentityProvider));
          detection.complete(_importedGuest);
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(find.text('Sync imported data?'), findsOneWidget);
          verifyNever(resume);
          await tester.tap(find.text('Keep Local'));
          await session.expectNoPromptFor(const Duration(seconds: 1));
          verifyNever(resume);
          await session.confirmSync();
          await session.expectNoPromptFor(const Duration(seconds: 1));
          if (proLater) {
            verifyNever(resume);
            container.read(access.notifier).state = true;
            await session.expectNoPromptFor(const Duration(seconds: 1));
          }
          verify(resume).called(1);
          await session.close();
        },
      );
    }
    testWidgets(
      'Sync Now after Keep Local installs the key and syncs without restart',
      (tester) async {
        final identity = LocalDataIdentity.authenticated('fixture-user');
        late final StagedAnonymousAccount fixture;
        fixture = StagedAnonymousAccount(
          syncChosen: false,
          overrides: [
            isSyncReadyProvider.overrideWithValue(false),
            isAnonymousSyncAccountProvider.overrideWithValue(true),
            syncUnlockStateProvider.overrideWith(
              (_) => const SyncUnlockState.setupRequired(),
            ),
            syncUnlockEnablementProvider.overrideWith(
              (_) async => SyncUnlockEnablement.unset,
            ),
            isOnlineProvider.overrideWithValue(true),
            syncAccessProvider.overrideWithValue(true),
            pendingIdentityAuthenticatedUserIdProvider.overrideWithValue(
              identity.userId,
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async => _importedGuest,
            ),
            legacyGuestWorkspaceOwnedMirrorResumerProvider.overrideWithValue(
              () async => const LegacyGuestSyncConfirmationResult(
                outcome:
                    LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
                enqueuedCount: 0,
              ),
            ),
            legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(
              () async {
                await fixture.container
                    .read(localDataSyncConfirmationProvider.notifier)
                    .confirm(identity);
                return _mirrorConfirmed;
              },
            ),
          ],
        );
        final container = fixture.container;
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(identity);
        final auth = fixture.auth;
        when(auth.getStoredSalt).thenAnswer((_) async => null);
        when(
          () => auth.storeEncryptionIdentity(
            operation: fixture.operation,
            salt: any(named: 'salt'),
            verifierCiphertext: any(named: 'verifierCiphertext'),
            verifierNonce: any(named: 'verifierNonce'),
          ),
        ).thenAnswer((_) async => null);
        await tester.pumpWidget(
          _app(
            container,
            PendingIdentityActionResumer(
              child: LegacyGuestWorkspaceOffer(
                child: Scaffold(
                  body: Consumer(
                    builder: (context, ref, _) => TextButton(
                      onPressed: () => showLegacyGuestWorkspaceDetails(
                        context: context,
                        ref: ref,
                        detection: _importedGuest,
                      ),
                      child: const Text('Guest details'),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Keep Local'));
        await tester.pumpAndSettle();
        expect(
          container.read(localDataSyncConfirmationProvider).isRequired,
          isTrue,
        );
        verifyNever(auth.getStoredSalt);
        verifyNever(fixture.sync.sync);
        await tester.tap(find.text('Guest details'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Sync Now'));
        await tester.pumpAndSettle();
        expect(
          container.read(localDataSyncConfirmationProvider).isRequired,
          isFalse,
        );
        expect(fixture.encryption.password, isNotNull);
        expect(await auth.readSyncEnabledRaw(), 'true');
        verify(fixture.storage.deletePendingAnonymousAccountSetup).called(1);
        verify(fixture.sync.sync).called(1);
        await tester.pumpWidget(const SizedBox.shrink());
      },
    );

    for (final ready in [true, false]) {
      testWidgets(
        'automatic Guest import asks before 12-word sync, ready=$ready',
        (tester) async {
          final auth = MockSyncAuthService()
            ..stubEncryptionIdentityOperation(owner: 'account');
          when(() => auth.userId).thenReturn('account');
          late final _RecoverySession session;
          session = _RecoverySession(
            tester,
            newAccount: true,
            ready: ready,
            overrides: [
              syncAuthProvider.overrideWithValue(auth),
              isAnonymousSyncAccountProvider.overrideWithValue(true),
              syncAccessProvider.overrideWithValue(true),
              isOnlineProvider.overrideWithValue(true),
              legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(
                () async {
                  await session.confirmSync();
                  return _mirrorConfirmed;
                },
              ),
            ],
          );
          final container = session.container;
          final resume = session.settings.resumePendingAnonymousEncryptionSetup;
          when(resume).thenAnswer((_) async => true);
          final action = _guestAction(PendingIdentityActionKind.enableSync);
          container
              .read(pendingIdentityActionProvider.notifier)
              .record(action.withAnonymousAccountEmail(_recoveryEmail));
          final identity = LocalDataIdentity.authenticated('account');
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(identity);
          await session.confirmSync();
          final mirroring = Completer<LegacyGuestSyncConfirmationResult>();
          session
            ..detect = (() async => _importableGuest)
            ..importGuest = () async {
              await container
                  .read(localDataSyncConfirmationProvider.notifier)
                  .requireConfirmation(identity);
              session.detect = () async => _automaticallyImportedGuest;
              return const LegacyGuestImportResult(
                outcome:
                    LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
              );
            }
            ..mirror = () => mirroring.future;
          await session.showShell();
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(session.importCalls, 1);
          expect(session.mirrorCalls, 1);
          expect(find.text('Sync imported data?'), findsNothing);
          verifyNever(resume);
          mirroring.complete(
            const LegacyGuestSyncConfirmationResult(
              outcome: LegacyGuestSyncConfirmationOutcome.remoteTargetConflict,
              enqueuedCount: 0,
            ),
          );
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(find.text('Sync imported data?'), findsOneWidget);
          verifyNever(resume);
          await tester.tap(find.text('Sync Now'));
          await session.expectNoPromptFor(const Duration(seconds: 1));
          verifyInOrder([() => session.settings.setSyncEnabled(true), resume]);
          expect(session.backgroundStarts, ready ? 1 : 0);
          await session.close();
        },
      );
    }
    for (final early in [true, false]) {
      testWidgets(
        'failed import confirmation asks again on reconnect, early=$early',
        (tester) async {
          final request = Completer<LegacyGuestSyncConfirmationResult>();
          final online = StateProvider<bool>((_) => true);
          late final _RecoverySession session;
          session = _RecoverySession(
            tester,
            newAccount: true,
            overrides: [
              isAnonymousSyncAccountProvider.overrideWithValue(true),
              syncAccessProvider.overrideWithValue(true),
              isOnlineProvider.overrideWith((ref) => ref.watch(online)),
              legacyGuestWorkspaceSyncConfirmerProvider.overrideWithValue(
                () async {
                  session.container.read(online.notifier).state = false;
                  return request.future;
                },
              ),
            ],
          );
          final container = session.container;
          final resume = session.settings.resumePendingAnonymousEncryptionSetup;
          when(resume).thenAnswer((_) async => true);
          container
              .read(localDataIdentityProvider.notifier)
              .setForTesting(LocalDataIdentity.authenticated('account'));
          session.detect = () async => _automaticallyImportedGuest;
          await session.showShell();
          await session.expectNoPromptFor(const Duration(seconds: 1));
          await tester.tap(find.text('Sync Now'));
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(find.text('Sync imported data?'), findsNothing);
          if (early) {
            container.read(online.notifier).state = true;
            await tester.pump();
          }
          request.completeError(StateError('connection lost'));
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(
            session.lines.where(
              (line) => line.contains(
                'event=${LogEvents.settingsLegacyGuestWorkspacePromptDegraded.id}',
              ),
            ),
            hasLength(1),
          );
          if (!early) {
            expect(find.text('Sync imported data?'), findsNothing);
            container.read(online.notifier).state = true;
          }
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(find.text('Sync imported data?'), findsOneWidget);
          await tester.tap(find.text('Keep Local'));
          await session.expectNoPromptFor(const Duration(seconds: 1));
          container.read(online.notifier).state = false;
          await tester.pump();
          container.read(online.notifier).state = true;
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(find.text('Sync imported data?'), findsNothing);
          verifyNever(resume);
          await session.close();
        },
      );
    }
    testWidgets('automatic import waits for Pro and respects Keep Local', (
      tester,
    ) async {
      final pro = StateProvider<bool>((_) => false);
      final session = _RecoverySession(
        tester,
        newAccount: true,
        overrides: [
          isAnonymousSyncAccountProvider.overrideWithValue(true),
          syncAccessProvider.overrideWith((ref) => ref.watch(pro)),
          isOnlineProvider.overrideWithValue(true),
        ],
      );
      final container = session.container;
      final resume = session.settings.resumePendingAnonymousEncryptionSetup;
      when(resume).thenAnswer((_) async => true);
      container
          .read(localDataIdentityProvider.notifier)
          .setForTesting(LocalDataIdentity.authenticated('account'));
      session.detect = () async => _automaticallyImportedGuest;
      await session.showShell();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      expect(find.text('Sync imported data?'), findsNothing);
      container.read(pro.notifier).state = true;
      await session.expectNoPromptFor(const Duration(seconds: 1));
      expect(find.text('Sync imported data?'), findsOneWidget);
      await tester.tap(find.text('Keep Local'));
      await session.expectNoPromptFor(const Duration(seconds: 1));
      expect(find.text('Sync imported data?'), findsNothing);
      expect(
        container.read(localDataSyncConfirmationProvider).isRequired,
        isTrue,
      );
      verifyNever(resume);
      await session.close();
    });

    for (final (handoff, lateFailure) in [
      (false, false),
      (true, false),
      (false, true),
      (true, true),
    ]) {
      testWidgets('setup reconnect handoff=$handoff late=$lateFailure', (
        tester,
      ) async {
        final online = StateProvider<bool>((_) => true);
        final pro = StateProvider<bool>((_) => handoff);
        final session = _RecoverySession(
          tester,
          newAccount: true,
          overrides: [
            isAnonymousSyncAccountProvider.overrideWithValue(true),
            isOnlineProvider.overrideWith((ref) => ref.watch(online)),
            syncAccessProvider.overrideWith((ref) => ref.watch(pro)),
            // Exercise the claimed handoff without opening the recovery route.
            pendingIdentityActionContinuationProvider.overrideWithValue((
              _,
              ref,
              _,
            ) async {
              await ref
                  .read(settingsSyncControllerProvider)
                  .resumePendingAnonymousEncryptionSetup();
            }),
          ],
        );
        final container = session.container;
        var attempts = 0;
        final first = Completer<bool>();
        Future<bool>? active;
        when(
          () => session.settings.activeAnonymousSetup,
        ).thenAnswer((_) => active);
        when(session.settings.resumePendingAnonymousEncryptionSetup).thenAnswer(
          (_) => active ??=
              (++attempts == 1
                      ? first.future
                      : Future<bool>.error(StateError('server timeout')))
                  .whenComplete(() => active = null),
        );
        if (handoff) {
          final action = _guestAction(PendingIdentityActionKind.enableSync);
          container
              .read(pendingIdentityActionProvider.notifier)
              .record(action.withAnonymousAccountEmail(_recoveryEmail));
        }
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated('account'));
        await session.confirmSync();
        await session.showShell();
        await session.expectNoPromptFor(const Duration(seconds: 1));
        if (!handoff) {
          expect(attempts, 0);
          container.read(pro.notifier).state = true;
        }
        await session.expectNoPromptFor(const Duration(seconds: 2));
        expect(attempts, 1);
        if (!lateFailure) {
          first.completeError(StateError('connection lost'));
          await session.expectNoPromptFor(const Duration(seconds: 1));
          expect(attempts, 1);
        }
        container.read(online.notifier).state = false;
        await session.expectNoPromptFor(const Duration(seconds: 1));
        expect(attempts, 1);
        container.read(online.notifier).state = true;
        await session.expectNoPromptFor(const Duration(seconds: 2));
        if (lateFailure) {
          expect(attempts, 1);
          first.completeError(StateError('connection lost'));
          await session.expectNoPromptFor(const Duration(seconds: 2));
        }
        expect(attempts, 2);
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.resumed,
        );
        await session.expectNoPromptFor(const Duration(seconds: 2));
        expect(attempts, 3);
        await session.close();
      });
    }

    testWidgets(
      'waits for the import and the mirror across a shell replacement',
      (tester) async {
        final session = _RecoverySession(tester);
        final importing = Completer<LegacyGuestImportResult>();
        final mirroring = Completer<LegacyGuestSyncConfirmationResult>();
        final cloudState = Completer<SyncCloudAccountState>();
        session
          ..detect = (() async => _importableGuest)
          ..importGuest = (() => importing.future)
          ..mirror = (() => mirroring.future);
        // Only the recovery's own first read is slow.
        var reads = 0;
        when(() => session.settings.getCloudAccountState()).thenAnswer(
          (_) => reads++ == 0
              ? cloudState.future
              : Future.value(SyncCloudAccountState.current),
        );
        await session.open(confirmed: false);

        await session.expectNoPromptFor(const Duration(seconds: 2));
        expect(session.importCalls, 1);
        session.expectWaiting();

        // The import installs the new partition, which replaces the shell.
        session.detect = () async => _automaticallyImportedGuest;
        session.setAccess(LocalDataPartitionAccess.switching);
        await tester.pump();
        importing.complete(
          const LegacyGuestImportResult(
            outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
          ),
        );
        await tester.pump();
        session.container.invalidate(legacyGuestWorkspaceDetectionProvider);
        session.setAccess(LocalDataPartitionAccess.ready);
        await session.expectNoPromptFor(const Duration(seconds: 1));
        expect(session.mirrorCalls, 1);
        session.expectWaiting();

        // A rebuild during the mirror wait must not settle the choice.
        session.container.invalidate(legacyGuestWorkspaceDetectionProvider);
        await session.expectNoPromptFor(const Duration(seconds: 1));
        expect(session.mirrorCalls, 1);
        session.expectWaiting();

        await session.confirmSync();
        mirroring.complete(_mirrorConfirmed);
        await session.expectNoPromptFor(const Duration(milliseconds: 1750));
        verify(() => session.settings.getCloudAccountState()).called(1);
        session.expectNoAttempt();
        expect(
          session.container
              .read(syncUnlockPromptCoordinatorProvider)
              .suppressionCount,
          1,
        );

        cloudState.complete(SyncCloudAccountState.current);
        await session.expectNoPromptFor(const Duration(milliseconds: 1750));
        verify(
          () => session.settings.stageEncryptionCandidate(
            _recoveryPassword,
            any(),
          ),
        ).called(1);
        expect(session.container.read(_recoveryKeyReadyProvider), isTrue);
        session.expectPhase('recovery_key_installed', failed: false);
        await session.expectContinuedOnce();
      },
    );

    testWidgets('a refused mirror keeps sync blocked and spends no attempt', (
      tester,
    ) async {
      final session = _RecoverySession(tester)
        ..detect = (() async => _importedGuest);
      // The real guard refuses every remote read until sync is confirmed.
      when(() => session.settings.getCloudAccountState()).thenAnswer(
        (_) async => throw const SyncOwnershipException(
          SyncOwnershipFailure.explicitConfirmationRequired,
        ),
      );
      await session.open(confirmed: false);
      await tester.pumpAndSettle();
      expect(find.text('Sync imported data?'), findsOneWidget);
      session.expectWaiting();

      await tester.tap(find.text('Keep Local'));
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));

      verify(() => session.settings.getCloudAccountState()).called(1);
      session.expectNoAttempt();
      expect(
        session.container.read(localDataSyncConfirmationProvider).isRequired,
        isTrue,
      );
      expect(
        session.failures.single,
        contains('errorRuntimeType=ApplicationError'),
      );
      await session.expectContinuedOnce();
    });

    testWidgets('a finished detection error settles the action unused', (
      tester,
    ) async {
      final session = _RecoverySession(tester)
        ..detect = (() async => throw StateError('private-detection-error'));
      await session.open();
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));

      session.expectPhase('recovery_key_guest_choice_failed', failed: true);
      verifyNever(() => session.settings.getCloudAccountState());
      session.expectNoAttempt();
      expect(session.lines.join(), isNot(contains('private-detection-error')));
      await session.expectContinuedOnce();
    });

    testWidgets('a detection still being retried is not an error', (
      tester,
    ) async {
      final session = _RecoverySession(tester)
        ..detect = (() async => throw Exception('busy'));
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      session.expectWaiting();
      expect(session.failures, isEmpty);

      session.detect = () async => _emptyGuest;
      await session.expectNoPromptFor(const Duration(seconds: 4));
      session.expectPhase('recovery_key_installed', failed: false);
      await session.expectContinuedOnce();
    });

    testWidgets('a failed import waits for the choice on its screen', (
      tester,
    ) async {
      final session = _RecoverySession(tester)
        ..detect = (() async => _importableGuest)
        ..importGuest = (() => throw StateError('import failed'));
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 2));
      expect(session.importCalls, 1);
      session.expectWaiting();

      session.importGuest = () async {
        session.detect = () async => _automaticallyImportedGuest;
        return const LegacyGuestImportResult(
          outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
        );
      };
      await tester.tap(find.byKey(const ValueKey('legacy-guest-import-retry')));
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));
      expect(session.importCalls, 2);
      session.expectPhase('recovery_key_installed', failed: false);
      await session.expectContinuedOnce();
    });

    for (final attemptsSpent in const [1, 2]) {
      testWidgets('Keep separate after $attemptsSpent failed import attempts '
          'continues once', (tester) async {
        final attemptsKey = localDataPreferenceKey(
          LocalDataIdentity.authenticated('account'),
          'legacy_guest_workspace_automatic_attempt_count_v1',
        );
        SharedPreferences.setMockInitialValues({
          attemptsKey: attemptsSpent - 1,
        });
        final preferences = await SharedPreferences.getInstance();
        final session = _RecoverySession(
          tester,
          overrides: [
            syncIdentityGuardProvider.overrideWith(
              (ref) => SyncIdentityGuard.forPartition(
                ref,
                currentSupabaseUserId: () => 'account',
              ),
            ),
          ],
        );
        Future<LegacyGuestWorkspaceChoice?> storedChoice() => session.container
            .read(legacyGuestWorkspaceServiceProvider)
            .getChoice();
        // Like the real detection: the attempts count whatever the choice is.
        session
          ..detect = () async {
            final choice = await storedChoice();
            final exhausted = preferences.getInt(attemptsKey)! >= 2;
            return LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 7,
              targetIsEmpty: true,
              choice: choice,
              automaticImportEligible: choice == null && !exhausted,
              automaticImportAttemptsExhausted: exhausted,
              automaticImportAttemptsExhaustedOnCurrentVersion: exhausted,
            );
          }
          ..importGuest = () async {
            await preferences.setInt(attemptsKey, attemptsSpent);
            throw StateError('import failed');
          };
        await session.open();
        await session.expectNoPromptFor(const Duration(seconds: 2));
        expect(session.importCalls, 1);
        expect(preferences.getInt(attemptsKey), attemptsSpent);
        session.expectWaiting();

        final keepSeparate = find.byKey(
          const ValueKey('legacy-guest-import-keep-separate'),
        );
        await tester.tap(keepSeparate);
        await session.expectNoPromptFor(const Duration(milliseconds: 1750));

        expect(await storedChoice(), LegacyGuestWorkspaceChoice.keepGuestOnly);
        expect(keepSeparate, findsNothing);
        expect(session.importCalls, 1);
        session.expectPhase('recovery_key_installed', failed: false);
        await session.expectContinuedOnce();
      });
    }

    for (final laterRead in const [false, true]) {
      testWidgets(
        'Keep separate holds when the next read fails, later read=$laterRead',
        (tester) async {
          final session = _RecoverySession(
            tester,
            overrides: [
              syncIdentityGuardProvider.overrideWith(
                (ref) => SyncIdentityGuard.forPartition(
                  ref,
                  currentSupabaseUserId: () => 'account',
                ),
              ),
            ],
          );
          Future<LegacyGuestWorkspaceChoice?> storedChoice() => session
              .container
              .read(legacyGuestWorkspaceServiceProvider)
              .getChoice();
          const exhausted = LegacyGuestWorkspaceDetection(
            hasLegacyData: true,
            rowCount: 7,
            targetIsEmpty: true,
            choice: null,
            automaticImportAttemptsExhausted: true,
            automaticImportAttemptsExhaustedOnCurrentVersion: true,
          );
          session.detect = () async => await storedChoice() == null
              ? exhausted
              : throw StateError('detection failed');
          await session.open();
          await session.expectNoPromptFor(const Duration(seconds: 1));
          session.expectWaiting();

          final keepSeparate = find.byKey(
            const ValueKey('legacy-guest-import-keep-separate'),
          );
          await tester.tap(keepSeparate);
          await session.expectNoPromptFor(const Duration(milliseconds: 1750));

          expect(
            await storedChoice(),
            LegacyGuestWorkspaceChoice.keepGuestOnly,
          );
          expect(keepSeparate, findsNothing);
          session.expectPhase('recovery_key_installed', failed: false);
          expect(session.importCalls, 0);
          verify(
            () => session.settings.stageEncryptionCandidate(any(), any()),
          ).called(1);

          if (laterRead) {
            // The saved answer only bridges the error; a good read decides
            // again.
            for (final (read, card) in [
              (exhausted, findsOneWidget),
              (_emptyGuest, findsNothing),
            ]) {
              session.detect = () async => read;
              session.container.invalidate(
                legacyGuestWorkspaceDetectionProvider,
              );
              await session.expectNoPromptFor(const Duration(seconds: 1));
              expect(keepSeparate, card);
            }
          }
          await session.expectContinuedOnce();
        },
      );
    }

    testWidgets('Keep separate in the dialog holds when the next read fails', (
      tester,
    ) async {
      final session = _RecoverySession(
        tester,
        overrides: [
          syncIdentityGuardProvider.overrideWith(
            (ref) => SyncIdentityGuard.forPartition(
              ref,
              currentSupabaseUserId: () => 'account',
            ),
          ),
        ],
      );
      Future<LegacyGuestWorkspaceChoice?> storedChoice() => session.container
          .read(legacyGuestWorkspaceServiceProvider)
          .getChoice();
      session.detect = () async => await storedChoice() == null
          ? const LegacyGuestWorkspaceDetection(
              hasLegacyData: true,
              rowCount: 7,
              targetIsEmpty: true,
              choice: null,
            )
          : throw StateError('detection failed');
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      session.expectWaiting();

      final keepSeparate = find.text(
        AppLocalizationsEn().legacyGuestWorkspaceKeepSeparate,
      );
      await tester.tap(keepSeparate);
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));

      expect(await storedChoice(), LegacyGuestWorkspaceChoice.keepGuestOnly);
      expect(keepSeparate, findsNothing);
      session.expectPhase('recovery_key_installed', failed: false);
      expect(session.importCalls, 0);
      verify(
        () => session.settings.stageEncryptionCandidate(any(), any()),
      ).called(1);
      await session.expectContinuedOnce();
    });

    testWidgets('a manual unlock still opens while the recovery waits', (
      tester,
    ) async {
      final mirroring = Completer<LegacyGuestSyncConfirmationResult>();
      final session = _RecoverySession(tester)
        ..detect = (() async => _importedGuest)
        ..mirror = (() => mirroring.future);
      await session.open(confirmed: false);
      await session.expectNoPromptFor(const Duration(seconds: 1));
      session.expectWaiting();

      await tester.tap(find.text('unlock manually'));
      await tester.pumpAndSettle();
      expect(find.byType(SyncPassphraseDialog), findsOneWidget);
      await tester.tap(find.text(AppLocalizationsEn().cancel));
      await tester.pumpAndSettle();
      session.expectWaiting();

      await session.confirmSync();
      mirroring.complete(_mirrorConfirmed);
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));
      session.expectPhase('recovery_key_installed', failed: false);
      await session.expectContinuedOnce();
    });

    testWidgets('another prompt reservation keeps its owner', (tester) async {
      final session = _RecoverySession(tester);
      final reservation = session.container.read(
        passphrasePromptReservationProvider,
      );
      final other = reservation.owner = Object();
      await session.open();
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));
      session.expectPhase('recovery_key_installed', failed: false);
      expect(reservation.owner, same(other));
      reservation.release(other);
      await tester.pump();
      await session.expectContinuedOnce();
    });

    testWidgets('closing the shell mid-attempt leaves nothing held', (
      tester,
    ) async {
      final session = _RecoverySession(tester);
      final cloudState = Completer<SyncCloudAccountState>();
      when(
        () => session.settings.getCloudAccountState(),
      ).thenAnswer((_) => cloudState.future);
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      verify(() => session.settings.getCloudAccountState()).called(1);

      session.setAccess(LocalDataPartitionAccess.switching);
      await tester.pump();
      session.expectNothingHeld();
      expect(session.action.hasRecoveryCredentials, isFalse);
      cloudState.complete(SyncCloudAccountState.current);
      await tester.pump();
      session.expectNoAttempt();
      expect(session.failures, isEmpty);
      verifyNever(() => session.subscription.purchase(_yearlyPackage));

      session.container
          .read(pendingIdentityActionProvider.notifier)
          .record(_guestAction(session.kind));
      session.setAccess(LocalDataPartitionAccess.ready);
      await session.expectNoPromptFor(const Duration(seconds: 1));
      session.expectNoAttempt();
      await session.expectContinuedOnce(thenPrompts: true);
    });

    testWidgets('an undo after the claim changes nothing', (tester) async {
      final session = _RecoverySession(tester);
      final cloudState = Completer<SyncCloudAccountState>();
      when(
        () => session.settings.getCloudAccountState(),
      ).thenAnswer((_) => cloudState.future);
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      final container = session.container;
      final owner = container.read(passphrasePromptReservationProvider).owner;
      expect(owner, isNotNull);

      container
          .read(pendingIdentityActionProvider.notifier)
          .undoRecoveryHandoff(session.action);
      await tester.pump();
      expect(container.read(pendingIdentityActionProvider), isNull);
      expect(
        container.read(syncUnlockPromptCoordinatorProvider).suppressionCount,
        1,
      );
      expect(
        container.read(passphrasePromptReservationProvider).owner,
        same(owner),
      );

      cloudState.complete(SyncCloudAccountState.current);
      await session.expectNoPromptFor(const Duration(milliseconds: 1750));
      session.expectPhase('recovery_key_installed', failed: false);
      await session.expectContinuedOnce();
    });

    testWidgets('a hold released before the claim leaves prompts free', (
      tester,
    ) async {
      final detection = Completer<LegacyGuestWorkspaceDetection>();
      final session = _RecoverySession(tester)..detect = () => detection.future;
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      session.expectWaiting();

      // The Guest choice and the clear land before the next frame.
      detection.complete(_emptyGuest);
      session.action.clearRecoveryCredentials();
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      session.expectNothingHeld();
      session.expectNoAttempt();
      await session.expectContinuedOnce(thenPrompts: true);
    });

    testWidgets('a superseding action ends the wait and runs alone', (
      tester,
    ) async {
      final session = _RecoverySession(tester)
        ..detect = (() => Completer<LegacyGuestWorkspaceDetection>().future);
      await session.open();
      await session.expectNoPromptFor(const Duration(seconds: 1));
      session.expectWaiting();

      session.container
          .read(pendingIdentityActionProvider.notifier)
          .record(_guestAction(session.kind));
      await session.expectNoPromptFor(const Duration(seconds: 1));
      verifyNever(() => session.settings.getCloudAccountState());
      session.expectNoAttempt();
      await session.expectContinuedOnce();
    });

    testWidgets('a failed API-key move clears the recovered key unused', (
      tester,
    ) async {
      final repository = _StorageApiKeyRepository(
        SecureStorageService(
          localDataIdentity: LocalDataIdentity.authenticated('account'),
        ),
        failSaves: true,
      );
      final session = _RecoverySession(
        tester,
        overrides: [apiKeyRepositoryProvider.overrideWithValue(repository)],
      );
      await session.open(stagedApiKey: 'recovery-api-key-fixture');
      for (var i = 0; i < 8; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }

      expect(repository.saveCount, 1);
      expect(session.action.hasRecoveryCredentials, isFalse);
      verifyNever(() => session.settings.getCloudAccountState());
      session.expectNoAttempt();
      expect(
        find.text(AppLocalizationsEn().pendingIdentityApiKeyMoveFailed),
        findsOneWidget,
      );
      // Nothing continues, so the ordinary prompt gets its normal turn.
      await session.expectOnePromptThenCancel();
      session.expectNothingHeld();
      verifyNever(() => session.subscription.purchase(_yearlyPackage));
      await session.close();
    });

    final outcomes =
        <
          ({
            String name,
            String? phase,
            bool failed,
            int attempts,
            void Function(_RecoverySession session) stub,
          })
        >[
          (
            name: 'a key that is already loaded',
            phase: 'recovery_key_already_present',
            failed: false,
            attempts: 0,
            stub: (session) {
              session.container.read(_recoveryKeyReadyProvider.notifier).state =
                  true;
            },
          ),
          (
            name: 'an account without a salt',
            phase: 'recovery_key_staged',
            failed: false,
            attempts: 0,
            stub: (session) => when(
              () => session.settings.getStoredSalt(),
            ).thenAnswer((_) async => null),
          ),
          (
            name: 'a wiped account',
            phase: 'recovery_key_not_applicable',
            failed: false,
            attempts: 0,
            stub: (session) => when(
              () => session.settings.getCloudAccountState(),
            ).thenAnswer((_) async => SyncCloudAccountState.accountWiped),
          ),
          (
            name: 'a different server salt',
            phase: 'recovery_key_identity_differs',
            failed: true,
            attempts: 0,
            stub: (session) => when(
              () => session.settings.getStoredSalt(),
            ).thenAnswer((_) async => Uint8List(16)),
          ),
          (
            name: 'a rotated generation',
            phase: 'recovery_key_reconciliation_required',
            failed: false,
            attempts: 1,
            stub: (session) {
              when(() => session.settings.getCloudAccountState()).thenAnswer(
                (_) async => SyncCloudAccountState.reauthenticationRequired,
              );
              when(
                () => session.settings.readGenerationReauthenticationIdentity(),
              ).thenAnswer(
                (_) async => SettingsGenerationReauthentication(
                  salt: Uint8List.fromList(_recoverySalt),
                  fromGeneration: 1,
                  toGeneration: 2,
                ),
              );
            },
          ),
          (
            name: 'a wrong passphrase',
            phase: 'recovery_key_wrong',
            failed: true,
            attempts: 1,
            stub: (session) => when(
              () => session.settings.verifyPassphrase(),
            ).thenAnswer((_) async => false),
          ),
          (
            name: 'a locked-out account',
            phase: 'recovery_key_locked',
            failed: true,
            attempts: 0,
            stub: (session) => when(
              () => session.settings.isLockedOut(),
            ).thenAnswer((_) async => true),
          ),
          (
            name: 'an unlock that throws',
            phase: null,
            failed: true,
            attempts: 0,
            stub: (session) => when(
              () => session.settings.isLockedOut(),
            ).thenAnswer((_) async => throw StateError(_recoveryPassword)),
          ),
        ];
    for (final outcome in outcomes) {
      testWidgets('${outcome.name} still reaches the purchase once', (
        tester,
      ) async {
        final session = _RecoverySession(
          tester,
          kind: outcome.phase == null
              ? PendingIdentityActionKind.purchase
              : PendingIdentityActionKind.startTrial,
        );
        outcome.stub(session);
        await session.open();
        await session.expectNoPromptFor(const Duration(milliseconds: 1750));

        if (outcome.phase case final phase?) {
          session.expectPhase(phase, failed: outcome.failed);
        } else {
          expect(
            session.failures.single,
            allOf(
              contains('errorCode=pending_identity_action_resume_failed'),
              contains('errorRuntimeType=StateError'),
            ),
          );
        }
        expect(session.lines.join(), isNot(contains('recovery_key_installed')));
        if (outcome.attempts == 0) {
          session.expectNoAttempt();
        } else {
          verify(
            () => session.settings.stageEncryptionCandidate(any(), any()),
          ).called(outcome.attempts);
        }
        await session.expectContinuedOnce(
          thenPrompts: !session.container.read(_recoveryKeyReadyProvider),
        );
      });
    }

    for (final kind in const [
      PendingIdentityActionKind.purchase,
      PendingIdentityActionKind.restorePurchases,
    ]) {
      testWidgets('another signed-in account gets nothing of a ${kind.name}', (
        tester,
      ) async {
        final repository = _StorageApiKeyRepository(
          SecureStorageService(
            localDataIdentity: LocalDataIdentity.authenticated('account'),
          ),
        );
        final session = _RecoverySession(
          tester,
          kind: kind,
          email: 'other@anon.unboundchat.app',
          overrides: [
            apiKeyRepositoryProvider.overrideWithValue(repository),
            modelsNotifierProvider.overrideWith(_IdleModels.new),
          ],
        );
        await session.open(stagedApiKey: 'recovery-api-key-fixture');
        // Nothing continues, so the ordinary prompt gets its normal turn.
        await session.expectOnePromptThenCancel();

        session.expectPhase('recovery_key_account_mismatch', failed: true);
        expect(repository.saveCount, 0);
        expect(session.action.hasInFlightApiKey, isFalse);
        expect(session.action.hasRecoveryCredentials, isFalse);
        expect(session.container.read(pendingIdentityActionProvider), isNull);
        expect(session.container.read(resumingIdentityActionProvider), isNull);
        expect(find.byType(UpgradePromptSheet), findsNothing);
        verifyNever(() => session.settings.getCloudAccountState());
        session.expectNoAttempt();
        session.expectNothingHeld();
        await session.close();
      });
    }
  });
}
