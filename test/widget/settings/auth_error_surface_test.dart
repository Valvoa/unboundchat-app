// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/sync/crypto_isolate.dart'
    as crypto_isolate;
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/anon_account_setup_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/app_lock_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/set_pin_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/lock_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_event.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/shared/widgets/open_rail/open_rail_switch.dart';
import 'package:unboundchat/features/settings/presentation/widgets/pin_pad.dart';

import '../../helpers/test_app.dart';

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

class _MockSyncAuthService extends Mock implements SyncAuthService {}

class _MockAnonCredentialService extends Mock
    implements AnonCredentialService {}

class _FixedCreationNotifier extends AnonAccountCreationNotifier {
  @override
  AnonAccountCreationState build() {
    return const AnonAccountCreationState(phrase: _phrase);
  }

  @override
  void generatePhrase() {}
}

class _FixedRecoveryNotifier extends AnonAccountRecoveryNotifier {
  _FixedRecoveryNotifier(this._getCredentials);

  final Future<AnonCredentials?> Function() _getCredentials;

  @override
  AnonAccountRecoveryState build() {
    return const AnonAccountRecoveryState(
      words: _phrase,
      wordValidation: [
        true,
        true,
        true,
        true,
        true,
        true,
        true,
        true,
        true,
        true,
        true,
        true,
      ],
      isValid: true,
    );
  }

  @override
  Future<AnonCredentials?> getCredentials() => _getCredentials();

  @override
  List<String> getSuggestions(String prefix) => const [];

  @override
  void reset() {}
}

class _TestAppLockService extends AppLockService {
  _TestAppLockService(
    this._authenticate, {
    this.mode = AppLockMode.biometric,
    this.pinVerificationResult = true,
    this.unlockResult,
    this.pinSetter,
    super.secureStorage,
  });

  Future<AppLockPinChangeProof?>? verification;
  @override
  Future<AppLockPinChangeProof?> authorizePinChange(
    String pin, {
    bool Function()? requestIsCurrent,
  }) => verification = super.authorizePinChange(
    pin,
    requestIsCurrent: requestIsCurrent,
  );

  final Future<bool> Function() _authenticate;
  final AppLockMode mode;
  final bool pinVerificationResult;
  final bool? unlockResult;
  final Future<bool> Function(String pin)? pinSetter;
  int verifyPinCalls = 0;
  int unlockCalls = 0;
  int setPinCalls = 0;
  int discardPinSetupCalls = 0;
  final List<bool> pinSetupIntents = <bool>[];

  @override
  Future<void> discardUnconfirmedPinSetup() async {
    discardPinSetupCalls++;
  }

  @override
  AppLockState build() {
    return const AppLockState(
      settings: AppLockSettings(mode: AppLockMode.biometric),
      biometricsAvailable: true,
      authenticationAvailabilityKnown: true,
      isResolved: true,
    ).copyWith(settings: AppLockSettings(mode: mode));
  }

  // These tests own prompt timing/errors; real capability recovery is covered
  // by lock_screen_fallback_test with the real service and platform boundary.
  @override
  Future<bool> recoverUnprotectedBiometricLock() async => false;

  @override
  Future<int> getPinLength() async => 4;

  @override
  Future<bool> authenticateWithBiometrics() => _authenticate();

  @override
  Future<bool> hasPin() async => false;

  @override
  Future<bool> setPin(
    String pin, {
    bool forSetup = false,
    AppLockPinChangeProof? changeProof,
    bool Function()? requestIsCurrent,
  }) {
    setPinCalls++;
    pinSetupIntents.add(forSetup);
    return pinSetter?.call(pin) ?? Future<bool>.value(true);
  }

  @override
  Future<bool> verifyPin(String pin) async {
    verifyPinCalls++;
    return pinVerificationResult;
  }

  @override
  Future<bool> unlock({
    String? pin,
    bool biometricAuthenticated = false,
  }) async {
    unlockCalls++;
    return unlockResult ?? biometricAuthenticated;
  }
}

class _MarkedAuthException implements Exception {
  const _MarkedAuthException(this.marker);

  final String marker;

  @override
  String toString() => marker;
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
  final l10n = AppLocalizationsEn();
  late List<String> emittedLines;
  Future<void> enterSetPinStep(
    WidgetTester tester,
    String pin, {
    _TestAppLockService? pinAuthority,
  }) async {
    for (final digit in pin.split('')) {
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1, character: digit);
      await tester.pump();
    }
    if (pinAuthority == null) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    } else {
      await tester.runAsync(() async {
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await pinAuthority.verification;
      });
    }
    await tester.pump();
  }

  setUp(() async {
    await initTestPreferences();
    emittedLines = [];
    AppLogger.instance.installSessionSink(emittedLines.add);
  });

  tearDown(() {
    AppLogger.instance.clearSessionSink();
    debugDefaultTargetPlatformOverride = null;
  });

  test('settings auth result preserves the service failure code', () {
    final result = SettingsSyncAuthResult.fromService(
      SyncAuthResult.failure(
        'provider detail must not be logged',
        errorCode: AppErrorCode.authEmailNotConfirmed,
      ),
    );
    expect(result.errorCode, AppErrorCode.authEmailNotConfirmed);
  });

  group('AuthMethodScreen', () {
    testWidgets('Google provider error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'GOOGLE_PROVIDER_RAW_MARKER';
      final controller = _MockSettingsSyncController();
      when(() => controller.signInWithGoogle()).thenAnswer(
        (_) async => const SettingsSyncAuthResult(
          success: false,
          error: marker,
          isNewUser: false,
        ),
      );

      await _pumpAuthMethod(tester, controller);
      await tester.tap(find.text(l10n.continueWithGoogle));
      await tester.pump();

      _expectLocalizedFailure(
        l10n.signInFailed,
        marker,
        LogEvents.authGoogleSignInFailed,
        emittedLines,
      );
    });

    for (final entry in {
      AppErrorCode.syncAuthNetworkUnavailable: (
        '${l10n.noInternetConnection}. ${l10n.startupTryAgain}',
        LogEvents.authGoogleSignInDegraded,
      ),
      AppErrorCode.syncAuthServiceUnavailable: (
        l10n.authServiceUnavailable,
        LogEvents.authGoogleSignInDegraded,
      ),
      AppErrorCode.syncAuthInvalidCredentials: (
        l10n.authInvalidCredentials,
        LogEvents.authGoogleSignInBlocked,
      ),
      AppErrorCode.syncAuthOutcomeUnknown: (
        l10n.authGoogleSignInExpired,
        LogEvents.authGoogleSignInTimedOut,
      ),
      AppErrorCode.syncAuthLaunchFailed: (
        l10n.authBrowserUnavailable,
        LogEvents.authGoogleSignInFailed,
      ),
      AppErrorCode.syncAuthLaunchTimedOut: (
        l10n.authGoogleSignInExpired,
        LogEvents.authGoogleSignInTimedOut,
      ),
      AppErrorCode.syncAuthCallbackTimedOut: (
        l10n.authGoogleSignInExpired,
        LogEvents.authGoogleSignInTimedOut,
      ),
      AppErrorCode.syncAuthCancelled: (
        l10n.googleConnectorAuthCancelled,
        LogEvents.authGoogleSignInCancelled,
      ),
    }.entries) {
      testWidgets(
        'Google ${entry.key} leaves spinner with specific localized error',
        (tester) async {
          final controller = _MockSettingsSyncController();
          when(() => controller.signInWithGoogle()).thenAnswer(
            (_) async => SettingsSyncAuthResult(
              success: false,
              error: 'private-canary',
              errorCode: entry.key,
              isNewUser: false,
            ),
          );
          await _pumpAuthMethod(tester, controller);
          await tester.tap(find.text(l10n.continueWithGoogle));
          await tester.pump();
          _expectLocalizedFailure(
            entry.value.$1,
            'private-canary',
            entry.value.$2,
            emittedLines,
            errorCodePrefix: entry.key,
          );
          await tester.tap(find.text(l10n.continueWithGoogle));
          await tester.pump();
          verify(() => controller.signInWithGoogle()).called(2);
        },
      );
    }

    testWidgets('Google refusal that outlives the screen is still logged', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      final pending = Completer<SettingsSyncAuthResult>();
      when(
        () => controller.signInWithGoogle(),
      ).thenAnswer((_) => pending.future);
      await _pumpAuthMethod(tester, controller);
      await tester.tap(find.text(l10n.continueWithGoogle));
      await tester.pump();
      // The flow's own partition cutover replaces the whole route tree.
      await tester.pumpWidget(const SizedBox());
      pending.complete(
        const SettingsSyncAuthResult(
          success: false,
          error: 'private-canary',
          errorCode: AppErrorCode.syncAuthServiceUnavailable,
          isNewUser: false,
        ),
      );
      await tester.pump();
      final lines = _eventLines(
        emittedLines,
        LogEvents.authGoogleSignInDegraded,
      );
      expect(lines, hasLength(1));
      expect(
        lines.single,
        contains('errorCode=${AppErrorCode.syncAuthServiceUnavailable}'),
      );
      expect(lines.single, isNot(contains('private-canary')));
    });

    testWidgets('thrown Google SDK error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'GOOGLE_SDK_THROW_MARKER';
      final controller = _MockSettingsSyncController();
      when(
        () => controller.signInWithGoogle(),
      ).thenAnswer((_) async => throw const _MarkedAuthException(marker));

      await _pumpAuthMethod(tester, controller);
      await tester.tap(find.text(l10n.continueWithGoogle));
      await tester.pump();

      _expectLocalizedFailure(
        l10n.signInFailed,
        marker,
        LogEvents.authGoogleSignInFailed,
        emittedLines,
      );
    });

    testWidgets('Apple provider error is localized and safely logged', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      const marker = 'APPLE_PROVIDER_RAW_MARKER';
      final controller = _MockSettingsSyncController();
      when(() => controller.signInWithApple()).thenAnswer(
        (_) async => const SettingsSyncAuthResult(
          success: false,
          error: marker,
          isNewUser: false,
        ),
      );

      await _pumpAuthMethod(tester, controller);
      await tester.tap(find.text(l10n.continueWithApple));
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;

      _expectLocalizedFailure(
        l10n.signInFailed,
        marker,
        LogEvents.authAppleSignInFailed,
        emittedLines,
      );
    });

    testWidgets('thrown Apple SDK error is localized and safely logged', (
      tester,
    ) async {
      debugDefaultTargetPlatformOverride = TargetPlatform.macOS;
      const marker = 'APPLE_SDK_THROW_MARKER';
      final controller = _MockSettingsSyncController();
      when(
        () => controller.signInWithApple(),
      ).thenAnswer((_) async => throw const _MarkedAuthException(marker));

      await _pumpAuthMethod(tester, controller);
      await tester.tap(find.text(l10n.continueWithApple));
      await tester.pump();
      debugDefaultTargetPlatformOverride = null;

      _expectLocalizedFailure(
        l10n.signInFailed,
        marker,
        LogEvents.authAppleSignInFailed,
        emittedLines,
      );
    });
  });

  group('EmailAuthScreen', () {
    testWidgets('provider error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'EMAIL_PROVIDER_RAW_MARKER';
      final authService = _MockSyncAuthService();
      when(
        () => authService.signInWithEmail(
          email: 'person@example.com',
          password: 'password123',
        ),
      ).thenAnswer((_) async => SyncAuthResult.failure(marker));

      await _pumpEmailAuth(tester, authService);
      await _submitEmailForm(tester, l10n);

      _expectLocalizedFailure(
        l10n.authenticationFailed,
        marker,
        LogEvents.authEmailAuthenticationFailed,
        emittedLines,
      );
    });

    testWidgets('thrown SDK error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'EMAIL_SDK_THROW_MARKER';
      final authService = _MockSyncAuthService();
      when(
        () => authService.signInWithEmail(
          email: 'person@example.com',
          password: 'password123',
        ),
      ).thenAnswer((_) async => throw const _MarkedAuthException(marker));

      await _pumpEmailAuth(tester, authService);
      await _submitEmailForm(tester, l10n);

      _expectLocalizedFailure(
        l10n.authenticationFailed,
        marker,
        LogEvents.authEmailAuthenticationFailed,
        emittedLines,
      );
    });
  });

  group('EmailAuthScreen confirmation-required signup', () {
    testWidgets('renders the check-your-inbox state with a way back', (
      tester,
    ) async {
      final authService = _MockSyncAuthService();
      when(
        () => authService.signUpWithEmail(
          email: 'person@example.com',
          password: 'password123',
        ),
      ).thenAnswer(
        (_) async => SyncAuthResult.signUpConfirmationRequired(
          email: 'person@example.com',
          alreadyRegisteredAmbiguous: false,
        ),
      );

      await _pumpEmailAuth(tester, authService, initiallySignUp: true);
      await _submitSignUpForm(tester, l10n);

      expect(find.text(l10n.confirmEmailDescription), findsOneWidget);
      expect(find.text('person@example.com'), findsOneWidget);
      expect(find.text(l10n.authenticationFailed), findsNothing);
      expect(find.byType(TextFormField), findsNothing);

      await tester.tap(_interactiveWithSemanticLabel(l10n.backToSignIn));
      await tester.pump();

      expect(find.text(l10n.confirmEmailDescription), findsNothing);
      expect(_interactiveWithSemanticLabel(l10n.signIn), findsOneWidget);
    });

    testWidgets('already-registered reply keeps the neutral copy', (
      tester,
    ) async {
      final authService = _MockSyncAuthService();
      when(
        () => authService.signUpWithEmail(
          email: 'person@example.com',
          password: 'password123',
        ),
      ).thenAnswer(
        (_) async => SyncAuthResult.signUpConfirmationRequired(
          email: 'person@example.com',
          alreadyRegisteredAmbiguous: true,
        ),
      );

      await _pumpEmailAuth(tester, authService, initiallySignUp: true);
      await _submitSignUpForm(tester, l10n);

      expect(find.text(l10n.confirmEmailMaybeRegistered), findsOneWidget);
      expect(find.text(l10n.confirmEmailDescription), findsNothing);
    });

    testWidgets('unconfirmed sign-in shows the confirm-first message', (
      tester,
    ) async {
      const marker = 'EMAIL_NOT_CONFIRMED_RAW_MARKER';
      final authService = _MockSyncAuthService();
      when(
        () => authService.signInWithEmail(
          email: 'person@example.com',
          password: 'password123',
        ),
      ).thenAnswer(
        (_) async => SyncAuthResult.failure(
          marker,
          errorCode: AppErrorCode.authEmailNotConfirmed,
        ),
      );

      await _pumpEmailAuth(tester, authService);
      await _submitEmailForm(tester, l10n);

      _expectLocalizedFailure(
        l10n.emailNotConfirmed,
        marker,
        LogEvents.authEmailAuthenticationFailed,
        emittedLines,
      );
    });
  });

  group('AnonAccountSetupScreen', () {
    testWidgets('continue needs both a revealed phrase and an acknowledgment', (
      tester,
    ) async {
      await _pumpAnonSetup(
        tester,
        credentialService: _MockAnonCredentialService(),
        controller: _MockSettingsSyncController(),
        authService: _MockSyncAuthService(),
      );
      final continueButton = _interactiveWithSemanticLabel(l10n.continueButton);
      expect(tester.widget<Interactive>(continueButton).enabled, isFalse);

      await tester.ensureVisible(find.text(l10n.saveRecoveryPhrase).last);
      await tester.tap(_interactiveWithSemanticLabel(l10n.saveRecoveryPhrase));
      await tester.pump();
      expect(tester.widget<Interactive>(continueButton).enabled, isFalse);

      await tester.ensureVisible(find.text(l10n.showPhrase));
      await tester.tap(find.text(l10n.showPhrase));
      await tester.pump();
      expect(tester.widget<Interactive>(continueButton).enabled, isTrue);

      await tester.tap(find.text(l10n.hidePhrase));
      await tester.pump();
      expect(tester.widget<Interactive>(continueButton).enabled, isFalse);
    });

    testWidgets('provider error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'ANON_SIGN_UP_PROVIDER_MARKER';
      final credentialService = _MockAnonCredentialService();
      final controller = _MockSettingsSyncController();
      final authService = _MockSyncAuthService();
      when(
        () => credentialService.deriveCredentials(any()),
      ).thenAnswer((_) async => _credentials);
      _stubAnonymousSetup(controller, authService);
      when(
        () => authService.signUpWithEmail(
          email: _credentials.email,
          password: _credentials.password,
        ),
      ).thenAnswer((_) async => SyncAuthResult.failure(marker));

      await _pumpAnonSetup(
        tester,
        credentialService: credentialService,
        controller: controller,
        authService: authService,
      );
      await _confirmRecoveryPhraseAndContinue(tester, l10n);

      _expectLocalizedFailure(
        l10n.accountCreationFailed,
        marker,
        LogEvents.authAnonymousAccountCreationFailed,
        emittedLines,
      );
    });

    testWidgets('thrown credential error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'ANON_DERIVATION_THROW_MARKER';
      final credentialService = _MockAnonCredentialService();
      final controller = _MockSettingsSyncController();
      final authService = _MockSyncAuthService();
      when(
        () => credentialService.deriveCredentials(any()),
      ).thenAnswer((_) async => throw const _MarkedAuthException(marker));

      await _pumpAnonSetup(
        tester,
        credentialService: credentialService,
        controller: controller,
        authService: authService,
      );
      await _confirmRecoveryPhraseAndContinue(tester, l10n);

      _expectLocalizedFailure(
        l10n.accountCreationFailed,
        marker,
        LogEvents.authAnonymousAccountCreationFailed,
        emittedLines,
      );
    });
  });

  group('RecoveryPhraseEntryScreen', () {
    testWidgets('account-not-found provider error keeps its specific message', (
      tester,
    ) async {
      const marker = 'RECOVERY_ACCOUNT_LOOKUP_MARKER';
      final authService = _MockSyncAuthService();
      when(
        () => authService.signInWithEmail(
          email: _credentials.email,
          password: _credentials.password,
        ),
      ).thenAnswer(
        (_) async =>
            SyncAuthResult.failure('Invalid login credentials $marker'),
      );

      await _pumpRecovery(
        tester,
        authService: authService,
        getCredentials: () async => _credentials,
      );
      await _tapRecover(tester, l10n);

      _expectLocalizedFailure(
        l10n.recoveryPhraseAccountNotFound,
        marker,
        LogEvents.authRecoveryPhraseAccountNotFound,
        emittedLines,
      );
    });

    testWidgets('generic provider error uses the recovery failure message', (
      tester,
    ) async {
      const marker = 'RECOVERY_PROVIDER_RAW_MARKER';
      final authService = _MockSyncAuthService();
      when(
        () => authService.signInWithEmail(
          email: _credentials.email,
          password: _credentials.password,
        ),
      ).thenAnswer((_) async => SyncAuthResult.failure(marker));

      await _pumpRecovery(
        tester,
        authService: authService,
        getCredentials: () async => _credentials,
      );
      await _tapRecover(tester, l10n);

      _expectLocalizedFailure(
        l10n.accountRecoveryFailed,
        marker,
        LogEvents.authAccountRecoveryFailed,
        emittedLines,
      );
    });

    testWidgets('credential-like exception content never reaches the logger', (
      tester,
    ) async {
      const marker =
          'abandon ability able about above absent RECOVERY_SECRET_MARKER';
      final authService = _MockSyncAuthService();

      await _pumpRecovery(
        tester,
        authService: authService,
        getCredentials: () async => throw const _MarkedAuthException(marker),
      );
      await _tapRecover(tester, l10n);

      _expectLocalizedFailure(
        l10n.accountRecoveryFailed,
        marker,
        LogEvents.authAccountRecoveryFailed,
        emittedLines,
      );
      final eventLine = _eventLines(
        emittedLines,
        LogEvents.authAccountRecoveryFailed,
      ).single;
      for (final word in _phrase) {
        expect(eventLine, isNot(contains(word)));
      }
      expect(eventLine, contains('cause=ApplicationError'));
    });
  });

  group('AppLockSettingsScreen', () {
    testWidgets('cancel during save does not later pop the settings route', (
      tester,
    ) async {
      final save = Completer<bool>();
      final service = _TestAppLockService(
        () async => false,
        mode: AppLockMode.disabled,
        pinSetter: (pin) => save.future,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            appLockServiceProvider.overrideWith(() => service),
            sharedFeatureUnlockedProvider.overrideWith((ref, feature) => true),
          ],
          child: const AppLockSettingsScreen(),
        ),
      );
      await tester.pump();
      await tester.tap(find.byType(OpenRailSwitch));
      await tester.pumpAndSettle();
      await enterSetPinStep(tester, '1234');
      await enterSetPinStep(tester, '1234');
      expect(tester.widget<PinPad>(find.byType(PinPad)).enabled, isFalse);
      await tester.ensureVisible(find.text(l10n.cancel).last);
      await tester.tap(find.text(l10n.cancel).last);
      // Resolve during the dismissal animation, while its context is mounted.
      save.complete(true);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(service.discardPinSetupCalls, 1);
      expect(service.pinSetupIntents, [isTrue]);
      expect(find.byType(SetPinScreen), findsNothing);
      expect(find.byType(AppLockSettingsScreen), findsOneWidget);
    });

    testWidgets('PIN save timeout is shown as unknown, not failed', (
      tester,
    ) async {
      final l10n = AppLocalizationsDe();
      tester.view.physicalSize = const Size(360, 640);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      final save = Completer<bool>();
      final service = _TestAppLockService(
        () async => false,
        mode: AppLockMode.disabled,
        pinSetter: (pin) => save.future,
      );

      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('de'),
          overrides: [
            appLockServiceProvider.overrideWith(() => service),
            sharedFeatureUnlockedProvider.overrideWith((ref, feature) => true),
          ],
          child: const AppLockSettingsScreen(),
        ),
      );
      await tester.pump();

      await tester.ensureVisible(find.byType(OpenRailSwitch));
      await tester.pumpAndSettle();
      await tester.tap(find.byType(OpenRailSwitch));
      await tester.pumpAndSettle();
      await enterSetPinStep(tester, '1234');
      await enterSetPinStep(tester, '1234');
      await tester.pump(
        InteractionBudgets.storage + const Duration(milliseconds: 1),
      );

      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(service.setPinCalls, 1);
      expect(service.pinSetupIntents, [isTrue]);
      expect(service.discardPinSetupCalls, 1);
      expect(find.text(l10n.appLockPinChangeOutcomeUnknown), findsOneWidget);
      expect(
        tester
            .renderObject<RenderParagraph>(
              find.text(l10n.appLockPinChangeOutcomeUnknown),
            )
            .didExceedMaxLines,
        isFalse,
      );
      expect(find.text(l10n.failedToSetPin), findsNothing);

      await tester.ensureVisible(find.text(l10n.cancel).last);
      await tester.tap(find.text(l10n.cancel).last);
      await tester.pumpAndSettle();
      expect(service.discardPinSetupCalls, 1);
      save.complete(true);
      await tester.pump();
    });

    testWidgets('active PIN change uses replacement intent', (tester) async {
      final secure = <String, String>{};
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = call.arguments as Map;
            final key = args['key'] as String?;
            if (call.method == 'read') return secure[key];
            if (call.method == 'write') secure[key!] = args['value'] as String;
            if (call.method == 'delete') secure.remove(key);
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      final storage = SecureStorageService(
        argon2idParameters: const crypto_isolate.Argon2idParameters(
          memoryKiB: 64,
          iterations: 1,
          parallelism: 1,
        ),
      );
      await tester.runAsync(() => storage.saveAppLockPinVerifier('1234'));
      final service = _TestAppLockService(
        () async => false,
        mode: AppLockMode.pin,
        secureStorage: storage,
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [appLockServiceProvider.overrideWith(() => service)],
          child: const AppLockSettingsScreen(),
        ),
      );
      await tester.pump();

      await tester.ensureVisible(find.text(l10n.changePin));
      await tester.pumpAndSettle();
      await tester.tap(find.text(l10n.changePin));
      await tester.pumpAndSettle();
      await enterSetPinStep(tester, '1234', pinAuthority: service);
      await tester.pumpAndSettle();
      await enterSetPinStep(tester, '567890');
      await enterSetPinStep(tester, '567890');
      await tester.pumpAndSettle();

      expect(service.pinSetupIntents, [isFalse]);
      expect(service.discardPinSetupCalls, 0);
      expect(find.byType(SetPinScreen), findsNothing);
    });
  });

  group('LockScreen', () {
    testWidgets('PIN and biometric modes show separate unlock controls', (
      tester,
    ) async {
      final pin = _TestAppLockService(() async => false, mode: AppLockMode.pin);
      await _pumpLock(tester, pin);
      expect(find.text('1'), findsOneWidget);
      expect(find.text(l10n.unlockWithBiometrics), findsNothing);
      expect(find.bySemanticsLabel(l10n.useBiometricsToUnlock), findsNothing);

      await tester.pumpWidget(const SizedBox.shrink());
      final biometric = _TestAppLockService(() async => false);
      await _pumpLock(tester, biometric);
      expect(find.text('1'), findsNothing);
      expect(find.text(l10n.unlockWithBiometrics), findsOneWidget);
    });

    testWidgets('PIN entry asks the service to unlock only once', (
      tester,
    ) async {
      var onUnlockCalls = 0;
      final service = _TestAppLockService(
        () async => false,
        mode: AppLockMode.pin,
        unlockResult: true,
      );

      await _pumpLock(tester, service, onUnlock: () => onUnlockCalls++);
      for (final digit in const ['1', '2', '3', '4']) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }

      expect(service.verifyPinCalls, 0);
      expect(service.unlockCalls, 1);
      await tester.pump(const Duration(milliseconds: 450));
      await tester.pump(const Duration(milliseconds: 600));
      expect(onUnlockCalls, 1);
    });

    testWidgets('PIN entry never calls onUnlock when unlock returns false', (
      tester,
    ) async {
      var onUnlockCalls = 0;
      final service = _TestAppLockService(
        () async => false,
        mode: AppLockMode.pin,
        pinVerificationResult: true,
        unlockResult: false,
      );

      await _pumpLock(tester, service, onUnlock: () => onUnlockCalls++);
      for (final digit in const ['1', '2', '3', '4']) {
        await tester.tap(find.text(digit));
        await tester.pump();
      }

      expect(service.unlockCalls, 1);
      expect(onUnlockCalls, 0);
      expect(find.text(l10n.appLockUnlockFailed), findsOneWidget);
      await tester.pump(const Duration(milliseconds: 500));
    });

    testWidgets('false biometric result shows localized failure without an '
        'error line', (tester) async {
      var calls = 0;
      final service = _TestAppLockService(() async {
        calls++;
        return false;
      });

      await _pumpLock(tester, service);
      expect(calls, 1);
      await tester.tap(find.text(l10n.unlockWithBiometrics));
      await tester.pump();

      expect(calls, 2);
      expect(find.text(l10n.biometricAuthenticationFailed), findsOneWidget);
      // A false result (rejection or cancel) is logged by the service with
      // its reason; the screen must not add an ERROR for it (chatapp-hx98.6).
      expect(
        _eventLines(emittedLines, LogEvents.authBiometricAuthenticationFailed),
        isEmpty,
      );
    });

    testWidgets('thrown biometric SDK error is localized and safely logged', (
      tester,
    ) async {
      const marker = 'BIOMETRIC_SDK_THROW_MARKER';
      var calls = 0;
      final service = _TestAppLockService(() async {
        calls++;
        if (calls == 1) return false;
        throw const _MarkedAuthException(marker);
      });

      await _pumpLock(tester, service);
      await tester.tap(find.text(l10n.unlockWithBiometrics));
      await tester.pump();

      _expectLocalizedFailure(
        l10n.biometricAuthenticationFailed,
        marker,
        LogEvents.authBiometricAuthenticationFailed,
        emittedLines,
      );
    });
  });
}

Future<void> _pumpAuthMethod(
  WidgetTester tester,
  SettingsSyncController controller,
) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [settingsSyncControllerProvider.overrideWithValue(controller)],
      child: const AuthMethodScreen(),
    ),
  );
  await tester.pump();
}

Future<void> _pumpEmailAuth(
  WidgetTester tester,
  SyncAuthService authService, {
  bool initiallySignUp = false,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [syncAuthProvider.overrideWithValue(authService)],
      child: EmailAuthScreen(initiallySignUp: initiallySignUp),
    ),
  );
  await tester.pump();
}

Future<void> _submitSignUpForm(
  WidgetTester tester,
  AppLocalizationsEn l10n,
) async {
  await tester.enterText(
    find.byType(TextFormField).at(0),
    'person@example.com',
  );
  await tester.enterText(find.byType(TextFormField).at(1), 'password123');
  await tester.enterText(find.byType(TextFormField).at(2), 'password123');
  final action = _interactiveWithSemanticLabel(l10n.createAccount);
  await tester.ensureVisible(action);
  await tester.tap(action);
  await tester.pump();
}

Future<void> _submitEmailForm(
  WidgetTester tester,
  AppLocalizationsEn l10n,
) async {
  await tester.enterText(
    find.byType(TextFormField).at(0),
    'person@example.com',
  );
  await tester.enterText(find.byType(TextFormField).at(1), 'password123');
  await tester.tap(_interactiveWithSemanticLabel(l10n.signIn));
  await tester.pump();
}

void _stubAnonymousSetup(
  _MockSettingsSyncController controller,
  _MockSyncAuthService authService,
) {
  when(() => authService.currentUser).thenReturn(null);
  when(
    () => controller.stagePendingAnonymousEncryptionSetup(
      email: _credentials.email,
      password: _credentials.password,
      salt: _credentials.encryptionSalt,
      syncChosen: false,
    ),
  ).thenAnswer((_) async {});
}

Future<void> _pumpAnonSetup(
  WidgetTester tester, {
  required AnonCredentialService credentialService,
  required SettingsSyncController controller,
  required SyncAuthService authService,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        anonAccountCreationProvider.overrideWith(_FixedCreationNotifier.new),
        anonCredentialServiceProvider.overrideWithValue(credentialService),
        settingsSyncControllerProvider.overrideWithValue(controller),
        syncAuthProvider.overrideWithValue(authService),
      ],
      child: const AnonAccountSetupScreen(),
    ),
  );
  await tester.pump();
}

Future<void> _confirmRecoveryPhraseAndContinue(
  WidgetTester tester,
  AppLocalizationsEn l10n,
) async {
  await tester.ensureVisible(find.text(l10n.showPhrase));
  await tester.tap(find.text(l10n.showPhrase));
  await tester.pump();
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
  await tester.pumpAndSettle();
}

Future<void> _pumpRecovery(
  WidgetTester tester, {
  required SyncAuthService authService,
  required Future<AnonCredentials?> Function() getCredentials,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [
        anonAccountRecoveryProvider.overrideWith(
          () => _FixedRecoveryNotifier(getCredentials),
        ),
        syncAuthProvider.overrideWithValue(authService),
      ],
      child: const RecoveryPhraseEntryScreen(),
    ),
  );
  await tester.pump();
}

Future<void> _tapRecover(WidgetTester tester, AppLocalizationsEn l10n) async {
  final recoverButton = _interactiveWithSemanticLabel(l10n.recoverAccount);
  await tester.ensureVisible(recoverButton);
  await tester.tap(recoverButton);
  await tester.pump();
}

Future<void> _pumpLock(
  WidgetTester tester,
  _TestAppLockService service, {
  VoidCallback? onUnlock,
}) async {
  await tester.pumpWidget(
    createTestApp(
      overrides: [appLockServiceProvider.overrideWith(() => service)],
      child: LockScreen(onUnlock: onUnlock ?? () {}),
    ),
  );
  await tester.pump();
}

void _expectLocalizedFailure(
  String localizedMessage,
  String marker,
  LogEvent event,
  List<String> emittedLines, {
  String errorCodePrefix = 'auth_',
}) {
  expect(find.text(localizedMessage), findsOneWidget);
  expect(find.textContaining(marker), findsNothing);
  final lines = _eventLines(emittedLines, event);
  expect(lines, hasLength(1));
  expect(lines.single, isNot(contains(marker)));
  if (event == LogEvents.authGoogleSignInDegraded ||
      event == LogEvents.authGoogleSignInBlocked ||
      event == LogEvents.authGoogleSignInFailed ||
      event == LogEvents.authGoogleSignInTimedOut ||
      event == LogEvents.authGoogleSignInCancelled ||
      event == LogEvents.authAppleSignInFailed ||
      event == LogEvents.authEmailAuthenticationFailed) {
    expect(lines.single, contains('reason='));
    expect(lines.single, contains('errorRuntimeType='));
    expect(lines.single, contains('errorCode=$errorCodePrefix'));
    expect(lines.single, contains('elapsedMs='));
  }
}

List<String> _eventLines(List<String> lines, LogEvent event) {
  return lines.where((line) => line.contains('event=${event.id}')).toList();
}

Finder _interactiveWithSemanticLabel(String label) {
  return find.byWidgetPredicate(
    (widget) =>
        (widget is Interactive && widget.semanticLabel == label) ||
        (widget is CtaButton && widget.label == label),
  );
}
