// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:crypto/crypto.dart';

abstract interface class GoogleConnectorSignInAdapter {
  GoogleConnectorSignInIdentity? get currentIdentity;

  Future<void> initialize({String? clientId, String? serverClientId});

  bool supportsAuthenticate();

  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  });

  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  });

  Future<void> disconnect();
}

class GoogleConnectorSignInIdentity {
  const GoogleConnectorSignInIdentity({
    required this.id,
    required this.email,
    this.displayName,
  });

  final String id;
  final String email;
  final String? displayName;

  String get providerAccountIdHash =>
      sha256.convert(utf8.encode('google_connector_account_v1:$id')).toString();
}

/// Optional native ownership contract; adapters without it cannot invalidate a
/// rejected SDK token and therefore never automatically replay a rejected call.
abstract interface class GoogleConnectorAuthorizationLifecycle {
  int get authorizationEpoch;
  Future<void> restoreAuthorization(List<String> scopes, String expectedHash);
  Future<void> clearAuthorizationToken(String accessToken);
  void dispose();
}
