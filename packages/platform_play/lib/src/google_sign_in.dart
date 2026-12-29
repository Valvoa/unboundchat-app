// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/services.dart';
import 'package:google_sign_in/google_sign_in.dart' as sdk;
import 'package:platform_api/platform_api.dart';

GoogleAuthException _error(sdk.GoogleSignInException error) =>
    GoogleAuthException(
      code: switch (error.code) {
        sdk.GoogleSignInExceptionCode.canceled => GoogleAuthErrorCode.canceled,
        sdk.GoogleSignInExceptionCode.interrupted =>
          GoogleAuthErrorCode.interrupted,
        sdk.GoogleSignInExceptionCode.clientConfigurationError =>
          GoogleAuthErrorCode.clientConfigurationError,
        sdk.GoogleSignInExceptionCode.providerConfigurationError =>
          GoogleAuthErrorCode.providerConfigurationError,
        sdk.GoogleSignInExceptionCode.uiUnavailable =>
          GoogleAuthErrorCode.uiUnavailable,
        sdk.GoogleSignInExceptionCode.userMismatch =>
          GoogleAuthErrorCode.userMismatch,
        _ => GoogleAuthErrorCode.unknownError,
      },
    );

Future<T> _call<T>(Future<T> Function() action) async {
  try {
    return await action();
  } on sdk.GoogleSignInException catch (error, stack) {
    Error.throwWithStackTrace(_error(error), stack);
  }
}

/// A thin bridge; account lifetime and initialization stay with the host.
final class PlayGoogleSignIn
    implements GoogleSignInPort, GoogleSignInAccountAuthorizationPort {
  /// Construction makes no SDK or channel calls.
  PlayGoogleSignIn();

  static final _accounts = Expando<GoogleAccount>();
  static const _android = MethodChannel(
    'com.marko.unboundchat/google_connector_authorization',
  );

  GoogleAccount _account(sdk.GoogleSignInAccount account) =>
      _accounts[account] ??= _Account(account);

  @override
  bool get supported => true;

  @override
  Future<void> initialize({String? clientId, String? serverClientId}) => _call(
    () => sdk.GoogleSignIn.instance.initialize(
      clientId: clientId,
      serverClientId: serverClientId,
    ),
  );

  @override
  bool supportsAuthenticate() =>
      sdk.GoogleSignIn.instance.supportsAuthenticate();

  @override
  Future<GoogleAccount> authenticate({List<String> scopeHint = const []}) =>
      _call(
        () async => _account(
          await sdk.GoogleSignIn.instance.authenticate(scopeHint: scopeHint),
        ),
      );

  @override
  Future<GoogleAccount?>? attemptLightweightAuthentication() {
    final pending = sdk.GoogleSignIn.instance
        .attemptLightweightAuthentication();
    return pending == null
        ? null
        : _call(() async {
            final account = await pending;
            return account == null ? null : _account(account);
          });
  }

  @override
  Stream<GoogleAuthenticationEvent> get authenticationEvents => sdk
      .GoogleSignIn
      .instance
      .authenticationEvents
      .map<GoogleAuthenticationEvent>(
        (event) => switch (event) {
          sdk.GoogleSignInAuthenticationEventSignIn(:final user) =>
            GoogleAuthenticationSignIn(_account(user)),
          sdk.GoogleSignInAuthenticationEventSignOut() =>
            const GoogleAuthenticationSignOut(),
        },
      )
      .transform(
        StreamTransformer.fromHandlers(
          handleError: (Object error, StackTrace stack, sink) => sink.addError(
            error is sdk.GoogleSignInException ? _error(error) : error,
            stack,
          ),
        ),
      );

  @override
  GoogleAuthorizationClient get authorizationClient =>
      _Authorization(sdk.GoogleSignIn.instance.authorizationClient);

  @override
  Future<Map<String, dynamic>?> authorizeWithoutResolution(
    List<String> scopes,
  ) => _android.invokeMapMethod<String, dynamic>('authorizeWithoutResolution', {
    'scopes': scopes,
  });

  @override
  Future<Map<String, dynamic>?> authorizeAccountWithoutResolution(
    List<String> scopes, {
    required String accountEmail,
  }) => _android.invokeMapMethod<String, dynamic>(
    'authorizeWithoutResolution',
    {'scopes': scopes, 'accountEmail': accountEmail},
  );

  @override
  Future<void> disconnect() => _call(sdk.GoogleSignIn.instance.disconnect);
}

final class _Account implements GoogleAccount {
  _Account(this._account);
  final sdk.GoogleSignInAccount _account;
  @override
  String get id => _account.id;
  @override
  String get email => _account.email;
  @override
  String? get displayName => _account.displayName;
  @override
  String? get photoUrl => _account.photoUrl;
  @override
  String? get idToken => _account.authentication.idToken;
  @override
  GoogleAuthorizationClient get authorizationClient =>
      _Authorization(_account.authorizationClient);
}

final class _Authorization implements GoogleAuthorizationClient {
  _Authorization(this._client);
  final sdk.GoogleSignInAuthorizationClient _client;
  @override
  Future<Map<String, String>?> authorizationHeaders(
    List<String> scopes, {
    required bool promptIfNecessary,
  }) => _call(
    () => _client.authorizationHeaders(
      scopes,
      promptIfNecessary: promptIfNecessary,
    ),
  );
  @override
  Future<void> clearAuthorizationToken({required String accessToken}) =>
      _call(() => _client.clearAuthorizationToken(accessToken: accessToken));
}
