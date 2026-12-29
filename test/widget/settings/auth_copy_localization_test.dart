// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/auth_method_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/email_auth_screen.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';

import '../../helpers/test_app.dart';

// Auth copy used to be hardcoded English, so a German user saw an English
// header and screen readers announced English control labels. Every check
// here runs in German and also asserts the English literal is gone.

class _MockSettingsSyncController extends Mock
    implements SettingsSyncController {}

class _ValidRecoveryNotifier extends AnonAccountRecoveryNotifier {
  @override
  AnonAccountRecoveryState build() {
    return AnonAccountRecoveryState(
      words: List.filled(12, 'abandon'),
      wordValidation: List.filled(12, true),
      isValid: true,
    );
  }

  @override
  Future<AnonCredentials?> getCredentials() async => null;

  @override
  List<String> getSuggestions(String prefix) => const [];

  @override
  void reset() {}
}

final _de = AppLocalizationsDe();
final _en = AppLocalizationsEn();

Finder _interactiveLabelled(String label) => find.byWidgetPredicate(
  (widget) =>
      (widget is Interactive && widget.semanticLabel == label) ||
      (widget is CtaButton && widget.label == label),
);

Future<void> _pumpGerman(
  WidgetTester tester,
  Widget child, {
  List<Override> overrides = const [],
}) async {
  await tester.pumpWidget(
    createTestApp(
      locale: const Locale('de'),
      overrides: overrides,
      child: child,
    ),
  );
  await tester.pump();
}

void main() {
  setUp(() async {
    await initTestPreferences();
  });

  group('EmailAuthScreen in German', () {
    testWidgets('sign-in choices are localized', (tester) async {
      await _pumpGerman(tester, const EmailAuthScreen());

      expect(find.text(_de.signIn), findsWidgets);
      expect(find.text(_de.createAccount), findsOneWidget);
      expect(find.text(_en.createAccount), findsNothing);
    });

    testWidgets('sign-up choices are localized', (tester) async {
      await _pumpGerman(tester, const EmailAuthScreen(initiallySignUp: true));

      expect(find.text(_de.createAccount), findsWidgets);
      expect(find.text(_de.signIn), findsOneWidget);
      expect(find.text(_en.createAccount), findsNothing);
    });

    testWidgets('password visibility toggles announce localized labels', (
      tester,
    ) async {
      await _pumpGerman(tester, const EmailAuthScreen(initiallySignUp: true));

      // Password and confirm-password each carry their own toggle.
      expect(_interactiveLabelled(_de.showPassword), findsNWidgets(2));
      expect(_interactiveLabelled(_en.showPassword), findsNothing);

      await tester.tap(_interactiveLabelled(_de.showPassword).first);
      await tester.pump();

      expect(_interactiveLabelled(_de.hidePassword), findsOneWidget);
      expect(_interactiveLabelled(_de.showPassword), findsOneWidget);
      expect(_interactiveLabelled(_en.hidePassword), findsNothing);
    });

    testWidgets('error card dismiss control has a localized label', (
      tester,
    ) async {
      await _pumpGerman(tester, const EmailAuthScreen());

      // Forgot-password with no email shows the error card without any
      // network call.
      await tester.tap(_interactiveLabelled(_de.forgotPassword));
      await tester.pump();

      expect(find.text(_de.enterEmailForReset), findsOneWidget);
      expect(_interactiveLabelled(_de.dismiss), findsOneWidget);
      expect(_interactiveLabelled(_en.dismiss), findsNothing);

      await tester.tap(_interactiveLabelled(_de.dismiss));
      await tester.pump();
      expect(find.text(_de.enterEmailForReset), findsNothing);
    });
  });

  group('AuthMethodScreen in German', () {
    testWidgets('private badge and error dismiss label are localized', (
      tester,
    ) async {
      final controller = _MockSettingsSyncController();
      when(() => controller.signInWithGoogle()).thenAnswer(
        (_) async => const SettingsSyncAuthResult(
          success: false,
          error: 'provider failure',
          isNewUser: false,
        ),
      );

      await _pumpGerman(
        tester,
        const AuthMethodScreen(),
        overrides: [
          settingsSyncControllerProvider.overrideWithValue(controller),
        ],
      );

      expect(find.text(_de.anonymousAccountPrivateBadge), findsOneWidget);
      expect(find.text(_en.anonymousAccountPrivateBadge), findsNothing);

      await tester.tap(find.text(_de.continueWithGoogle));
      await tester.pump();

      expect(_interactiveLabelled(_de.dismiss), findsOneWidget);
      expect(_interactiveLabelled(_en.dismiss), findsNothing);
    });
  });

  group('RecoveryPhraseEntryScreen in German', () {
    testWidgets('action, status banner and tips are localized', (tester) async {
      await _pumpGerman(
        tester,
        const RecoveryPhraseEntryScreen(),
        overrides: [
          anonAccountRecoveryProvider.overrideWith(_ValidRecoveryNotifier.new),
        ],
      );

      expect(_interactiveLabelled(_de.recoverAccount), findsOneWidget);
      expect(_interactiveLabelled(_en.recoverAccount), findsNothing);
      expect(find.text(_de.recoveryPhraseValidReady), findsOneWidget);
      expect(find.text(_de.recoveryPhraseTipsTitle), findsOneWidget);
      expect(find.text(_de.recoveryPhraseTipsBody), findsOneWidget);
      expect(find.text(_en.recoveryPhraseValidReady), findsNothing);
      expect(find.text(_en.recoveryPhraseTipsTitle), findsNothing);
      expect(find.text(_en.recoveryPhraseTipsBody), findsNothing);
    });
  });
}
