// SPDX-License-Identifier: MIT
import 'dart:convert';

/// A provider failure that can say whether the provider refused the presented
/// credential itself, decided where the HTTP response was classified.
abstract interface class ProviderCredentialRefusal {
  /// True only for HTTP 401 or an explicit key code ([isCredentialRefusal]).
  /// A plain 403 (a web filter's or CDN's block page, a permission policy)
  /// is not evidence that the key is wrong and leaves this false.
  bool get credentialRejected;
}

/// Whether an HTTP rejection names the presented credential: status 401, or a
/// reviewed key discriminator in the body ([isProviderKeyRejection]).
bool isCredentialRefusal(int? status, Object? body) =>
    status == 401 || isProviderKeyRejection(status, body);

/// Recognizes explicit credential rejection discriminators, never arbitrary
/// prose mentioning a key. Callers export only their existing fixed auth code.
/// A missing model, malformed payload or permission policy is not evidence that
/// the credential is invalid.
bool isProviderKeyRejection(int? status, Object? body) {
  if (!const {400, 401, 403, 404}.contains(status)) return false;
  if (body is String) {
    if (body.length > 65536) return false;
    try {
      body = jsonDecode(body);
      // log-hygiene: ignore The HTTP caller reports the original rejected response.
    } on FormatException {
      // Non-JSON errors have no reviewed credential discriminator. The caller
      // retains ownership of reporting the original HTTP failure.
      return false;
    }
  }
  if (body is! Map) return false;
  final error = body['error'];
  if (error is! Map) return false;
  if (const {
    'invalid_api_key',
    'API_KEY_INVALID',
    'api_key_invalid',
  }.contains(error['code'])) {
    return true;
  }
  if (error['type'] == 'authentication_error') return true;
  final details = error['details'];
  return details is List &&
      details.any(
        (detail) =>
            detail is Map &&
            detail['@type'] == 'type.googleapis.com/google.rpc.ErrorInfo' &&
            detail['domain'] == 'googleapis.com' &&
            detail['reason'] == 'API_KEY_INVALID',
      );
}
