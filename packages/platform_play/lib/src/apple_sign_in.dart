// SPDX-License-Identifier: MIT
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:platform_api/platform_api.dart';
import 'package:sign_in_with_apple/sign_in_with_apple.dart' as sdk;

/// Retains the store/Apple SDK call; account ownership stays with the host.
final class PlayAppleSignIn implements AppleSignInPort {
  /// Construction makes no SDK calls.
  const PlayAppleSignIn();

  @override
  bool get supported => !kIsWeb && (Platform.isIOS || Platform.isMacOS);

  @override
  Future<String?> identityToken({required String nonce}) async {
    try {
      final credential = await sdk.SignInWithApple.getAppleIDCredential(
        scopes: [
          sdk.AppleIDAuthorizationScopes.email,
          sdk.AppleIDAuthorizationScopes.fullName,
        ],
        nonce: nonce,
      );
      return credential.identityToken;
    } on sdk.SignInWithAppleAuthorizationException catch (error, stack) {
      Error.throwWithStackTrace(
        AppleAuthException(
          code: switch (error.code) {
            sdk.AuthorizationErrorCode.canceled => AppleAuthErrorCode.canceled,
            sdk.AuthorizationErrorCode.failed => AppleAuthErrorCode.failed,
            sdk.AuthorizationErrorCode.invalidResponse =>
              AppleAuthErrorCode.invalidResponse,
            sdk.AuthorizationErrorCode.notHandled =>
              AppleAuthErrorCode.notHandled,
            sdk.AuthorizationErrorCode.notInteractive =>
              AppleAuthErrorCode.notInteractive,
            sdk.AuthorizationErrorCode.unknown => AppleAuthErrorCode.unknown,
            sdk.AuthorizationErrorCode.credentialExport =>
              AppleAuthErrorCode.credentialExport,
            sdk.AuthorizationErrorCode.credentialImport =>
              AppleAuthErrorCode.credentialImport,
            sdk.AuthorizationErrorCode.matchedExcludedCredential =>
              AppleAuthErrorCode.matchedExcludedCredential,
          },
          message: error.message,
        ),
        stack,
      );
    }
  }
}
