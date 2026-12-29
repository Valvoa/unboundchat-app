// SPDX-License-Identifier: MIT
/// Native Apple authorization outcomes, without an SDK dependency.
enum AppleAuthErrorCode {
  /// The user closed the prompt.
  canceled,

  /// Authorization failed.
  failed,

  /// The provider returned an invalid response.
  invalidResponse,

  /// No handler accepted the request.
  notHandled,

  /// The request could not show interactive UI.
  notInteractive,

  /// The provider did not classify the error.
  unknown,

  /// Credential export failed.
  credentialExport,

  /// Credential import failed.
  credentialImport,

  /// An excluded credential matched the request.
  matchedExcludedCredential,
}

/// Keeps the provider's message for existing local UI, never for telemetry.
final class AppleAuthException implements Exception {
  /// Preserves the provider outcome and localized message.
  const AppleAuthException({required this.code, required this.message});

  /// Cancellation remains distinct from failure.
  final AppleAuthErrorCode code;

  /// Display-only provider message; do not log it.
  final String message;

  @override
  String toString() => 'AppleAuthException(${code.name})';
}

/// Native Apple identity only; the host owns nonce and backend exchange.
abstract interface class AppleSignInPort {
  /// Whether this distribution and platform offer native Apple sign-in.
  bool get supported;

  /// Requests email/full name using the host's SHA-256 nonce.
  /// The returned short-lived token must never be logged or persisted.
  Future<String?> identityToken({required String nonce});
}
