// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/log_events.dart';

import '../../helpers/fake_google_sign_in_port.dart';
import '../../helpers/guest_wipe_sign_in_fixture.dart';

void main() {
  testGuestWipeSignIn(
    method: 'native Google',
    grant: 'id_token',
    googlePort: FakeGoogleSignInPort.new,
    authError: (l10n) => l10n.authProviderFailed,
    eventId: LogEvents.authGoogleSignInBlocked.id,
    credentialMatcher: (_) async =>
        (body) =>
            body['provider'] == 'google' &&
            body['id_token'] == 'synthetic-id-token',
    signIn: (tester, l10n) async {
      final choice = find.text(l10n.continueWithGoogle);
      await tester.ensureVisible(choice);
      await tester.tap(choice.hitTestable());
      return null;
    },
  );
}
