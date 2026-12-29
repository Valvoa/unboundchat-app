// SPDX-License-Identifier: MIT
/// App-owned native Google error categories. No SDK object crosses this seam.
enum GoogleAuthErrorCode {
  /// The provider did not classify the error.
  unknownError,

  /// The user closed the prompt.
  canceled,

  /// The provider interrupted the prompt.
  interrupted,

  /// The application's OAuth client is invalid.
  clientConfigurationError,

  /// The native provider is unavailable or misconfigured.
  providerConfigurationError,

  /// The platform cannot show the required UI.
  uiUnavailable,

  /// Authorization belongs to another account.
  userMismatch,
}

/// A native auth error expressed without a vendor exception or private details.
final class GoogleAuthException implements Exception {
  /// Preserves the category used by the caller's existing error policy.
  const GoogleAuthException({required this.code});

  /// Provider outcome, including cancellation separately from failure.
  final GoogleAuthErrorCode code;

  @override
  String toString() => 'GoogleAuthException(${code.name})';
}

/// Short-lived authorization owned by a native account or the singleton.
abstract interface class GoogleAuthorizationClient {
  /// Returns null for missing consent; passive calls must never open UI.
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
  });

  /// Invalidates the rejected token before a bounded retry.
  Future<void> clearAuthorizationToken({required String accessToken});
}

/// An opaque native account handle. Never persist or log it or its token.
///
/// Identity must follow the exact SDK object, not merely its account id. The
/// connector uses object identity to distinguish its own queued sign-in event
/// from an external replacement, including a replacement with the same id.
abstract interface class GoogleAccount {
  /// Provider account identifier used for ownership checks.
  String get id;

  /// Email used only for account UI and ownership checks.
  String get email;

  /// Optional account display name.
  String? get displayName;

  /// Optional avatar URL, never telemetry.
  String? get photoUrl;

  /// Short-lived ID token used for an immediate backend exchange.
  String? get idToken;

  /// Authorizes only this exact native account.
  GoogleAuthorizationClient get authorizationClient;
}

/// Native account changes revoke the connector's pending authorization work.
sealed class GoogleAuthenticationEvent {
  const GoogleAuthenticationEvent();
}

/// A native sign-in event carrying the exact returned account handle.
final class GoogleAuthenticationSignIn extends GoogleAuthenticationEvent {
  /// Uses the same handle as authenticate/restore for the same SDK object.
  const GoogleAuthenticationSignIn(this.user);

  /// The native account, not an identity reconstructed from stored hints.
  final GoogleAccount user;
}

/// A native sign-out event, including externally initiated sign-out.
final class GoogleAuthenticationSignOut extends GoogleAuthenticationEvent {
  /// Revokes pending authorization regardless of the previous account.
  const GoogleAuthenticationSignOut();
}

/// Native operations needed by the existing host-owned account state machines.
///
/// Futures and events retain native ordering. The host continues to own all
/// generation, local-account, revocation and expected-account checks.
abstract interface class GoogleSignInPort {
  /// Whether this distribution includes the native provider at all.
  bool get supported;

  /// Initializes the singleton; the host's one-shot owner joins this work.
  Future<void> initialize({String? clientId, String? serverClientId});

  /// Whether this platform can show a native sign-in prompt.
  bool supportsAuthenticate();

  /// Prompts with the same requested scope hints as the caller supplied.
  Future<GoogleAccount> authenticate({List<String> scopeHint = const []});

  /// Preserves the SDK's nullable future for event-only restore platforms.
  Future<GoogleAccount?>? attemptLightweightAuthentication();

  /// Broadcast events; construction and subscription never initialize the SDK.
  Stream<GoogleAuthenticationEvent> get authenticationEvents;

  /// The singleton authorization client used for passive token lookup.
  GoogleAuthorizationClient get authorizationClient;

  /// Android passive authorization; never launches a resolution prompt.
  Future<Map<String, dynamic>?> authorizeWithoutResolution(List<String> scopes);

  /// Revokes Google grants. The host clears its authority before awaiting this.
  Future<void> disconnect();
}

/// Android connector authorization pinned to a previously verified account.
abstract interface class GoogleSignInAccountAuthorizationPort {
  /// Checks the exact grant for [accountEmail] without opening a chooser.
  Future<Map<String, dynamic>?> authorizeAccountWithoutResolution(
    List<String> scopes, {
    required String accountEmail,
  });
}
