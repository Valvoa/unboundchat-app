// SPDX-License-Identifier: MIT
import 'package:platform_api/platform_api.dart';

/// No native provider, channel calls or unqualified browser fallback.
final class FossGoogleSignIn
    implements GoogleSignInPort, GoogleAuthorizationClient {
  /// Construction is inert.
  const FossGoogleSignIn();

  Never _unsupported() => throw const GoogleAuthException(
    code: GoogleAuthErrorCode.providerConfigurationError,
  );

  @override
  bool get supported => false;
  @override
  bool supportsAuthenticate() => false;
  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async =>
      _unsupported();
  @override
  Future<GoogleAccount> authenticate({
    List<String> scopeHint = const [],
  }) async => _unsupported();
  @override
  Future<GoogleAccount?>? attemptLightweightAuthentication() => null;
  @override
  Stream<GoogleAuthenticationEvent> get authenticationEvents =>
      const Stream.empty();
  @override
  GoogleAuthorizationClient get authorizationClient => this;
  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
  }) async => null;
  @override
  Future<void> clearAuthorizationToken({required String accessToken}) async =>
      _unsupported();
  @override
  Future<Map<String, dynamic>?> authorizeWithoutResolution(
    List<String> scopes,
  ) async => _unsupported();
  @override
  Future<void> disconnect() async => _unsupported();
}
