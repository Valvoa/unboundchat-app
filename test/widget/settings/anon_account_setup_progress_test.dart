// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/anon_account_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/anon_email_display_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/pending_identity_action.dart';

import '../../helpers/design_golden_harness.dart';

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

final class _FixedCreationNotifier extends AnonAccountCreationNotifier {
  @override
  AnonAccountCreationState build() {
    super.build();
    return const AnonAccountCreationState(phrase: _phrase);
  }

  @override
  void generatePhrase() {}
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

void main() {
  final l10n = AppLocalizationsDe();

  for (final entry in [
    (
      false,
      null,
      'failed',
      'anonymous_account_creation_failed',
      'account_creation_unclassified',
    ),
    (
      false,
      AppErrorCode.syncAuthOutcomeUnknown,
      'timed_out',
      'sync_auth_outcome_unknown',
      'deadline_exceeded',
    ),
    (
      false,
      AppErrorCode.syncAuthCancelled,
      'cancelled',
      'sync_auth_cancelled',
      'user_cancelled',
    ),
    (
      false,
      AppErrorCode.syncAuthAccountExists,
      'blocked',
      'sync_auth_account_exists',
      'account_exists',
    ),
    (
      false,
      AppErrorCode.syncAuthInProgress,
      'blocked',
      'sync_auth_in_progress',
      'authentication_in_progress',
    ),
    (
      false,
      AppErrorCode.syncAuthSessionRejected,
      'blocked',
      'sync_auth_session_rejected',
      'session_rejected',
    ),
    (true, null, 'failed', 'sync_auth_state_invalid', 'local_state_invalid'),
    (
      true,
      AppErrorCode.syncAuthOutcomeUnknown,
      'timed_out',
      'sync_auth_outcome_unknown',
      'deadline_exceeded',
    ),
    (
      true,
      AppErrorCode.syncAuthCancelled,
      'cancelled',
      'sync_auth_cancelled',
      'operation_cancelled',
    ),
  ]) {
    testWidgets(
      'anonymous signup diagnoses ${entry.$1 ? 'exception' : 'result'} '
      '${entry.$3} ${entry.$4}',
      (tester) async {
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final credentials = _MockAnonCredentialService();
        final controller = _MockSettingsSyncController();
        final auth = _MockSyncAuthService();
        await _installSetupAuthority(auth, tester);
        when(
          () => credentials.deriveCredentials(any()),
        ).thenAnswer((_) async => _credentials);
        when(() => auth.currentUser).thenReturn(null);
        when(
          () => controller.stagePendingAnonymousEncryptionSetup(
            email: _credentials.email,
            password: _credentials.password,
            salt: _credentials.encryptionSalt,
            syncChosen: false,
          ),
        ).thenAnswer((_) async {});
        when(
          () => auth.signUpWithEmail(
            email: _credentials.email,
            password: _credentials.password,
          ),
        ).thenAnswer((_) async {
          if (entry.$1) {
            throw switch (entry.$2) {
              AppErrorCode.syncAuthOutcomeUnknown => TimeoutException(
                'PRIVATE_SIGNUP_CANARY',
              ),
              AppErrorCode.syncAuthCancelled =>
                const AsyncOperationCancelledException('operation_cancelled'),
              _ => StateError('PRIVATE_SIGNUP_CANARY'),
            };
          }
          return SyncAuthResult.failure(
            'PRIVATE_SIGNUP_CANARY',
            errorCode: entry.$2,
          );
        });
        final container = ProviderContainer(
          overrides: [
            anonAccountCreationProvider.overrideWith(
              _FixedCreationNotifier.new,
            ),
            anonCredentialServiceProvider.overrideWithValue(credentials),
            settingsSyncControllerProvider.overrideWithValue(controller),
            syncAuthProvider.overrideWithValue(auth),
          ],
        );
        addTearDown(container.dispose);
        await _pumpSetupFixture(tester, container);
        await _confirmRecoveryPhraseAndContinue(tester, l10n);
        await tester.pump();
        final terminal = lines
            .where(
              (line) => line.contains('event=auth.anonymous_account_creation.'),
            )
            .single;
        expect(
          terminal,
          contains('event=auth.anonymous_account_creation.${entry.$3}'),
        );
        expect(terminal, contains('errorCode=${entry.$4}'));
        expect(terminal, contains('reason=${entry.$5}'));
        expect(terminal, contains('errorRuntimeType='));
        expect(terminal, contains('phase=signup'));
        expect(lines.join(), isNot(contains('PRIVATE_SIGNUP_CANARY')));
        expect(lines.join(), isNot(contains(_credentials.email)));
        expect(lines.join(), isNot(contains(_credentials.password)));
        expect(find.text(l10n.accountCreationFailed), findsOneWidget);
        expect(container.read(anonAccountCreationProvider).phrase, isNull);
      },
    );
  }

  testWidgets('anonymous signup flags an impossible email confirmation', (
    tester,
  ) async {
    final emittedLines = <String>[];
    AppLogger.instance.installSessionSink(emittedLines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final credentialService = _MockAnonCredentialService();
    final controller = _MockSettingsSyncController();
    final authService = _MockSyncAuthService();
    await _installSetupAuthority(authService, tester);
    when(
      () => credentialService.deriveCredentials(any()),
    ).thenAnswer((_) async => _credentials);
    when(() => authService.currentUser).thenReturn(null);
    when(
      () => authService.signUpWithEmail(
        email: _credentials.email,
        password: _credentials.password,
      ),
    ).thenAnswer(
      (_) async => SyncAuthResult.signUpConfirmationRequired(
        email: _credentials.email,
        alreadyRegisteredAmbiguous: false,
      ),
    );
    when(
      () => controller.stagePendingAnonymousEncryptionSetup(
        email: _credentials.email,
        password: _credentials.password,
        salt: _credentials.encryptionSalt,
        syncChosen: false,
      ),
    ).thenAnswer((_) async {});
    final container = ProviderContainer(
      overrides: [
        anonAccountCreationProvider.overrideWith(_FixedCreationNotifier.new),
        anonCredentialServiceProvider.overrideWithValue(credentialService),
        settingsSyncControllerProvider.overrideWithValue(controller),
        syncAuthProvider.overrideWithValue(authService),
      ],
    );
    addTearDown(container.dispose);
    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('de'),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const AnonAccountSetupScreen(),
        ),
      ),
    );
    await _confirmRecoveryPhraseAndContinue(tester, l10n);
    await tester.pump();
    await tester.pump();

    expect(find.text(l10n.accountCreationFailed), findsOneWidget);
    expect(
      emittedLines,
      contains(
        contains('event=${LogEvents.authAnonymousConfirmationBlocked.id}'),
      ),
    );
    expect(
      emittedLines,
      contains(contains(AppErrorCode.anonSignupConfirmationRequired)),
    );
    expect(emittedLines.join(), isNot(contains(_credentials.email)));
  });

  Future<void> checkSyncChoice(WidgetTester tester, Locale locale) async {
    final l10n = lookupAppLocalizations(locale);
    await tester.runAsync(loadDesignGoldenFonts);
    await tester.binding.setSurfaceSize(const Size(320, 760));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    tester.platformDispatcher.textScaleFactorTestValue = 2;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final container = ProviderContainer(
      overrides: [
        anonAccountCreationProvider.overrideWith(_FixedCreationNotifier.new),
      ],
    );
    addTearDown(container.dispose);
    await _pumpSetupFixture(tester, container, locale: locale);
    await tester.pumpAndSettle();
    expect(l10n.anonymousAccountSyncChoiceBody, contains(l10n.syncNow));
    expect(l10n.anonymousAccountSyncChoiceBody, contains(l10n.syncAttachments));
    if (locale.languageCode == 'en') {
      expect(
        l10n.anonymousAccountSyncChoiceBody,
        allOf(
          contains(
            'chats, projects, skills, memories, workspace files, settings, API keys and more.',
          ),
          contains(
            'Contents are encrypted on this device before upload; usage and cost records are not.',
          ),
          contains(
            'Images and files attached to chats need Sync Attachments too; copies kept in chat and project workspaces sync without it.',
          ),
          endsWith('press Sync Now or sign in to this account again.'),
        ),
      );
    }
    final title = find.text(l10n.anonymousAccountSyncChoiceTitle);
    expect(title, findsOneWidget);
    if (locale.languageCode == 'ar') {
      expect(Directionality.of(tester.element(title)), TextDirection.rtl);
    }
    final acknowledge = _interactiveWithSemanticLabel(l10n.saveRecoveryPhrase);
    final proceed = _interactiveWithSemanticLabel(l10n.continueButton);
    expect(
      tester.getBottomLeft(acknowledge).dy,
      lessThan(tester.getTopLeft(title).dy),
    );
    expect(
      tester.getBottomLeft(title).dy,
      lessThan(tester.getTopLeft(proceed).dy),
    );
    await tester.ensureVisible(title);
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(title).label,
      allOf(
        contains(l10n.anonymousAccountSyncChoiceTitle),
        contains(l10n.anonymousAccountSyncChoiceBody),
      ),
    );
    for (final item in [
      title,
      find.text(l10n.anonymousAccountSyncChoiceBody),
    ]) {
      expect(
        tester.renderObject<RenderParagraph>(item).didExceedMaxLines,
        isFalse,
      );
      expect(tester.getRect(item).left, greaterThanOrEqualTo(0));
      expect(tester.getRect(item).right, lessThanOrEqualTo(320));
    }
    await tester.tap(title);
    await tester.pumpAndSettle();
    expect(
      tester.getSemantics(title),
      matchesSemantics(
        hasCheckedState: true,
        isChecked: true,
        hasTapAction: true,
        hasEnabledState: true,
        isEnabled: true,
        label: tester.getSemantics(title).label,
      ),
    );
    await tester.ensureVisible(proceed);
    await tester.pumpAndSettle();
    expect(tester.getBottomLeft(proceed).dy, lessThanOrEqualTo(760));
    await tester.ensureVisible(find.text(l10n.showPhrase));
    await tester.tap(find.text(l10n.showPhrase));
    await tester.pumpAndSettle();
    for (final word in _phrase) {
      expect(
        tester.renderObject<RenderParagraph>(find.text(word)).didExceedMaxLines,
        isFalse,
      );
    }
    expect(tester.takeException(), isNull);
  }

  for (final locale in AppLocalizations.supportedLocales) {
    testWidgets(
      'sync checkbox at 320 dp and double text in $locale',
      (tester) => checkSyncChoice(tester, locale),
    );
  }

  for (final (chosen, billing) in [
    (false, false),
    (false, true),
    (true, false),
    (true, true),
  ]) {
    testWidgets(
      'signup provisions sync after choice=$chosen, billing=$billing',
      (tester) async {
        final credentials = _MockAnonCredentialService();
        final controller = _MockSettingsSyncController();
        final auth = _MockSyncAuthService();
        await _installSetupAuthority(auth, tester);
        final resumed = Completer<bool>();
        when(
          () => credentials.deriveCredentials(any()),
        ).thenAnswer((_) async => _credentials);
        when(() => auth.currentUser).thenReturn(null);
        when(
          () => auth.signUpWithEmail(
            email: _credentials.email,
            password: _credentials.password,
          ),
        ).thenAnswer(
          (_) async => SyncAuthResult.success(
            User(
              id: 'fixture-user',
              appMetadata: const {},
              userMetadata: const {},
              aud: 'authenticated',
              email: _credentials.email,
              createdAt: '2026-10-31T00:00:00Z',
            ),
            isNewUser: true,
          ),
        );
        when(
          () => controller.stagePendingAnonymousEncryptionSetup(
            email: _credentials.email,
            password: _credentials.password,
            salt: _credentials.encryptionSalt,
            syncChosen: chosen,
          ),
        ).thenAnswer((_) async {});
        when(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).thenAnswer((_) => resumed.future);
        final container = ProviderContainer(
          overrides: [
            anonAccountCreationProvider.overrideWith(
              _FixedCreationNotifier.new,
            ),
            anonCredentialServiceProvider.overrideWithValue(credentials),
            settingsSyncControllerProvider.overrideWithValue(controller),
            syncAuthProvider.overrideWithValue(auth),
          ],
        );
        addTearDown(container.dispose);
        if (billing) {
          container
              .read(pendingIdentityActionProvider.notifier)
              .record(
                PendingIdentityAction(
                  kind: PendingIdentityActionKind.purchase,
                  requestedFromIdentity: const LocalDataIdentity.guest(),
                  requestedAt: DateTime.now(),
                  accountGate: true,
                ),
              );
        }
        await _pumpSetupFixture(tester, container);
        final title = find.text(l10n.anonymousAccountSyncChoiceTitle);
        await tester.ensureVisible(title);
        await tester.pumpAndSettle();
        expect(
          tester.getSemantics(title),
          matchesSemantics(
            hasCheckedState: true,
            isChecked: false,
            hasTapAction: true,
            hasEnabledState: true,
            isEnabled: true,
            label: tester.getSemantics(title).label,
          ),
        );
        if (chosen) {
          await tester.tap(title);
          await tester.pumpAndSettle();
        }
        await _confirmRecoveryPhraseAndContinue(tester, AppLocalizationsDe());
        verify(
          () => controller.stagePendingAnonymousEncryptionSetup(
            email: _credentials.email,
            password: _credentials.password,
            salt: _credentials.encryptionSalt,
            syncChosen: chosen,
          ),
        ).called(1);
        if (billing) {
          expect(find.byType(AnonEmailDisplayDialog), findsOneWidget);
          verifyNever(() => controller.resumePendingAnonymousEncryptionSetup());
          verifyNever(() => controller.clearPendingAnonymousEncryptionSetup());
          return;
        }
        verify(
          () => controller.resumePendingAnonymousEncryptionSetup(),
        ).called(1);
        expect(find.byType(AnonEmailDisplayDialog), findsNothing);
        resumed.complete(true);
        await tester.pump();
        await tester.pump();
        expect(find.byType(AnonEmailDisplayDialog), findsOneWidget);
      },
    );
  }

  testWidgets('account creation shows each German stage instead of a bare '
      'spinner', (tester) async {
    final handle = tester.ensureSemantics();
    final credentialService = _MockAnonCredentialService();
    final controller = _MockSettingsSyncController();
    final authService = _MockSyncAuthService();
    await _installSetupAuthority(authService, tester);
    final derivation = Completer<AnonCredentials>();
    final signup = Completer<SyncAuthResult>();
    when(
      () => credentialService.deriveCredentials(any()),
    ).thenAnswer((_) => derivation.future);
    when(() => authService.currentUser).thenReturn(null);
    when(
      () => authService.signUpWithEmail(
        email: _credentials.email,
        password: _credentials.password,
      ),
    ).thenAnswer((_) => signup.future);
    when(
      () => controller.stagePendingAnonymousEncryptionSetup(
        email: _credentials.email,
        password: _credentials.password,
        salt: _credentials.encryptionSalt,
        syncChosen: false,
      ),
    ).thenAnswer((_) async {});

    final container = ProviderContainer(
      overrides: [
        anonAccountCreationProvider.overrideWith(_FixedCreationNotifier.new),
        anonCredentialServiceProvider.overrideWithValue(credentialService),
        settingsSyncControllerProvider.overrideWithValue(controller),
        syncAuthProvider.overrideWithValue(authService),
      ],
    );
    addTearDown(container.dispose);

    await tester.pumpWidget(
      UncontrolledProviderScope(
        container: container,
        child: MaterialApp(
          theme: AppTheme.light,
          locale: const Locale('de'),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(disableAnimations: true),
            child: child!,
          ),
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const AnonAccountSetupScreen(),
        ),
      ),
    );
    expect(
      find.byKey(const ValueKey('anon-account-creation-progress')),
      findsNothing,
    );

    await _confirmRecoveryPhraseAndContinue(tester, l10n);

    List<String> stageLabels() => [
      for (var index = 0; index < 3; index++)
        tester
            .getSemantics(find.byKey(ValueKey('staged-progress-step-$index')))
            .label,
    ];

    expect(stageLabels(), [
      '${l10n.anonAccountSetupStageSecuringPhrase}, '
          '${l10n.stagedProgressStepInProgress}',
      '${l10n.anonAccountSetupStageCreatingAccount}, '
          '${l10n.stagedProgressStepWaiting}',
      '${l10n.anonAccountSetupStagePreparingWorkspace}, '
          '${l10n.stagedProgressStepWaiting}',
    ]);

    derivation.complete(_credentials);
    await tester.pump();
    await tester.pump();

    expect(stageLabels(), [
      '${l10n.anonAccountSetupStageSecuringPhrase}, '
          '${l10n.stagedProgressStepDone}',
      '${l10n.anonAccountSetupStageCreatingAccount}, '
          '${l10n.stagedProgressStepInProgress}',
      '${l10n.anonAccountSetupStagePreparingWorkspace}, '
          '${l10n.stagedProgressStepWaiting}',
    ]);

    container
        .read(localDataPartitionAccessProvider.notifier)
        .setAccess(LocalDataPartitionAccess.switching);
    await tester.pump();

    expect(stageLabels(), [
      '${l10n.anonAccountSetupStageSecuringPhrase}, '
          '${l10n.stagedProgressStepDone}',
      '${l10n.anonAccountSetupStageCreatingAccount}, '
          '${l10n.stagedProgressStepDone}',
      '${l10n.anonAccountSetupStagePreparingWorkspace}, '
          '${l10n.stagedProgressStepInProgress}',
    ]);

    signup.complete(SyncAuthResult.failure('network unavailable'));
    await tester.pump();
    await tester.pump();

    expect(
      find.byKey(const ValueKey('anon-account-creation-progress')),
      findsNothing,
    );
    expect(find.text(l10n.accountCreationFailed), findsOneWidget);
    handle.dispose();
  });
  for (final boundary in ['derivation', 'staging', 'late derivation error']) {
    testWidgets('retired setup cannot sign up after held $boundary', (
      tester,
    ) async {
      final l10n = AppLocalizationsDe();
      final credentialService = _MockAnonCredentialService();
      final controller = _MockSettingsSyncController();
      final authService = _MockSyncAuthService();
      await _installSetupAuthority(authService, tester);
      final deriving = Completer<AnonCredentials>();
      final staging = Completer<void>();
      final enteredStaging = Completer<void>();
      when(() => credentialService.deriveCredentials(any())).thenAnswer(
        (_) => boundary == 'staging'
            ? Future.value(_credentials)
            : deriving.future,
      );
      when(() => authService.currentUser).thenReturn(null);
      when(
        () => controller.stagePendingAnonymousEncryptionSetup(
          email: _credentials.email,
          password: _credentials.password,
          salt: _credentials.encryptionSalt,
          syncChosen: false,
        ),
      ).thenAnswer((_) {
        enteredStaging.complete();
        return boundary == 'staging' ? staging.future : Future<void>.value();
      });
      final container = ProviderContainer(
        overrides: [
          anonAccountCreationProvider.overrideWith(_FixedCreationNotifier.new),
          anonCredentialServiceProvider.overrideWithValue(credentialService),
          settingsSyncControllerProvider.overrideWithValue(controller),
          syncAuthProvider.overrideWithValue(authService),
        ],
      );
      addTearDown(container.dispose);
      await _pumpSetupFixture(tester, container);
      await _confirmRecoveryPhraseAndContinue(tester, l10n);
      if (boundary == 'staging') {
        expect(enteredStaging.isCompleted, isTrue);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      expect(container.read(anonAccountCreationProvider).phrase, isNull);
      if (boundary == 'staging') {
        staging.complete();
      } else if (boundary == 'late derivation error') {
        deriving.completeError(
          StateError('synthetic late credentials refusal'),
        );
      } else {
        deriving.complete(_credentials);
      }
      await tester.pump();
      await tester.pump();
      expect(tester.takeException(), isNull);
      verifyNever(
        () => authService.signUpWithEmail(
          email: _credentials.email,
          password: _credentials.password,
        ),
      );
      if (boundary != 'staging') {
        verifyNever(
          () => controller.stagePendingAnonymousEncryptionSetup(
            email: _credentials.email,
            password: _credentials.password,
            salt: _credentials.encryptionSalt,
            syncChosen: false,
          ),
        );
      }
      expect(container.read(anonAccountCreationProvider).phrase, isNull);
    });
  }

  testWidgets(
    'authority capture failure clears phrase and offers explicit retry',
    (tester) async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final l10n = AppLocalizationsDe();
      final auth = _MockSyncAuthService();
      when(
        () => auth.captureAnonymousSetupAuthority(),
      ).thenThrow(const AuthAnonymousSetupContextChanged());
      final container = ProviderContainer(
        overrides: [
          anonAccountCreationProvider.overrideWith(_FixedCreationNotifier.new),
          syncAuthProvider.overrideWithValue(auth),
        ],
      );
      addTearDown(container.dispose);
      await _pumpSetupFixture(tester, container);
      await _confirmRecoveryPhraseAndContinue(tester, l10n);
      await tester.pump();
      expect(container.read(anonAccountCreationProvider).phrase, isNull);
      expect(find.text(l10n.accountCreationFailed), findsOneWidget);
      expect(find.text(l10n.retry), findsOneWidget);
      final terminal = lines.singleWhere(
        (line) => line.contains('event=auth.anonymous_account_creation.'),
      );
      expect(
        terminal,
        contains('event=auth.anonymous_account_creation.blocked'),
      );
      expect(terminal, contains('reason=setup_context_changed'));
      expect(
        terminal,
        contains('errorCode=anonymous_account_setup_context_changed'),
      );
      expect(tester.takeException(), isNull);
    },
  );
}

Future<void> _confirmRecoveryPhraseAndContinue(
  WidgetTester tester,
  AppLocalizationsDe l10n,
) async {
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

  // The prompt is localized (recoveryPhraseWordNumber), so match it through
  // the German template rather than the English "Word #N:".
  const probe = 987654;
  final template = l10n.recoveryPhraseWordNumber(probe).split('$probe');
  final wordPrompt = RegExp(
    '^${RegExp.escape(template.first)}(\\d+)${RegExp.escape(template.last)}\$',
  );
  final prompts = tester
      .widgetList<Text>(find.byType(Text))
      .map((widget) => widget.data)
      .whereType<String>()
      .where(wordPrompt.hasMatch)
      .toList();
  expect(prompts, hasLength(3));
  for (final prompt in prompts) {
    final position = int.parse(wordPrompt.firstMatch(prompt)!.group(1)!);
    final option = find.text(_phrase[position - 1]).last;
    await tester.ensureVisible(option);
    await tester.tap(option);
    await tester.pump();
  }

  await tester.tap(find.text(l10n.phraseConfirm));
  await tester.pump();
  await tester.pump();
}

Finder _interactiveWithSemanticLabel(String label) {
  return find.byWidgetPredicate(
    (widget) => widget is Interactive && widget.semanticLabel == label,
  );
}

Future<void> _pumpSetupFixture(
  WidgetTester tester,
  ProviderContainer container, {
  Locale locale = const Locale('de'),
}) async {
  await tester.pumpWidget(
    UncontrolledProviderScope(
      container: container,
      child: MaterialApp(
        theme: AppTheme.light,
        locale: locale,
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(context).copyWith(disableAnimations: true),
          child: child!,
        ),
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        home: const AnonAccountSetupScreen(),
      ),
    ),
  );
}
