// SPDX-License-Identifier: MIT
import '../../../../l10n/app_localizations.dart';
import '../../../e2e/data/agent_credentials_provider.dart';

/// The agent answered, but what it saved is unproven: read its status again.
const modelAccessRereadFailures = {
  AgentCredentialsFailure.remoteFailed,
  AgentCredentialsFailure.outcomeUnknown,
  AgentCredentialsFailure.invalidShape,
};

String modelAccessProblemText(
  AppLocalizations l,
  AgentCredentialsFailure failure,
  String provider,
) => switch (failure) {
  AgentCredentialsFailure.modelRequired => l.hermesModelEmpty,
  AgentCredentialsFailure.keyRejected ||
  AgentCredentialsFailure.keyMissing => l.modelAccessKeyRejected(provider),
  AgentCredentialsFailure.remoteFailed ||
  AgentCredentialsFailure.outcomeUnknown ||
  AgentCredentialsFailure.invalidShape ||
  AgentCredentialsFailure.busy ||
  AgentCredentialsFailure.rateLimited => l.modelAccessProblem(
    l.hermesModelAccessTitle,
  ),
  AgentCredentialsFailure.oauthExpired ||
  AgentCredentialsFailure.expired => l.modelSignInExpired,
  AgentCredentialsFailure.restartFailed ||
  AgentCredentialsFailure.appliedRestartFailed => l.modelAccessRestartFailed,
  AgentCredentialsFailure.unsupportedProvider ||
  AgentCredentialsFailure.unsupported => l.modelAccessUnsupported(provider),
  AgentCredentialsFailure.unauthorizedDevice ||
  AgentCredentialsFailure.forbidden => l.modelAccessNotAllowed,
  AgentCredentialsFailure.oauthFailed ||
  AgentCredentialsFailure.returnCodeRequired ||
  AgentCredentialsFailure.externalLoginRequired ||
  AgentCredentialsFailure.sessionUnavailable ||
  AgentCredentialsFailure.cancelled => l.modelSignInFailed,
  _ => l.modelAccessUnreachable,
};

/// The same approved warning copy appears at completion, in chat and settings.
String modelVerificationWarningText(
  AppLocalizations l, {
  required String? reason,
  required String provider,
  bool restartFailed = false,
}) => restartFailed
    ? l.modelAccessRestartFailed
    : switch (reason) {
        'auth_failed' => l.modelAccessKeyRejected(provider),
        'no_credit' => l.modelVerifyNoCredit,
        'model_unavailable' => l.modelVerifyModelUnavailable,
        'rate_limited' => l.modelVerifyRateLimited,
        _ => l.modelVerifyNoAnswer,
      };
