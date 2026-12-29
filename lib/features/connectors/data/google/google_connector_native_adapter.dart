// SPDX-License-Identifier: MIT
part of 'google_connector_client_factory.dart';

class GoogleSignInConnectorAdapter
    implements
        GoogleConnectorSignInAdapter,
        GoogleConnectorAuthorizationLifecycle {
  GoogleSignInConnectorAdapter({
    GoogleSignInInitialization? googleSignInInitialization,
    GoogleSignInPort? googleSignInPort,
    @visibleForTesting Stream<GoogleAuthenticationEvent>? authenticationEvents,
  }) : _googleSignIn = googleSignInPort ?? platformGoogleAuth.native,
       _googleSignInInitialization =
           googleSignInInitialization ??
           GoogleSignInInitialization.ownerFor(googleSignInPort) {
    _events = (authenticationEvents ?? _googleSignIn.authenticationEvents).listen(
      (event) {
        if (_disposed) return;
        if (event is GoogleAuthenticationSignIn) {
          if (identical(event.user, _pendingOwnEvent)) {
            // The SDK uses the exact account handle returned by authenticate.
            _pendingOwnEvent = null;
            return;
          }
          final replacement = _replacement;
          if (replacement != null) {
            // The chooser's event can arrive before its Future. Keep the
            // previous account live until the returned account is verified.
            if (replacement.eventAccount != null) {
              _epoch++;
              _currentAccount = null;
              _androidIdentity = null;
              _restoredHeaders = null;
            }
            replacement.eventAccount = event.user;
            return;
          }
        }
        _pendingOwnEvent = null;
        _pendingOwnFailure = null;
        _epoch++;
        _restoredHeaders = null;
        _androidIdentity = null;
        _currentAccount = switch (event) {
          GoogleAuthenticationSignIn(:final user) => user,
          GoogleAuthenticationSignOut() => null,
        };
      },
      // log-hygiene: ignore GoogleConnectorAccountService._authorizeAndPersist reports chooser refusals through the consent Future. Other stream failures are reported here.
      onError: (Object error, StackTrace stack) {
        final attempt = _replacement;
        if (error is GoogleAuthException && _isChooserRefusal(error.code)) {
          final ownFailure = _pendingOwnFailure;
          if (ownFailure?.code == error.code &&
              identical(ownFailure?.stack, stack)) {
            _pendingOwnFailure = null;
            return;
          }
          if (attempt != null && attempt.eventFailure == null) {
            attempt.eventFailure = error.code;
            return;
          }
        }
        final diagnostic = FailureDiagnostic.authentication(error);
        AppLogger.instance.event(
          diagnostic.googleSignInEvent,
          fields: {
            'phase': LogValue.token('connector_event'),
            ...diagnostic.fields,
          },
        );
        _pendingOwnEvent = null;
        // The SDK event failure revokes this facade; it cannot establish identity.
        if (_disposed) return;
        _epoch++;
        _currentAccount = null;
        _androidIdentity = null;
        _restoredHeaders = null;
      },
    );
  }

  final GoogleSignInPort _googleSignIn;
  final GoogleSignInInitialization _googleSignInInitialization;
  late final StreamSubscription<GoogleAuthenticationEvent> _events;
  GoogleAccount? _currentAccount;
  GoogleAccount? _pendingOwnEvent;
  _NativeConsentAttempt? _replacement;
  ({GoogleAuthErrorCode code, StackTrace stack})? _pendingOwnFailure;
  GoogleConnectorSignInIdentity? _androidIdentity;
  Map<String, String>? _restoredHeaders;
  List<String>? _restoredScopes;
  int _epoch = 0;
  bool _disposed = false;

  @override
  int get authorizationEpoch => _epoch;

  void _requireLive([int? epoch]) {
    if (_disposed || (epoch != null && epoch != _epoch)) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
  }

  @override
  GoogleConnectorSignInIdentity? get currentIdentity => _disposed
      ? null
      : _androidIdentity ?? _currentAccount?.toConnectorIdentity();

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) async {
    final epoch = _epoch;
    _requireLive(epoch);
    if (!_googleSignIn.supported) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.authUnavailable,
      );
    }
    await _googleSignInInitialization.ensureInitialized();
    _requireLive(epoch);
  }

  @override
  bool supportsAuthenticate() =>
      !_disposed &&
      _googleSignIn.supported &&
      _googleSignIn.supportsAuthenticate();

  GoogleAccount _acceptAuthentication(GoogleAccount? account, int epoch) {
    _requireLive();
    // An SDK-owned sign-in may emit one matching event before its Future. Any
    // second event, sign-out, or other account revokes the in-flight attempt.
    if (account == null ||
        _epoch > epoch + 1 ||
        (_epoch != epoch &&
            (_currentAccount?.id != account.id ||
                _currentAccount?.email != account.email ||
                _currentAccount?.idToken != account.idToken))) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    _currentAccount = account;
    _androidIdentity = null;
    _restoredHeaders = null;
    _pendingOwnEvent = null;
    if (_epoch == epoch) {
      _pendingOwnEvent = account;
      _epoch++;
    }
    return account;
  }

  @override
  Future<GoogleConnectorSignInIdentity> authenticate({
    required List<String> scopeHint,
  }) async {
    final epoch = _epoch;
    _requireLive(epoch);
    final account = await _googleSignIn.authenticate(scopeHint: scopeHint);
    return _acceptAuthentication(account, epoch).toConnectorIdentity();
  }

  Future<
    ({
      GoogleConnectorSignInIdentity identity,
      Map<String, String> headers,
      int epoch,
    })
  >
  _authorizeConsent(List<String> scopes, String? expectedHash) async {
    final epoch = _epoch;
    _requireLive(epoch);
    if (_replacement != null) {
      throw const GoogleConnectorConsentException.stalePlan();
    }
    final attempt = _replacement = _NativeConsentAttempt();
    _pendingOwnFailure = null;
    try {
      final account = await _googleSignIn.authenticate(scopeHint: scopes);
      // Also consume an SDK event delivered after the authenticate Future.
      _pendingOwnEvent = attempt.eventAccount == null ? account : null;
      _requireLive(epoch);
      if (attempt.eventFailure != null ||
          !_matchesChooserEvent(account, attempt.eventAccount)) {
        throw const GoogleConnectorConsentException.stalePlan();
      }
      final identity = account.toConnectorIdentity();
      if (expectedHash != null &&
          identity.providerAccountIdHash != expectedHash) {
        throw const GoogleConnectorConsentException.accountMismatch();
      }
      final authorization = account.authorizationClient;
      final promptedHeaders = await authorization.authorizationHeaders(
        scopes,
        promptIfNecessary: true,
      );
      _requireLive(epoch);

      // Verify the exact set after consent. Android's public SDK only returns
      // an access token; the no-resolution channel checks the reported grant.
      // Apple's passive account lookup also checks the complete scope set.
      final Map<String, String>? headers;
      if (promptedHeaders == null) {
        headers = null;
      } else if (_isAndroid) {
        final reply = await _requestAndroidAuthorization(
          scopes,
          identity.providerAccountIdHash,
          accountEmail: identity.email,
          checkingConsent: true,
        );
        headers = reply.headers;
      } else {
        headers = await authorization.authorizationHeaders(
          scopes,
          promptIfNecessary: false,
        );
      }
      _requireLive(epoch);
      if (attempt.eventFailure != null ||
          !_matchesChooserEvent(account, attempt.eventAccount)) {
        throw const GoogleConnectorConsentException.stalePlan();
      }
      if (headers == null) {
        throw GoogleConnectorConsentException.partialGrant(
          requiredScopes: scopes,
          missingScopes: scopes,
        );
      }
      _currentAccount = account;
      _androidIdentity = null;
      _restoredHeaders = null;
      _epoch++;
      return (identity: identity, headers: headers, epoch: _epoch);
    } on GoogleAuthException catch (error, stack) {
      if (_isChooserRefusal(error.code) && attempt.eventFailure == null) {
        _pendingOwnFailure = (code: error.code, stack: stack);
      }
      rethrow;
    } finally {
      _replacement = null;
    }
  }

  bool _isChooserRefusal(GoogleAuthErrorCode code) =>
      code == GoogleAuthErrorCode.canceled ||
      code == GoogleAuthErrorCode.interrupted ||
      code == GoogleAuthErrorCode.userMismatch;

  bool _matchesChooserEvent(GoogleAccount account, GoogleAccount? event) =>
      event == null ||
      (event.id == account.id &&
          event.email == account.email &&
          event.idToken == account.idToken);

  @override
  Future<void> restoreAuthorization(
    List<String> scopes,
    String expectedHash,
  ) async {
    _requireLive();
    if (currentIdentity != null) {
      _requireExpectedIdentity(currentIdentity, expectedHash);
      return;
    }
    if (_isAndroid) {
      await _authorizeAndroid(scopes, expectedHash);
      return;
    }
    if (!kIsWeb &&
        (defaultTargetPlatform == TargetPlatform.iOS ||
            defaultTargetPlatform == TargetPlatform.macOS)) {
      // These plugin implementations call restorePreviousSignIn. Android's
      // minimal-interaction Credential Manager flow can display an account
      // chooser, so it is deliberately never used by this passive path.
      final epoch = _epoch;
      final pending = _googleSignIn.attemptLightweightAuthentication();
      if (pending == null) {
        throw const GoogleConnectorAuthException(
          type: GoogleConnectorAuthErrorType.notConnected,
        );
      }
      final account = _acceptAuthentication(await pending, epoch);
      _requireExpectedIdentity(account.toConnectorIdentity(), expectedHash);
      return;
    }
    throw const GoogleConnectorAuthException(
      type: GoogleConnectorAuthErrorType.notConnected,
    );
  }

  bool get _isAndroid =>
      !kIsWeb && defaultTargetPlatform == TargetPlatform.android;

  Future<Map<String, String>> _authorizeAndroid(
    List<String> scopes,
    String expectedHash,
  ) async {
    final reply = await _requestAndroidAuthorization(
      scopes,
      expectedHash,
      accountEmail: currentIdentity?.email,
    );
    if (_currentAccount == null) _androidIdentity = reply.identity;
    _restoredScopes = List.unmodifiable(scopes);
    return _restoredHeaders = reply.headers;
  }

  Future<
    ({GoogleConnectorSignInIdentity identity, Map<String, String> headers})
  >
  _requestAndroidAuthorization(
    List<String> scopes,
    String expectedHash, {
    String? accountEmail,
    bool checkingConsent = false,
  }) async {
    final epoch = _epoch;
    _requireLive(epoch);
    final port = _googleSignIn;
    final reply =
        accountEmail != null && port is GoogleSignInAccountAuthorizationPort
        ? await (port as GoogleSignInAccountAuthorizationPort)
              .authorizeAccountWithoutResolution(
                scopes,
                accountEmail: accountEmail,
              )
        : await port.authorizeWithoutResolution(scopes);
    _requireLive(epoch);
    final id = reply?['id'];
    final email = reply?['email'];
    final granted = reply?['grantedScopes'];
    if (reply?['hasResolution'] != false ||
        id is! String ||
        (id.isEmpty || id.length > 512) ||
        email is! String ||
        (email.isEmpty || email.length > 254) ||
        granted is! List) {
      if (checkingConsent) {
        throw GoogleConnectorConsentException.partialGrant(
          requiredScopes: scopes,
          missingScopes: scopes,
        );
      }
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    final identity = GoogleConnectorSignInIdentity(id: id, email: email);
    if (identity.providerAccountIdHash != expectedHash) {
      if (checkingConsent) {
        throw const GoogleConnectorConsentException.accountMismatch();
      }
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    final missing = [
      for (final scope in scopes)
        if (!granted.contains(scope)) scope,
    ];
    if (missing.isNotEmpty) {
      if (checkingConsent) {
        throw GoogleConnectorConsentException.partialGrant(
          requiredScopes: scopes,
          missingScopes: missing,
        );
      }
      throw _AndroidScopeReadbackRefusal(
        requiredScopes: scopes,
        missingScopes: missing,
      );
    }
    final token = reply?['accessToken'];
    if (token is! String || token.isEmpty || token.length > 16384) {
      throw const GoogleConnectorAuthException(
        type: GoogleConnectorAuthErrorType.notConnected,
      );
    }
    return (
      identity: identity,
      headers: Map<String, String>.unmodifiable({
        'Authorization': 'Bearer $token',
      }),
    );
  }

  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
    String? expectedProviderAccountIdHash,
  }) async {
    final epoch = _epoch;
    _requireLive(epoch);
    _requireExpectedIdentity(currentIdentity, expectedProviderAccountIdHash);
    if (_isAndroid &&
        !promptIfNecessary &&
        expectedProviderAccountIdHash != null) {
      if (_restoredHeaders != null && listEquals(scopes, _restoredScopes)) {
        return _restoredHeaders;
      }
      return _authorizeAndroid(scopes, expectedProviderAccountIdHash);
    }
    final account = _currentAccount;
    final authClient =
        account?.authorizationClient ?? _googleSignIn.authorizationClient;
    final headers = await authClient.authorizationHeaders(
      scopes,
      promptIfNecessary: promptIfNecessary,
    );
    _requireLive(epoch);
    _requireExpectedIdentity(currentIdentity, expectedProviderAccountIdHash);
    return headers;
  }

  @override
  Future<void> clearAuthorizationToken(String accessToken) async {
    final epoch = _epoch;
    _requireLive(epoch);
    _restoredHeaders = null;
    await _googleSignIn.authorizationClient.clearAuthorizationToken(
      accessToken: accessToken,
    );
    _requireLive(epoch);
  }

  @override
  Future<void> disconnect() async {
    _requireLive();
    _pendingOwnEvent = null;
    _epoch++;
    final epoch = _epoch;
    _currentAccount = null;
    _androidIdentity = null;
    _restoredHeaders = null;
    await _googleSignIn.disconnect();
    _requireLive();
    // SDK sign-out events may advance the epoch; never restore prior state.
    if (_epoch < epoch) throw StateError('Invalid authorization generation');
  }

  @override
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    _pendingOwnEvent = null;
    _epoch++;
    _currentAccount = null;
    _androidIdentity = null;
    _restoredHeaders = null;
    // This removes a listener from the SDK's local broadcast controller.
    unawaited(_events.cancel());
  }
}

final class _NativeConsentAttempt {
  GoogleAccount? eventAccount;
  GoogleAuthErrorCode? eventFailure;
}

/// A matching Android account returned explicit scope readback.
final class _AndroidScopeReadbackRefusal extends GoogleConnectorAuthException {
  const _AndroidScopeReadbackRefusal({
    required super.requiredScopes,
    required super.missingScopes,
  }) : super(type: GoogleConnectorAuthErrorType.scopeMissing);
}
