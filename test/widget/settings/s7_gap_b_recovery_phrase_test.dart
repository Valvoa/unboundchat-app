// SPDX-License-Identifier: MIT
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import 'package:unboundchat/services/anon_auth/anon_auth_providers.dart';
import 'package:unboundchat/services/anon_auth/anon_credential_service.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';

import '../../helpers/guest_wipe_sign_in_fixture.dart';

void main() {
  // Public BIP39 zero-entropy vector.
  final phrase = [...List.filled(11, 'abandon'), 'about'].join(' ');
  final credentialService = _PrederivedCredentialService(phrase);
  testGuestWipeSignIn(
    method: 'recovery phrase',
    grant: 'password',
    authError: (l10n) => l10n.accountRecoveryFailed,
    eventId: LogEvents.authAccountRecoveryFailed.id,
    overrides: [
      anonCredentialServiceProvider.overrideWithValue(credentialService),
    ],
    credentialMatcher: (tester) async {
      final credentials = (await tester.runAsync(
        () => AnonCredentialService().deriveCredentials(phrase),
      ))!;
      credentialService.credentials = credentials;
      return (body) =>
          body['email'] == credentials.email &&
          body['password'] == credentials.password;
    },
    signIn: (tester, l10n) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async =>
            call.method == 'Clipboard.getData' ? {'text': phrase} : null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );

      final anonymous = find.text(l10n.anonymousAccount).hitTestable();
      await tester.ensureVisible(anonymous);
      await tester.tap(anonymous);
      await guestWipeFrames(tester);
      await tester.tap(find.text(l10n.recoverExistingAccount));
      await guestWipeFrames(tester);

      final form = find.byType(RecoveryPhraseEntryScreen, skipOffstage: false);
      expect(form, findsOneWidget);
      await tester.tap(find.text(l10n.pastePhrase));
      await guestWipeFrames(tester);
      final submit = find.byWidgetPredicate(
        (widget) => widget is CtaButton && widget.label == l10n.recoverAccount,
      );
      await tester.ensureVisible(submit);
      await tester.tap(submit.hitTestable());
      return form;
    },
  );
}

final class _PrederivedCredentialService extends AnonCredentialService {
  _PrederivedCredentialService(this.phrase);

  final String phrase;
  AnonCredentials? credentials;

  @override
  Future<AnonCredentials> deriveCredentials(String normalizedPhrase) async {
    final derived = credentials;
    if (normalizedPhrase != phrase || derived == null) {
      throw StateError(
        'Expected prederived credentials for the recovery phrase',
      );
    }
    return derived;
  }
}
