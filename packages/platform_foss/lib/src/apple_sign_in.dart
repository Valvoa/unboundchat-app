// SPDX-License-Identifier: MIT
import 'package:platform_api/platform_api.dart';

/// Apple sign-in is absent from the Android FOSS graph by design.
final class FossAppleSignIn implements AppleSignInPort {
  /// Construction is inert.
  const FossAppleSignIn();

  @override
  bool get supported => false;

  @override
  Future<String?> identityToken({required String nonce}) async =>
      throw UnsupportedError('Apple sign-in is unavailable');
}
