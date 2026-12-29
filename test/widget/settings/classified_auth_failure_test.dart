// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/test_app.dart';

class _Auth extends Mock implements SyncAuthService {}

class _Controller extends Mock implements SettingsSyncController {}

void main() {
  final l10n = AppLocalizationsEn();
  final lines = <String>[];
  const canary = 'PRIVATE_PROVIDER_DETAIL';
  setUp(() async {
    await initTestPreferences();
    lines.clear();
    AppLogger.instance.installSessionSink(lines.add);
  });
  tearDown(() {
    AppLogger.instance.clearSessionSink();
  });

  final messages = {
    AppErrorCode.syncAuthAccountExists:
        'This e-mail already has an account. Sign in instead.',
    AppErrorCode.syncAuthInvalidCredentials:
        'The email or password is incorrect. Use Forgot password to reset it.',
    AppErrorCode.syncAuthKeyringLocked: l10n.startupStorageUnavailableBody,
    AppErrorCode.syncAuthKeyringUnavailable: l10n.startupStorageUnavailableBody,
    AppErrorCode.syncAuthSecureStorageFailed:
        'Secure storage could not save your sign-in. Restart the app. If this continues, contact support.',
    AppErrorCode.syncAuthLaunchFailed:
        'Could not open the sign-in browser. Set a default web browser, then try again.',
    AppErrorCode.syncGoogleUiUnavailable:
        'Could not open the sign-in browser. Set a default web browser, then try again.',
    AppErrorCode.syncAuthListenerFailed:
        'The app could not receive the sign-in callback. Close and reopen UnboundChat, then try again.',
    AppErrorCode.syncAuthCallbackRejected:
        'The sign-in callback was rejected. Start sign-in again in this app.',
    AppErrorCode.syncAuthExchangeFailed:
        'The sign-in code could not be exchanged. Start sign-in again. If this continues, contact support.',
    AppErrorCode.syncGoogleClientConfiguration:
        'Google sign-in is not configured correctly. Use email sign-in or contact support.',
    AppErrorCode.syncGoogleProviderConfiguration:
        'Google sign-in is not configured correctly. Use email sign-in or contact support.',
    AppErrorCode.syncGoogleUserMismatch:
        'Google returned a different account. Start sign-in again and choose the intended account.',
    AppErrorCode.syncGoogleProviderFailed:
        'The sign-in provider could not complete the request. Try again or use another sign-in method.',
    AppErrorCode.syncGoogleMissingToken:
        'The sign-in provider could not complete the request. Try again or use another sign-in method.',
    AppErrorCode.syncAuthProviderResponseInvalid:
        'The sign-in provider could not complete the request. Try again or use another sign-in method.',
    AppErrorCode.syncAuthProviderRejected:
        'The sign-in provider could not complete the request. Try again or use another sign-in method.',
    AppErrorCode.syncAuthSessionRejected:
        'The sign-in provider could not complete the request. Try again or use another sign-in method.',
    AppErrorCode.syncAuthServiceUnavailable:
        'The sign-in service is unavailable. Try again later. If this continues, contact support.',
    AppErrorCode.syncAuthProfileUnavailable:
        'Your account profile could not be loaded. Try again. If this continues, contact support.',
    AppErrorCode.syncAuthProfilePermissionDenied:
        'Your account profile could not be loaded. Try again. If this continues, contact support.',
    AppErrorCode.syncAuthStateInvalid:
        'The app could not prepare your account on this device. Close and reopen UnboundChat. If this continues, contact support.',
    AppErrorCode.syncAuthUnexpectedException:
        'The app could not prepare your account on this device. Close and reopen UnboundChat. If this continues, contact support.',
    AppErrorCode.syncAuthPartitionUnavailable:
        'The app could not prepare your account on this device. Close and reopen UnboundChat. If this continues, contact support.',
    AppErrorCode.syncAuthCleanupPending:
        'The app could not prepare your account on this device. Close and reopen UnboundChat. If this continues, contact support.',
    AppErrorCode.syncAuthWeakPassword:
        'This password is too weak. Choose a longer password with letters, numbers and symbols.',
    AppErrorCode.syncAuthInProgress:
        'Sign-in is already in progress. Finish or cancel it before trying again.',
    AppErrorCode.syncAuthNetworkUnavailable:
        '${l10n.noInternetConnection}. ${l10n.startupTryAgain}',
    AppErrorCode.syncAuthRateLimited: l10n.byocRateLimited,
    AppErrorCode.authEmailNotConfirmed: l10n.emailNotConfirmed,
    AppErrorCode.syncAuthLaunchTimedOut: l10n.hermesProblemTimedOut,
    AppErrorCode.syncAuthCallbackTimedOut: l10n.authGoogleSignInExpired,
    AppErrorCode.syncAuthOutcomeUnknown: l10n.hermesProblemTimedOut,
    AppErrorCode.syncAuthCancelled: l10n.googleConnectorAuthCancelled,
    AppErrorCode.syncGoogleInterrupted: l10n.googleConnectorAuthCancelled,
  };

  for (final entry in messages.entries) {
    for (final google in [false, true]) {
      testWidgets('${google ? 'Google' : 'Email'} shows ${entry.key}', (
        tester,
      ) async {
        final auth = _Auth();
        final controller = _Controller();
        when(
          () => auth.signInWithEmail(
            email: any(named: 'email'),
            password: any(named: 'password'),
          ),
        ).thenAnswer(
          (_) async => SyncAuthResult.failure(canary, errorCode: entry.key),
        );
        when(() => controller.signInWithGoogle()).thenAnswer(
          (_) async => SettingsSyncAuthResult(
            success: false,
            error: canary,
            errorCode: entry.key,
            isNewUser: false,
          ),
        );
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              syncAuthProvider.overrideWithValue(auth),
              settingsSyncControllerProvider.overrideWithValue(controller),
            ],
            child: google ? const AuthMethodScreen() : const EmailAuthScreen(),
          ),
        );
        await tester.pump();
        if (google) {
          await tester.tap(find.text(l10n.continueWithGoogle));
        } else {
          await tester.enterText(
            find.byType(TextFormField).at(0),
            'a@example.com',
          );
          await tester.enterText(
            find.byType(TextFormField).at(1),
            'password123',
          );
          await tester.tap(find.byType(CtaButton));
        }
        await tester.pump();
        final message =
            google &&
                (entry.key == AppErrorCode.syncAuthLaunchTimedOut ||
                    entry.key == AppErrorCode.syncAuthOutcomeUnknown)
            ? l10n.authGoogleSignInExpired
            : entry.value;
        expect(find.text(message), findsOneWidget);
        expect(find.textContaining(canary), findsNothing);
        final event = google
            ? 'auth.google_sign_in.'
            : 'auth.email_authentication.';
        final failure = lines.where((line) => line.contains('event=$event'));
        expect(failure, hasLength(1));
        expect(failure.single, contains('errorCode=${entry.key}'));
        if (const {
          AppErrorCode.syncAuthLaunchTimedOut,
          AppErrorCode.syncAuthCallbackTimedOut,
          AppErrorCode.syncAuthOutcomeUnknown,
        }.contains(entry.key)) {
          expect(
            failure.single,
            contains(
              'event=${google ? LogEvents.authGoogleSignInTimedOut.id : LogEvents.authEmailAuthenticationTimedOut.id}',
            ),
          );
        }
        expect(failure.single, contains('errorRuntimeType='));
        expect(failure.single, isNot(contains(canary)));
        expect(tester.takeException(), isNull);
      });
    }
  }

  final de = AppLocalizationsDe();
  for (final entry in {
    AppErrorCode.syncAuthAccountExists: de.authAccountExists,
    AppErrorCode.syncAuthInvalidCredentials: de.authInvalidCredentials,
    AppErrorCode.syncAuthLaunchFailed: de.authBrowserUnavailable,
    AppErrorCode.syncAuthListenerFailed: de.authCallbackUnavailable,
    AppErrorCode.syncAuthCallbackRejected: de.authCallbackRejected,
    AppErrorCode.syncAuthExchangeFailed: de.authExchangeFailed,
    AppErrorCode.syncGoogleClientConfiguration: de.authGoogleConfiguration,
    AppErrorCode.syncGoogleUserMismatch: de.authGoogleAccountMismatch,
    AppErrorCode.syncGoogleProviderFailed: de.authProviderFailed,
    AppErrorCode.syncAuthSecureStorageFailed: de.authSecureStorageFailed,
    AppErrorCode.syncAuthServiceUnavailable: de.authServiceUnavailable,
    AppErrorCode.syncAuthProfileUnavailable: de.authProfileUnavailable,
    AppErrorCode.syncAuthStateInvalid: de.authLocalStateUnavailable,
    AppErrorCode.syncAuthWeakPassword: de.authWeakPassword,
    AppErrorCode.syncAuthInProgress: de.authInProgress,
    AppErrorCode.syncAuthKeyringLocked: de.startupStorageUnavailableBody,
  }.entries) {
    testWidgets('German Google guidance for ${entry.key}', (tester) async {
      final controller = _Controller();
      when(() => controller.signInWithGoogle()).thenAnswer(
        (_) async => SettingsSyncAuthResult(
          success: false,
          error: canary,
          errorCode: entry.key,
          isNewUser: false,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          locale: const Locale('de'),
          overrides: [
            settingsSyncControllerProvider.overrideWithValue(controller),
          ],
          child: const AuthMethodScreen(),
        ),
      );
      await tester.pump();
      await tester.tap(find.text(de.continueWithGoogle));
      await tester.pump();
      expect(find.text(entry.value), findsOneWidget);
      expect(find.textContaining(canary), findsNothing);
      expect(lines.single, contains('errorCode=${entry.key}'));
    });
  }

  testWidgets('account exists keeps email and offers sign-in in one tap', (
    tester,
  ) async {
    final auth = _Auth();
    when(
      () => auth.signUpWithEmail(
        email: any(named: 'email'),
        password: any(named: 'password'),
      ),
    ).thenAnswer(
      (_) async => SyncAuthResult.failure(
        canary,
        errorCode: AppErrorCode.syncAuthAccountExists,
      ),
    );
    await tester.pumpWidget(
      createTestApp(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
        child: const EmailAuthScreen(initiallySignUp: true),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).at(0), 'a@example.com');
    await tester.enterText(find.byType(TextFormField).at(1), 'password123');
    await tester.enterText(find.byType(TextFormField).at(2), 'password123');
    await tester.ensureVisible(find.byType(CtaButton));
    await tester.tap(find.byType(CtaButton));
    await tester.pump();
    expect(
      find.text(messages[AppErrorCode.syncAuthAccountExists]!),
      findsOneWidget,
    );
    await tester.ensureVisible(find.text(l10n.signIn));
    await tester.tap(find.text(l10n.signIn));
    await tester.pump();
    expect(find.byType(TextFormField), findsNWidgets(2));
    expect(
      tester
          .widget<TextFormField>(find.byType(TextFormField).first)
          .controller!
          .text,
      'a@example.com',
    );
    expect(find.text(l10n.forgotPassword), findsOneWidget);
  });

  testWidgets('invalid credentials links to the existing password reset', (
    tester,
  ) async {
    final auth = _Auth();
    when(
      () => auth.signInWithEmail(
        email: any(named: 'email'),
        password: any(named: 'password'),
      ),
    ).thenAnswer(
      (_) async => SyncAuthResult.failure(
        canary,
        errorCode: AppErrorCode.syncAuthInvalidCredentials,
      ),
    );
    when(
      () => auth.sendPasswordResetEmail('a@example.com'),
    ).thenAnswer((_) async => true);
    await tester.pumpWidget(
      createTestApp(
        overrides: [syncAuthProvider.overrideWithValue(auth)],
        child: const EmailAuthScreen(),
      ),
    );
    await tester.pump();
    await tester.enterText(find.byType(TextFormField).at(0), 'a@example.com');
    await tester.enterText(find.byType(TextFormField).at(1), 'password123');
    await tester.tap(find.byType(CtaButton));
    await tester.pump();
    expect(
      find.text(messages[AppErrorCode.syncAuthInvalidCredentials]!),
      findsOneWidget,
    );
    final reset = find.byWidgetPredicate(
      (widget) =>
          widget is Interactive && widget.semanticLabel == l10n.forgotPassword,
    );
    await tester.ensureVisible(reset);
    await tester.tap(reset);
    await tester.pump();
    verify(() => auth.sendPasswordResetEmail('a@example.com')).called(1);
  });
}
