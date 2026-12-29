// SPDX-License-Identifier: MIT
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/presentation/widgets/model_access_problem.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/hermes/hermes_agent_credentials_wire.dart';

void main() {
  final l = AppLocalizationsEn();
  test('key handoff and transport failures never claim sign-in failed', () {
    for (final failure in AgentCredentialsFailure.values) {
      if (failure == AgentCredentialsFailure.oauthFailed ||
          failure == AgentCredentialsFailure.returnCodeRequired ||
          failure == AgentCredentialsFailure.externalLoginRequired ||
          failure == AgentCredentialsFailure.sessionUnavailable ||
          failure == AgentCredentialsFailure.cancelled) {
        continue;
      }
      expect(
        modelAccessProblemText(l, failure, 'OpenRouter'),
        isNot(l.modelSignInFailed),
        reason: failure.name,
      );
    }
    for (final failure in [
      AgentCredentialsFailure.remoteFailed,
      AgentCredentialsFailure.outcomeUnknown,
      AgentCredentialsFailure.invalidShape,
      AgentCredentialsFailure.busy,
      AgentCredentialsFailure.rateLimited,
    ]) {
      expect(
        modelAccessProblemText(l, failure, 'OpenRouter'),
        allOf(
          l.modelAccessProblem(l.hermesModelAccessTitle),
          contains('Open AI model again'),
        ),
        reason: failure.name,
      );
    }
    for (final failure in [
      AgentCredentialsFailure.unreachable,
      AgentCredentialsFailure.timedOut,
      AgentCredentialsFailure.encryptedConnectorRequired,
      AgentCredentialsFailure.peersUpgradeRequired,
      AgentCredentialsFailure.consentRequired,
    ]) {
      expect(
        modelAccessProblemText(l, failure, 'OpenRouter'),
        l.modelAccessUnreachable,
        reason: failure.name,
      );
    }
  });
  test('every locale names its model page in the problem text', () {
    expect(AppLocalizations.supportedLocales, hasLength(31));
    for (final locale in AppLocalizations.supportedLocales) {
      final l = lookupAppLocalizations(locale);
      expect(l.hermesModelAccessTitle, isNotEmpty, reason: '$locale');
      expect(
        modelAccessProblemText(
          l,
          AgentCredentialsFailure.remoteFailed,
          'OpenRouter',
        ),
        contains(l.hermesModelAccessTitle),
        reason: '$locale',
      );
    }
  });
  test('real sign-in errors keep the sign-in text', () {
    expect(
      modelAccessProblemText(
        l,
        AgentCredentialsFailure.oauthFailed,
        'OpenRouter',
      ),
      l.modelSignInFailed,
    );
    expect(
      modelAccessProblemText(
        l,
        AgentCredentialsFailure.oauthExpired,
        'OpenRouter',
      ),
      l.modelSignInExpired,
    );
  });
}
