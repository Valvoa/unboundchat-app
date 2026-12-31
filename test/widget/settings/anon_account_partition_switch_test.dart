// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/anon_account_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/anon_email_display_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/legacy_guest_workspace_offer.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_passphrase_dialog.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';
import 'package:unboundchat/services/local_data/legacy_guest_workspace_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/pending_identity_action_resumer.dart';
import 'package:unboundchat/shared/widgets/upgrade_prompt_sheet.dart';

final _authenticatedUserIdProvider = StateProvider<String?>((_) => null);

final class _MockAnonCredentialService extends Mock
    implements AnonCredentialService {}

final class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

final class _MockSyncAuthService extends Mock implements SyncAuthService {}

Future<void> _installSetupAuthority(
  _MockSyncAuthService mock,
  WidgetTester tester,
) async {
  late final SupabaseClient client;
  late final SyncAuthService authorityOwner;
  await tester.runAsync(() async {
    // SDK-owned isolate initialization belongs to real async, not the widget
    // fake clock. The real opaque auth/session authority remains under test.
    client = SupabaseClient(
      'https://setup.invalid',
      'synthetic-fixture',
      authOptions: const AuthClientOptions(autoRefreshToken: false),
    );
    authorityOwner = SyncAuthService(supabaseClient: client);
    await Future<void>.delayed(Duration.zero);
  });
  when(
    () => mock.captureAnonymousSetupAuthority(),
  ).thenAnswer((_) => authorityOwner.captureAnonymousSetupAuthority());
  addTearDown(() async {
    await tester.runAsync(() async {
      debugPrint('anonymous fixture: auth owner close started');
      await authorityOwner.dispose();
      debugPrint('anonymous fixture: auth owner close settled');
      await client.dispose();
      debugPrint('anonymous fixture: SDK close settled');
    });
  });
}

final class _MockSyncQueueManager extends Mock implements SyncQueueManager {}

final class _FixedCreationNotifier extends AnonAccountCreationNotifier {
  @override
  AnonAccountCreationState build() {
    return const AnonAccountCreationState(phrase: _phrase);
  }

  @override
  void generatePhrase() {}
}

final class _PartitionBoundaryHarness extends ConsumerWidget {
  const _PartitionBoundaryHarness();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final access = ref.watch(localDataPartitionAccessProvider);
    if (access != LocalDataPartitionAccess.ready) {
      return const Scaffold(body: Text('partition-boundary'));
    }

    final identity = ref.watch(localDataIdentityProvider);
    return PendingIdentityActionResumer(
      child: identity.isGuest
          ? const AnonAccountSetupScreen()
          : Builder(
              builder: (context) {
                final settled = (identity: identity, failed: false);
                GuestChoiceScope.report(context, settled);
                return const Scaffold(body: Text('rebuilt-account-shell'));
              },
            ),
    );
  }
}

const _phrase = [
  'abandon',
  'ability',
  'able',
  'about',
  'above',
  'absent',
  'absorb',
  'abstract',
  'absurd',
  'abuse',
  'access',
  'accident',
];

final _credentials = AnonCredentials(
  email: '00000000-0000-5000-8000-000000000000@anon.unboundchat.app',
  password: 'derived-password-for-test',
  encryptionSalt: Uint8List(16),
  displayId: '00000000',
  accountId: '00000000-0000-5000-8000-000000000000',
);

// Public BIP39 zero-entropy vector, never an account credential.
final _recoveryWords = [...List.filled(11, 'abandon'), 'about'].join(' ');
final _recoveryKeyReadyProvider = StateProvider<bool>((_) => false);
final _signedInUserProvider = StateProvider<User?>((_) => null);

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
  choice: LegacyGuestWorkspaceChoice.automaticImportCompleted,
);
const _importDone = LegacyGuestImportResult(
  outcome: LegacyGuestImportOutcome.importedAwaitingSyncConfirmation,
);

User _user(String id, String email) => User(
  id: id,
  appMetadata: const {},
  userMetadata: const {},
  aud: 'authenticated',
  email: email,
  createdAt: '2026-07-29T12:00:00Z',
);

PendingIdentityAction _guestAction(
  PendingIdentityActionKind kind, {
  Duration age = Duration.zero,
}) => PendingIdentityAction(
  kind: kind,
  requestedFromIdentity: const LocalDataIdentity.guest(),
  requestedAt: DateTime.now().subtract(age),
  packageIdentifier: 'yearly',
);

/// One recovery from the real words screen to the real signed-in shell. The
/// sign-in service, the cloud and the Guest import are stand-ins; every phase
/// shares [container].
final class _RecoveryFlow {
  _RecoveryFlow(this.tester, {bool newAccount = false}) {
    AppLogger.instance.installSessionSink(lines.add);
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async =>
          call.method == 'Clipboard.getData' ? {'text': _recoveryWords} : null,
    );
    addTearDown(() {
      AppLogger.instance.clearSessionSink();
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
    });
    final database = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated('account'),
    );
    addTearDown(database.close);
    final credentialService = _MockAnonCredentialService();
    when(
      () => credentialService.deriveCredentials(any()),
    ).thenAnswer((_) async => _credentials);
    when(
      () => auth.currentUser,
    ).thenAnswer((_) => container.read(_signedInUserProvider));
    answerSignIn(() => signIn.future);
    _stubCloud();
    container = ProviderContainer(
      overrides: [
        databaseProvider.overrideWithValue(database),
        hasAnyApiKeyProvider.overrideWith((_) async => true),
        isSyncReadyProvider.overrideWithValue(false),
        anonCredentialServiceProvider.overrideWithValue(credentialService),
        syncAuthProvider.overrideWithValue(auth),
        isAnonymousSyncAccountProvider.overrideWithValue(true),
        syncAccessProvider.overrideWithValue(false),
        settingsSyncControllerProvider.overrideWithValue(settings),
        syncUnlockControllerProvider.overrideWith(
          (ref) => SyncUnlockController(
            ref.watch(settingsSyncControllerProvider),
            startBackgroundSync: () {},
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
        currentUserProvider.overrideWith(
          (ref) => ref.watch(_signedInUserProvider),
        ),
        pendingIdentityAuthenticatedUserIdProvider.overrideWith(
          (ref) => ref.watch(_authenticatedUserIdProvider),
        ),
        pendingIdentityActionClockProvider.overrideWithValue(
          () => DateTime.now().add(clockOffset),
        ),
        legacyGuestWorkspaceDetectionProvider.overrideWith((_) => detect()),
        legacyGuestWorkspaceAutomaticImporterProvider.overrideWithValue(({
          bool manualRetry = false,
        }) {
          importCalls++;
          return importGuest();
        }),
      ],
    );
    addTearDown(container.dispose);
    container.listen(resumingIdentityActionProvider, (_, next) {
      if (next != null) continued.add(next);
    });
  }

  final WidgetTester tester;
  final auth = _MockSyncAuthService();
  final settings = _MockSettingsSyncController();
  final navigator = GlobalKey<NavigatorState>();
  final lines = <String>[];

  /// Results the words route returned.
  final popped = <bool?>[];

  /// Passphrases and salts tried as the encryption key.
  final attempts = <(String, Uint8List)>[];

  /// Actions the resumer continued after its key step.
  final continued = <PendingIdentityAction>[];
  late final ProviderContainer container;
  final signIn = Completer<SyncAuthResult>();
  Duration clockOffset = Duration.zero;
  int importCalls = 0;
  int promptFrames = 0;

  /// Continuations the caller of [signInThenContinue] ran itself.
  int callerContinued = 0;
  Future<LegacyGuestWorkspaceDetection> Function() detect = () async =>
      _emptyGuest;
  Future<LegacyGuestImportResult> Function() importGuest = () =>
      throw StateError('unexpected import');

  void _stubCloud() {
    when(
      () => settings.getCloudAccountState(),
    ).thenAnswer((_) async => SyncCloudAccountState.current);
    when(
      () => settings.getStoredSalt(),
    ).thenAnswer((_) async => Uint8List.fromList(_credentials.encryptionSalt));
    when(() => settings.isLockedOut()).thenAnswer((_) async => false);
    when(() => settings.stageEncryptionCandidate(any(), any())).thenAnswer((
      call,
    ) async {
      attempts.add((
        call.positionalArguments[0] as String,
        call.positionalArguments[1] as Uint8List,
      ));
    });
    when(() => settings.verifyPassphrase()).thenAnswer((_) async => true);
    when(() => settings.persistVerifiedEncryptionKeys()).thenAnswer((_) async {
      container.read(_recoveryKeyReadyProvider.notifier).state = true;
    });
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

  PendingIdentityAction? get pending =>
      container.read(pendingIdentityActionProvider);
  PendingIdentityActionNotifier get actions =>
      container.read(pendingIdentityActionProvider.notifier);

  Widget _app(Widget home, {GlobalKey<NavigatorState>? navigatorKey}) =>
      MaterialApp(
        key: UniqueKey(),
        navigatorKey: navigatorKey,
        theme: AppTheme.light,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: home,
      );

  Future<bool?> pushWords() async {
    final result = await navigator.currentState!.push<bool>(
      MaterialPageRoute(
        builder: (_) => UncontrolledProviderScope(
          container: container,
          child: const RecoveryPhraseEntryScreen(),
        ),
      ),
    );
    popped.add(result);
    return result;
  }

  /// Opens the words screen in a route that owns the only provider scope: the
  /// screen resets its form in dispose, which Riverpod's debug check rejects
  /// under a scope that is still mounted.
  Future<void> openWords() async {
    await tester.pumpWidget(
      _app(const Scaffold(body: Text('sign-in')), navigatorKey: navigator),
    );
    unawaited(pushWords());
    await tester.pumpAndSettle();
  }

  /// Starts the real [signInThenContinue] for [action], which opens the words.
  /// Its scope is gone in the same event, so the words route has the only one.
  Future<void> openWordsFor(
    PendingIdentityAction action, {
    Future<bool?>? dialog,
  }) async {
    final caller = ValueNotifier(true);
    addTearDown(caller.dispose);
    await tester.pumpWidget(
      _app(
        Scaffold(
          body: ValueListenableBuilder(
            valueListenable: caller,
            builder: (_, present, _) => present
                ? UncontrolledProviderScope(
                    container: container,
                    child: Consumer(
                      builder: (context, ref, _) => TextButton(
                        onPressed: () => unawaited(
                          signInThenContinue(
                            context: context,
                            ref: ref,
                            action: action,
                            showAuthDialog: (_) {
                              final words = pushWords();
                              caller.value = false;
                              return dialog ?? words;
                            },
                            continueAction: () => callerContinued++,
                          ),
                        ),
                        child: const Text('start'),
                      ),
                    ),
                  )
                : const Text('sign-in'),
          ),
        ),
        navigatorKey: navigator,
      ),
    );
    await tester.tap(find.text('start'));
    await tester.pumpAndSettle();
  }

  /// System Back from the words screen while [signIn] runs.
  Future<void> back() async {
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(RecoveryPhraseEntryScreen), findsNothing);
    expect(popped, [null]);
  }

  void answerSignIn(Future<SyncAuthResult> Function() answer) => when(
    () => auth.signInWithEmail(
      email: _credentials.email,
      password: _credentials.password,
    ),
  ).thenAnswer((_) => answer());

  void refuse() =>
      signIn.complete(SyncAuthResult.failure('Invalid login credentials'));

  /// Pastes the words and taps Recover; [signIn] is then under way.
  Future<void> recover() async {
    await tester.tap(find.text('Paste Phrase'));
    await tester.pumpAndSettle();
    final button = find.widgetWithText(
      CtaButton,
      AppLocalizationsEn().recoverAccount,
    );
    await tester.ensureVisible(button);
    await tester.tap(button);
    await tester.pump();
    await tester.pump();
    verify(
      () => auth.signInWithEmail(
        email: _credentials.email,
        password: _credentials.password,
      ),
    ).called(1);
  }

  void setAccess(LocalDataPartitionAccess access) => container
      .read(localDataPartitionAccessProvider.notifier)
      .setAccess(access);

  /// The partition switch replaces the navigator and disposes the screen.
  Future<void> disposeWords() async {
    setAccess(LocalDataPartitionAccess.switching);
    await tester.pumpWidget(_app(const Text('partition-boundary')));
    expect(find.byType(RecoveryPhraseEntryScreen), findsNothing);
  }

  Future<void> useAccount([String id = 'account', String? email]) async {
    final identity = LocalDataIdentity.authenticated(id);
    container.read(localDataIdentityProvider.notifier).setForTesting(identity);
    container.read(_signedInUserProvider.notifier).state = _user(
      id,
      email ?? _credentials.email,
    );
    container.read(_authenticatedUserIdProvider.notifier).state = id;
    await container
        .read(localDataSyncConfirmationProvider.notifier)
        .confirm(identity);
    setAccess(LocalDataPartitionAccess.ready);
  }

  Future<void> mountShell() => tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: _app(
        Consumer(
          builder: (_, ref, _) =>
              ref.watch(localDataPartitionAccessProvider) ==
                  LocalDataPartitionAccess.ready
              ? const PendingIdentityActionResumer(
                  child: LegacyGuestWorkspaceOffer(
                    child: Scaffold(body: Text('account-shell')),
                  ),
                )
              : const Scaffold(body: Text('partition-boundary')),
        ),
      ),
    ),
  );

  void accept() => signIn.complete(
    SyncAuthResult.success(_user('account', _credentials.email)),
  );

  /// Counts the frames that show the ordinary passphrase dialog. The default
  /// passes the prompt host's 750 ms retry plus one second.
  Future<void> watch([
    Duration duration = const Duration(milliseconds: 1750),
  ]) async {
    const frame = Duration(milliseconds: 50);
    for (var at = Duration.zero; at < duration; at += frame) {
      await tester.pump(frame);
      if (find.byType(SyncPassphraseDialog).evaluate().isNotEmpty) {
        promptFrames++;
      }
    }
  }

  void expectNoCloudRead() {
    verifyNever(() => settings.getCloudAccountState());
    expect(attempts, isEmpty);
  }

  void expectNothingHeld() {
    expect(
      container.read(syncUnlockPromptCoordinatorProvider).suppressionCount,
      0,
    );
    expect(container.read(passphrasePromptReservationProvider).owner, isNull);
  }

  void expectInstalledOnce() {
    expect(
      (attempts: attempts.length, promptFrames: promptFrames),
      (attempts: 1, promptFrames: 0),
    );
    expect(attempts.single.$1, _credentials.password);
    expect(attempts.single.$2, _credentials.encryptionSalt);
    verify(() => settings.persistVerifiedEncryptionKeys()).called(1);
    expectRecoveryPhase('recovery_key_installed');
  }

  /// The only recovery outcome logged so far, or none.
  void expectRecoveryPhase(String? phase) => expect(
    lines.where((line) => line.contains('phase=recovery_key')),
    [if (phase != null) contains('phase=$phase')],
  );

  /// The ordinary dialog opens once and stays closed after Cancel.
  Future<void> expectOrdinaryPromptOnce() async {
    await watch();
    expect(find.byType(SyncPassphraseDialog), findsOneWidget);
    await tester.tap(find.text(AppLocalizationsEn().cancel));
    await tester.pumpAndSettle();
    promptFrames = 0;
    await watch();
    expect(promptFrames, 0);
  }

  /// Nothing secret was logged, held or left behind in any phase.
  Future<void> close() async {
    expectNothingHeld();
    expect(find.byType(AnonEmailDisplayDialog), findsNothing);
    final joined = lines.join('\n');
    for (final secret in [
      'abandon',
      _credentials.email,
      _credentials.password,
      base64Encode(_credentials.encryptionSalt),
    ]) {
      expect(joined, isNot(contains(secret)));
    }
    // The setup journal can belong to another account.
    verifyNever(
      () => settings.stagePendingAnonymousEncryptionSetup(
        email: any(named: 'email'),
        password: any(named: 'password'),
        salt: any(named: 'salt'),
        syncChosen: any(named: 'syncChosen'),
      ),
    );
    verifyNever(() => settings.resumePendingAnonymousEncryptionSetup());
    verifyNever(() => settings.clearPendingAnonymousEncryptionSetup());
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    container.dispose();
    await tester.pump();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('recovery words', () {
    setUpAll(() async {
      registerFallbackValue(Uint8List(0));
      SharedPreferences.setMockInitialValues({});
      await Supabase.initialize(
        url: 'https://setup.invalid',
        publishableKey: 'synthetic-fixture',
        debug: false,
        authOptions: const FlutterAuthClientOptions(autoRefreshToken: false),
      );
    });
    setUp(() {
      SharedPreferences.setMockInitialValues({});
      FlutterSecureStorage.setMockInitialValues({});
    });

    testWidgets('install the key although the switch disposed the screen', (
      tester,
    ) async {
      final flow = _RecoveryFlow(tester);
      await flow.openWords();
      await flow.recover();
      await flow.disposeWords();
      await flow.useAccount();
      await flow.mountShell();
      flow.accept();
      await flow.watch();

      flow.expectInstalledOnce();
      expect(flow.pending, isNull);
      expect(flow.continued, isEmpty);
      await flow.close();
    });

    /// Up to the mounted shell of the recovered account, sign-in accepted.
    Future<PendingIdentityAction> recoverIntoShell(_RecoveryFlow flow) async {
      await flow.openWords();
      await flow.recover();
      final staged = flow.pending!;
      expect(staged.hasRecoveryCredentials, isTrue);
      await flow.disposeWords();
      await flow.useAccount();
      await flow.mountShell();
      flow.accept();
      return staged;
    }

    testWidgets('wait for an import that replaces the shell', (tester) async {
      final importing = Completer<LegacyGuestImportResult>();
      final accountState = Completer<SyncCloudAccountState>();
      final flow = _RecoveryFlow(tester)
        ..detect = (() async => _importableGuest)
        ..importGuest = (() => importing.future);
      when(
        () => flow.settings.getCloudAccountState(),
      ).thenAnswer((_) => accountState.future);
      final staged = await recoverIntoShell(flow);
      await flow.watch();
      expect(flow.importCalls, 1);
      flow.expectNoCloudRead();

      flow.setAccess(LocalDataPartitionAccess.switching);
      await flow.watch(const Duration(milliseconds: 200));
      flow.detect = () async => _importedGuest;
      importing.complete(_importDone);
      await flow.watch(const Duration(milliseconds: 200));
      flow.expectNoCloudRead();
      expect(flow.pending, same(staged));
      expect(staged.hasRecoveryCredentials, isTrue);

      flow.container.invalidate(legacyGuestWorkspaceDetectionProvider);
      flow.setAccess(LocalDataPartitionAccess.ready);
      await flow.watch();
      verify(() => flow.settings.getCloudAccountState()).called(1);
      expect(flow.attempts, isEmpty);
      accountState.complete(SyncCloudAccountState.current);
      await flow.watch();
      flow.expectInstalledOnce();
      expect(flow.importCalls, 1);
      await flow.close();
    });

    testWidgets('go to the resumer when sign-in ends on the words screen', (
      tester,
    ) async {
      final flow = _RecoveryFlow(tester);
      await flow.openWordsFor(
        _guestAction(PendingIdentityActionKind.enableSync),
      );
      await flow.recover();
      final staged = flow.pending!;
      // In the background no frame replaces the screen before the result.
      await flow.useAccount();
      flow.accept();
      await tester.idle();
      expect(flow.popped, [true]);
      expect(flow.callerContinued, 0);
      flow.expectNoCloudRead();
      expect(flow.pending, same(staged));
      expect(staged.hasRecoveryCredentials, isTrue);

      await tester.pumpAndSettle();
      expect(find.byType(RecoveryPhraseEntryScreen), findsNothing);
      await flow.mountShell();
      await flow.watch();
      flow.expectInstalledOnce();
      expect(flow.continued, [same(staged)]);
      expect(flow.callerContinued, 0);
      await flow.close();
    });

    for (final refusedFirst in [false, true]) {
      testWidgets('do not continue an expired action inline, '
          'refusedFirst=$refusedFirst', (tester) async {
        final detection = Completer<LegacyGuestWorkspaceDetection>();
        final flow = _RecoveryFlow(tester)..detect = () => detection.future;
        await flow.openWordsFor(
          _guestAction(
            PendingIdentityActionKind.enableSync,
            age: const Duration(minutes: 16),
          ),
        );
        if (refusedFirst) {
          flow.answerSignIn(
            () async => SyncAuthResult.failure('Invalid login credentials'),
          );
          await flow.recover();
          await tester.pumpAndSettle();
          expect(flow.pending, isNull);
          flow.answerSignIn(() => flow.signIn.future);
        }
        await flow.recover();
        final staged = flow.pending!;
        await flow.useAccount();
        flow.accept();
        await tester.idle();
        expect(flow.popped, [true]);
        expect(flow.callerContinued, 0);
        expect(flow.pending, same(staged));

        await tester.pumpAndSettle();
        await flow.mountShell();
        await flow.watch();
        flow.expectNoCloudRead();
        detection.complete(_emptyGuest);
        await flow.watch();
        flow.expectInstalledOnce();
        expect(flow.continued, isEmpty);
        expect(flow.callerContinued, 0);
        await flow.close();
      });
    }

    for (final withPurchase in [false, true]) {
      testWidgets('install once when the same words are refused meanwhile, '
          'purchase=$withPurchase', (tester) async {
        final flow = _RecoveryFlow(tester);
        withPurchase
            ? await flow.openWordsFor(
                _guestAction(PendingIdentityActionKind.purchase),
              )
            : await flow.openWords();
        await flow.recover();
        final staged = flow.pending!;
        await flow.back();

        // The service refuses a second sign-in while the first one runs.
        flow.answerSignIn(() async => SyncAuthResult.failure('synthetic'));
        unawaited(flow.pushWords());
        await tester.pumpAndSettle();
        await flow.recover();
        await tester.pumpAndSettle();
        expect(find.byType(RecoveryPhraseEntryScreen), findsOneWidget);
        expect(flow.pending, same(staged));
        expect(staged.hasRecoveryCredentials, isTrue);

        await flow.disposeWords();
        await flow.useAccount();
        await flow.mountShell();
        flow.accept();
        await flow.watch();
        flow.expectInstalledOnce();
        expect(flow.continued, isEmpty);
        expect(flow.pending, isNull);
        await flow.close();
      });
    }

    testWidgets('install the key but open no purchase after Back', (
      tester,
    ) async {
      final flow = _RecoveryFlow(tester);
      await flow.openWordsFor(_guestAction(PendingIdentityActionKind.purchase));
      await flow.recover();
      await flow.back();
      await flow.useAccount();
      await flow.mountShell();
      flow.accept();
      await flow.watch();

      flow.expectInstalledOnce();
      expect(flow.continued, isEmpty);
      expect(flow.callerContinued, 0);
      expect(find.byType(UpgradePromptSheet), findsNothing);
      expect(flow.pending, isNull);
      await flow.close();
    });

    testWidgets('leave nothing pending when refused after Back', (
      tester,
    ) async {
      final flow = _RecoveryFlow(tester);
      await flow.openWordsFor(_guestAction(PendingIdentityActionKind.purchase));
      await flow.recover();
      final staged = flow.pending!;
      await flow.back();
      flow.refuse();
      await tester.idle();
      expect(flow.pending, isNull);
      expect(staged.hasRecoveryCredentials, isFalse);
      flow.expectNoCloudRead();
      await flow.close();
    });

    for (final accepted in [false, true]) {
      testWidgets(
        'keep the action after Back to the sign-in screen, accepted=$accepted',
        (tester) async {
          final flow = _RecoveryFlow(tester);
          // Continuing a purchase needs the store; enableSync takes the same
          // path up to there.
          final action = _guestAction(
            accepted
                ? PendingIdentityActionKind.enableSync
                : PendingIdentityActionKind.purchase,
          );
          await flow.openWordsFor(action, dialog: Completer<bool?>().future);
          await flow.recover();
          final staged = flow.pending!;
          await flow.back();
          expect(flow.pending, same(staged));
          expect(staged.continuationCancelled, isFalse);
          if (accepted) {
            await flow.useAccount();
            await flow.mountShell();
            flow.accept();
            await flow.watch();
            flow.expectInstalledOnce();
            expect(flow.continued, [same(staged)]);
          } else {
            flow.refuse();
            await tester.idle();
            expect(flow.pending, same(action));
          }
          await flow.close();
        },
      );
    }

    for (final disposed in [false, true]) {
      for (final withPurchase in [false, true]) {
        for (final throws in [false, true]) {
          testWidgets('failed sign-in, disposed=$disposed, '
              'purchase=$withPurchase, throws=$throws', (tester) async {
            final flow = _RecoveryFlow(tester);
            final purchase = withPurchase
                ? _guestAction(PendingIdentityActionKind.purchase)
                : null;
            if (purchase != null) flow.actions.record(purchase);
            await flow.openWords();
            await flow.recover();
            final staged = flow.pending!;
            expect(staged, isNot(same(purchase)));
            expect(staged.hasRecoveryCredentials, isTrue);
            if (disposed) await flow.disposeWords();
            throws
                ? flow.signIn.completeError(StateError('synthetic'))
                : flow.refuse();
            await tester.pump();

            // A throw may follow the switch, so then the resumer decides.
            final kept = disposed && throws;
            expect(flow.pending, kept ? same(staged) : same(purchase));
            expect(staged.hasRecoveryCredentials, kept);
            flow.expectNoCloudRead();
            if (kept && !withPurchase) {
              await flow.useAccount();
              await flow.mountShell();
              await flow.watch();
              flow.expectInstalledOnce();
            }
            await flow.close();
          });
        }
      }
    }

    for (final leaves in [false, true]) {
      testWidgets('install directly for the same account, leaves=$leaves', (
        tester,
      ) async {
        final accountState = Completer<SyncCloudAccountState>();
        final flow = _RecoveryFlow(tester);
        when(
          () => flow.settings.getCloudAccountState(),
        ).thenAnswer((_) => accountState.future);
        await flow.useAccount();
        await flow.openWords();
        await flow.recover();
        expect(flow.pending, isNull);
        flow.accept();
        await tester.pump();
        if (leaves) await flow.back();
        final reservation = flow.container.read(
          passphrasePromptReservationProvider,
        );
        expect(reservation.owner, isNotNull);
        expect(
          flow.container
              .read(syncUnlockPromptCoordinatorProvider)
              .suppressionCount,
          1,
        );

        accountState.complete(SyncCloudAccountState.current);
        await tester.pumpAndSettle();
        flow.expectNothingHeld();
        if (leaves) {
          expect(flow.attempts, isEmpty);
        } else {
          expect(flow.popped, [true]);
          flow.expectInstalledOnce();
        }
        await flow.close();
      });
    }

    testWidgets('leave a key that is already there', (tester) async {
      final flow = _RecoveryFlow(tester);
      flow.container.read(_recoveryKeyReadyProvider.notifier).state = true;
      await flow.useAccount();
      await flow.openWords();
      await flow.recover();
      flow.accept();
      await tester.pumpAndSettle();
      expect(flow.popped, [true]);
      flow.expectNoCloudRead();
      flow.expectRecoveryPhase('recovery_key_already_present');
      await flow.close();
    });

    testWidgets('install nothing when they switch the account', (tester) async {
      final flow = _RecoveryFlow(tester);
      await flow.useAccount('other', 'other@example.invalid');
      await flow.openWords();
      await flow.recover();
      expect(flow.pending, isNull);
      await flow.useAccount();
      flow.accept();
      await tester.pumpAndSettle();
      expect(flow.popped, [true]);
      flow.expectNoCloudRead();
      flow.expectRecoveryPhase('recovery_key_handoff_unsupported');

      await flow.mountShell();
      await flow.expectOrdinaryPromptOnce();
      expect(flow.attempts, isEmpty);
      await flow.close();
    });

    testWidgets(
      'stage the words without a prompt when the server has no salt',
      (tester) async {
        final flow = _RecoveryFlow(tester, newAccount: true);
        when(flow.settings.getStoredSalt).thenAnswer((_) async => null);
        Future<void> stage() =>
            flow.settings.stagePendingAnonymousEncryptionSetup(
              email: _credentials.email,
              password: _credentials.password,
              salt: _credentials.encryptionSalt,
              syncChosen: true,
            );
        when(stage).thenAnswer((_) async {});
        final staged = await recoverIntoShell(flow);
        await flow.watch();
        expect(flow.attempts, isEmpty);
        expect(flow.promptFrames, 0);
        expect(staged.hasRecoveryCredentials, isFalse);
        flow.expectRecoveryPhase('recovery_key_staged');
        verify(stage).called(1);
        await flow.close();
      },
    );

    for (final (phase, stub) in <(String?, void Function(_RecoveryFlow))>[
      (
        'recovery_key_identity_differs',
        (flow) => when(
          () => flow.settings.getStoredSalt(),
        ).thenAnswer((_) async => Uint8List(16)..[0] = 1),
      ),
      (
        'recovery_key_not_applicable',
        (flow) => when(
          () => flow.settings.getCloudAccountState(),
        ).thenAnswer((_) async => SyncCloudAccountState.accountWiped),
      ),
      (
        null,
        (flow) => when(
          () => flow.settings.getStoredSalt(),
        ).thenAnswer((_) async => throw StateError('synthetic')),
      ),
      (
        'recovery_key_account_mismatch',
        (flow) =>
            when(() => flow.settings.getStoredSalt()).thenAnswer((_) async {
              flow.container.read(_signedInUserProvider.notifier).state = _user(
                'account',
                'other@example.invalid',
              );
              return _credentials.encryptionSalt;
            }),
      ),
    ]) {
      testWidgets('spend no attempt on ${phase ?? 'a failed salt read'}', (
        tester,
      ) async {
        final flow = _RecoveryFlow(tester);
        stub(flow);
        final staged = await recoverIntoShell(flow);
        await flow.expectOrdinaryPromptOnce();

        expect(flow.attempts, isEmpty);
        expect(staged.hasRecoveryCredentials, isFalse);
        flow.expectRecoveryPhase(phase);
        if (phase == null) {
          expect(
            flow.lines.singleWhere(
              (line) => line.contains('event=${LogEvents.uiActionFailed.id}'),
            ),
            allOf(
              contains('errorRuntimeType=StateError'),
              contains('errorCode=pending_identity_action_resume_failed'),
              isNot(contains('phase=')),
            ),
          );
        }
        await flow.close();
      });
    }

    for (final kind in [
      null,
      PendingIdentityActionKind.purchase,
      PendingIdentityActionKind.restorePurchases,
    ]) {
      testWidgets('leave nothing to another account that signs in next, '
          'pending=${kind?.name}', (tester) async {
        final flow = _RecoveryFlow(tester)
          ..detect = (() => Completer<LegacyGuestWorkspaceDetection>().future);
        if (kind != null) {
          final action = _guestAction(kind);
          flow.actions
            ..record(action)
            ..stageInFlightApiKey(
              expected: action,
              provider: ApiProvider.openRouter,
              key: 'recovery-api-key-fixture',
            );
        }
        final staged = await recoverIntoShell(flow);
        await flow.watch();
        flow.expectNoCloudRead();
        expect(flow.promptFrames, 0);
        expect(staged.hasInFlightApiKey, kind != null);

        flow.setAccess(LocalDataPartitionAccess.switching);
        flow.container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(const LocalDataIdentity.guest());
        flow.container.read(_signedInUserProvider.notifier).state = null;
        flow.container.read(_authenticatedUserIdProvider.notifier).state = null;
        await tester.pump();
        flow.detect = () async => _emptyGuest;
        flow.container.invalidate(legacyGuestWorkspaceDetectionProvider);
        await flow.useAccount('other', 'other@example.invalid');
        await flow.expectOrdinaryPromptOnce();

        expect(flow.pending, isNull);
        expect(staged.hasRecoveryCredentials, isFalse);
        expect(staged.hasInFlightApiKey, isFalse);
        expect(flow.continued, isEmpty);
        expect(find.byType(UpgradePromptSheet), findsNothing);
        // Neither saved for the other account nor tried.
        expect(
          await flow.container
              .read(secureStorageProvider)
              .getApiKey(ApiProvider.openRouter),
          isNull,
        );
        expect(
          flow.lines.where(
            (line) =>
                line.contains('event=${LogEvents.settingsApiKeySaveFailed.id}'),
          ),
          isEmpty,
        );
        flow.expectNoCloudRead();
        flow.expectRecoveryPhase('recovery_key_account_mismatch');
        await flow.close();
      });
    }

    for (final kind in [
      PendingIdentityActionKind.purchase,
      PendingIdentityActionKind.restorePurchases,
    ]) {
      testWidgets('continue no ${kind.name} in an account that signs in '
          'during the salt read', (tester) async {
        final flow = _RecoveryFlow(tester);
        flow.actions.record(_guestAction(kind));
        when(() => flow.settings.getStoredSalt()).thenAnswer((_) async {
          flow.container.read(_signedInUserProvider.notifier).state = _user(
            'account',
            'other@example.invalid',
          );
          return _credentials.encryptionSalt;
        });
        final staged = await recoverIntoShell(flow);
        await flow.watch();

        verify(() => flow.settings.getStoredSalt()).called(1);
        expect(flow.continued, isEmpty);
        expect(flow.container.read(resumingIdentityActionProvider), isNull);
        expect(find.byType(UpgradePromptSheet), findsNothing);
        expect(flow.pending, isNull);
        expect(flow.attempts, isEmpty);
        expect(staged.hasRecoveryCredentials, isFalse);
        flow.expectRecoveryPhase('recovery_key_account_mismatch');
        await flow.expectOrdinaryPromptOnce();
        await flow.close();
      });
    }

    testWidgets('report another account once when no key step ran', (
      tester,
    ) async {
      final flow = _RecoveryFlow(tester)
        ..detect = (() async => throw StateError('synthetic'));
      AppLogger.instance.installSessionSink((line) {
        flow.lines.add(line);
        // The account changes after the claim compared it.
        if (line.contains('phase=recovery_key_guest_choice_failed')) {
          flow.container.read(_signedInUserProvider.notifier).state = _user(
            'account',
            'other@example.invalid',
          );
        }
      });
      flow.actions.record(_guestAction(PendingIdentityActionKind.purchase));
      await recoverIntoShell(flow);
      await flow.watch();

      expect(flow.continued, isEmpty);
      expect(find.byType(UpgradePromptSheet), findsNothing);
      flow.expectNoCloudRead();
      expect(flow.lines.where((line) => line.contains('phase=recovery_key')), [
        contains('phase=recovery_key_guest_choice_failed'),
        contains('phase=recovery_key_account_mismatch'),
      ]);
      await flow.close();
    });

    testWidgets('leave a key saved after Back with Guest', (tester) async {
      const key = 'guest-api-key-fixture';
      Future<String?> keyOf(LocalDataIdentity identity) => SecureStorageService(
        localDataIdentity: identity,
      ).getApiKey(ApiProvider.openRouter);

      final flow = _RecoveryFlow(tester);
      await flow.openWordsFor(_guestAction(PendingIdentityActionKind.purchase));
      await flow.recover();
      final staged = flow.pending!;
      await flow.back();
      await flow.container
          .read(secureStorageProvider)
          .saveApiKey(ApiProvider.openRouter, key);
      expect(
        flow.actions.stageInFlightApiKey(
          expected: staged,
          provider: ApiProvider.openRouter,
          key: key,
        ),
        isFalse,
      );
      expect(staged.hasInFlightApiKey, isFalse);

      await flow.disposeWords();
      await flow.useAccount();
      await flow.mountShell();
      flow.accept();
      await flow.watch();
      flow.expectInstalledOnce();
      expect(flow.continued, isEmpty);
      expect(await keyOf(const LocalDataIdentity.guest()), key);
      expect(await keyOf(LocalDataIdentity.authenticated('account')), isNull);
      await flow.close();
    });

    testWidgets('leave a key saved after Back with Guest, nothing pending', (
      tester,
    ) async {
      const guest = LocalDataIdentity.guest();
      final account = LocalDataIdentity.authenticated('account');
      SecureStorageService storageOf(LocalDataIdentity identity) =>
          SecureStorageService(localDataIdentity: identity);

      final flow = _RecoveryFlow(tester);
      await storageOf(
        account,
      ).saveApiKey(ApiProvider.openRouter, 'account-api-key-fixture');
      await flow.openWords();
      await flow.recover();
      final staged = flow.pending!;
      await flow.back();
      await flow.container
          .read(secureStorageProvider)
          .saveApiKey(ApiProvider.openRouter, 'guest-api-key-fixture');
      flow.actions.stageInFlightApiKey(
        expected: staged,
        provider: ApiProvider.openRouter,
        key: 'guest-api-key-fixture',
      );

      await flow.disposeWords();
      await flow.useAccount();
      await flow.mountShell();
      flow.accept();
      await flow.watch();
      flow.expectInstalledOnce();
      expect(
        await storageOf(guest).getApiKey(ApiProvider.openRouter),
        'guest-api-key-fixture',
      );
      expect(
        await storageOf(account).getApiKey(ApiProvider.openRouter),
        'account-api-key-fixture',
      );
      await flow.close();
    });

    testWidgets('install without an action another account had started', (
      tester,
    ) async {
      final flow = _RecoveryFlow(tester);
      final foreign = PendingIdentityAction(
        kind: PendingIdentityActionKind.purchase,
        requestedFromIdentity: LocalDataIdentity.authenticated('account'),
        requestedAt: DateTime.now(),
        packageIdentifier: 'yearly',
      );
      flow.actions.record(foreign);
      final staged = await recoverIntoShell(flow);
      await flow.watch();

      flow.expectInstalledOnce();
      expect(staged.hasRecoveryCredentials, isFalse);
      expect(flow.pending, isNull);
      expect(flow.continued, isEmpty);
      expect(find.byType(UpgradePromptSheet), findsNothing);
      await flow.close();
    });

    testWidgets('expire while the Guest card stays open', (tester) async {
      final flow = _RecoveryFlow(tester)
        ..detect = (() async => _importableGuest)
        ..importGuest = (() async => throw StateError('synthetic'));
      final staged = await recoverIntoShell(flow);
      await flow.watch();
      expect(flow.promptFrames, 0);
      expect(staged.hasRecoveryCredentials, isTrue);

      flow
        ..clockOffset = const Duration(minutes: 16)
        ..importGuest = () async {
          flow.detect = () async => _importedGuest;
          return _importDone;
        };
      await tester.tap(find.byKey(const ValueKey('legacy-guest-import-retry')));
      await flow.expectOrdinaryPromptOnce();
      expect(flow.importCalls, 2);
      expect(flow.pending, isNull);
      expect(staged.hasRecoveryCredentials, isFalse);
      flow.expectNoCloudRead();
      await flow.close();
    });

    testWidgets('install without a purchase that had expired', (tester) async {
      final detection = Completer<LegacyGuestWorkspaceDetection>();
      final flow = _RecoveryFlow(tester)..detect = () => detection.future;
      flow.actions.record(
        _guestAction(
          PendingIdentityActionKind.purchase,
          age: const Duration(minutes: 16),
        ),
      );
      await recoverIntoShell(flow);
      await flow.watch();
      flow.expectNoCloudRead();
      detection.complete(_emptyGuest);
      await flow.watch();
      flow.expectInstalledOnce();
      expect(flow.continued, isEmpty);
      expect(find.byType(UpgradePromptSheet), findsNothing);
      await flow.close();
    });
  });

  for (final retiredSignup in [false, true]) {
    testWidgets(
      'Guest signup resumes setup without stale writes, retired=$retiredSignup',
      (tester) async {
        final emittedLines = <String>[];
        final clipboardWrites = <MethodCall>[];
        AppLogger.instance.installSessionSink(emittedLines.add);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') clipboardWrites.add(call);
            return null;
          },
        );
        addTearDown(() {
          AppLogger.instance.clearSessionSink();
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        final credentialService = _MockAnonCredentialService();
        final controller = _MockSettingsSyncController();
        final authService = _MockSyncAuthService();
        await _installSetupAuthority(authService, tester);
        final guestQueueManager = _MockSyncQueueManager();
        final signupResult = Completer<SyncAuthResult>();
        when(
          () => credentialService.deriveCredentials(any()),
        ).thenAnswer((_) async => _credentials);
        when(() => authService.currentUser).thenReturn(null);
        when(
          () => authService.signUpWithEmail(
            email: _credentials.email,
            password: _credentials.password,
          ),
        ).thenAnswer((_) => signupResult.future);
        when(
          () => controller.stagePendingAnonymousEncryptionSetup(
            email: _credentials.email,
            password: _credentials.password,
            salt: _credentials.encryptionSalt,
            syncChosen: true,
          ),
        ).thenAnswer((_) async {});
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) async => true);
        when(() => guestQueueManager.clearQueue()).thenAnswer((_) async {});
        when(
          () => guestQueueManager.clearAllSyncIds(),
        ).thenAnswer((_) async {});

        final container = ProviderContainer(
          overrides: [
            anonAccountCreationProvider.overrideWith(
              _FixedCreationNotifier.new,
            ),
            anonCredentialServiceProvider.overrideWithValue(credentialService),
            settingsSyncControllerProvider.overrideWithValue(controller),
            syncAuthProvider.overrideWithValue(authService),
            isAnonymousSyncAccountProvider.overrideWithValue(true),
            syncAccessProvider.overrideWithValue(true),
            isOnlineProvider.overrideWithValue(true),
            syncQueueManagerProvider.overrideWithValue(guestQueueManager),
            pendingIdentityAuthenticatedUserIdProvider.overrideWith(
              (ref) => ref.watch(_authenticatedUserIdProvider),
            ),
          ],
        );
        addTearDown(container.dispose);
        final outerAction = PendingIdentityAction(
          kind: PendingIdentityActionKind.enableSync,
          requestedFromIdentity: const LocalDataIdentity.guest(),
          requestedAt: DateTime.now(),
        );
        container
            .read(pendingIdentityActionProvider.notifier)
            .record(outerAction);

        await tester.pumpWidget(
          UncontrolledProviderScope(
            container: container,
            child: MaterialApp(
              theme: AppTheme.light,
              builder: (context, child) => MediaQuery(
                data: MediaQuery.of(context).copyWith(disableAnimations: true),
                child: child!,
              ),
              localizationsDelegates: AppLocalizations.localizationsDelegates,
              supportedLocales: AppLocalizations.supportedLocales,
              home: const _PartitionBoundaryHarness(),
            ),
          ),
        );
        final choice = find.text(
          AppLocalizationsEn().anonymousAccountSyncChoiceTitle,
        );
        await tester.ensureVisible(choice);
        await tester.tap(choice);
        await tester.pump();
        await _confirmRecoveryPhraseAndContinue(tester);

        final decoratedAction = container.read(pendingIdentityActionProvider);
        expect(decoratedAction?.kind, PendingIdentityActionKind.enableSync);
        expect(decoratedAction?.anonymousAccountEmail, _credentials.email);

        container
            .read(localDataPartitionAccessProvider.notifier)
            .setAccess(LocalDataPartitionAccess.switching);
        await tester.pump();
        expect(find.text('partition-boundary'), findsOneWidget);
        if (retiredSignup) {
          signupResult.complete(
            SyncAuthResult.failure(
              'retired signup fixture',
              errorCode: AppErrorCode.syncAuthCancelled,
            ),
          );
          await tester.pump();
          expect(
            container
                .read(pendingIdentityActionProvider)
                ?.anonymousAccountEmail,
            _credentials.email,
          );
          expect(emittedLines, contains(contains('phase=handoff_retained')));
        }

        const accountId = 'authenticated-account';
        container
            .read(localDataIdentityProvider.notifier)
            .setForTesting(LocalDataIdentity.authenticated(accountId));
        await container
            .read(localDataSyncConfirmationProvider.notifier)
            .confirm(LocalDataIdentity.authenticated(accountId));
        container.read(_authenticatedUserIdProvider.notifier).state = accountId;
        container
            .read(localDataPartitionAccessProvider.notifier)
            .setAccess(LocalDataPartitionAccess.ready);
        if (!retiredSignup) {
          signupResult.complete(
            SyncAuthResult.success(
              const User(
                id: accountId,
                appMetadata: {},
                userMetadata: {},
                aud: 'authenticated',
                email:
                    '00000000-0000-5000-8000-000000000000@anon.unboundchat.app',
                createdAt: '2026-07-29T12:00:00Z',
              ),
              isNewUser: true,
            ),
          );
        }
        await tester.pump();
        await tester.pump();
        await tester.pump();

        verify(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).called(1);
        expect(find.byType(AnonEmailDisplayDialog), findsOneWidget);
        expect(find.text(_credentials.email), findsOneWidget);
        expect(
          emittedLines.where(
            (line) => line.contains(
              'event=${LogEvents.authAnonymousAccountCreationFailed.id}',
            ),
          ),
          isEmpty,
        );

        final l10n = AppLocalizationsEn();
        await tester.tap(find.text(l10n.anonEmailCopyButton));
        await tester.pump();
        expect(clipboardWrites, hasLength(1));
        expect(clipboardWrites.single.arguments, {'text': _credentials.email});
        expect(find.text(l10n.anonEmailCopiedSnackbar), findsOneWidget);

        await tester.tap(find.text(l10n.anonEmailContinueButton));
        await tester.pump();
        expect(find.byType(AnonEmailDisplayDialog), findsNothing);
        expect(
          container.read(resumingIdentityActionProvider)?.kind,
          PendingIdentityActionKind.enableSync,
        );

        verifyNever(() => guestQueueManager.clearQueue());
        verifyNever(() => guestQueueManager.clearAllSyncIds());
        verifyNever(
          () => controller.initializeAndStoreEncryptionIdentity(
            any(),
            salt: any(named: 'salt'),
          ),
        );
        verifyNever(() => controller.clearPendingAnonymousEncryptionSetup());
        expect(tester.takeException(), isNull);
      },
    );
  }
}

Future<void> _confirmRecoveryPhraseAndContinue(WidgetTester tester) async {
  final l10n = AppLocalizationsEn();
  await tester.ensureVisible(find.text(l10n.showPhrase));
  await tester.tap(find.text(l10n.showPhrase));
  await tester.pumpAndSettle();
  await tester.ensureVisible(find.text(l10n.saveRecoveryPhrase).last);
  await tester.tap(_interactiveWithSemanticLabel(l10n.saveRecoveryPhrase));
  await tester.pump();
  final continueButton = _interactiveWithSemanticLabel(l10n.continueButton);
  await tester.ensureVisible(continueButton);
  await tester.tap(continueButton);
  await tester.pumpAndSettle();

  final prompts = tester
      .widgetList<Text>(find.byType(Text))
      .map((widget) => widget.data)
      .whereType<String>()
      .where((text) => RegExp(r'^Word #\d+:$').hasMatch(text))
      .toList();
  expect(prompts, hasLength(3));
  for (final prompt in prompts) {
    final position = int.parse(
      RegExp(r'^Word #(\d+):$').firstMatch(prompt)!.group(1)!,
    );
    final option = find.text(_phrase[position - 1]).last;
    await tester.ensureVisible(option);
    await tester.tap(option);
    await tester.pump();
  }

  await tester.tap(find.text(l10n.phraseConfirm));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 100));
}

Finder _interactiveWithSemanticLabel(String label) {
  return find.byWidgetPredicate(
    (widget) => widget is Interactive && widget.semanticLabel == label,
  );
}
