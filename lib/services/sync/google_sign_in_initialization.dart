// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:unbound_platform/unbound_platform.dart';

import '../../core/config/backend_build_profile.dart';

/// The small part of Google Sign-In setup used by the test-only helper.
typedef GoogleSignInInitialize =
    Future<void> Function({String? clientId, String? serverClientId});

/// Owns the one allowed setup attempt for the process-wide Google SDK.
final class GoogleSignInInitialization {
  GoogleSignInInitialization._(this._initialize);

  /// Creates an isolated owner for synthetic tests only.
  @visibleForTesting
  GoogleSignInInitialization.forTesting({
    required GoogleSignInInitialize initialize,
  }) : _initialize = initialize;

  /// Creates one setup owner for an injected distribution port.
  GoogleSignInInitialization.forPort(GoogleSignInPort port)
    : _initialize = port.initialize;

  static final _portOwners = Expando<GoogleSignInInitialization>();

  /// Shares setup across consumers, including an explicitly injected port.
  static GoogleSignInInitialization ownerFor(GoogleSignInPort? port) {
    if (port == null || identical(port, platformGoogleAuth.native)) {
      return sharedGoogleSignInInitialization;
    }
    return _portOwners[port] ??= GoogleSignInInitialization.forPort(port);
  }

  static String get _iosClientId =>
      BackendBuildProfile.selected.googleIosClientId;

  final GoogleSignInInitialize _initialize;
  Future<void>? _result;

  /// The checked server identity used by native and injectable callers.
  static String get serverClientIdForSelectedProfile =>
      BackendBuildProfile.selected.googleWebClientId;

  /// The selected Apple client identity, used only on iOS.
  static String? get iosClientIdForCurrentPlatform {
    if (kIsWeb || defaultTargetPlatform != TargetPlatform.iOS) return null;
    return _iosClientId;
  }

  /// Returns the same result forever, including a failed first attempt.
  Future<void> ensureInitialized() {
    return _result ??= _initialize(
      clientId: iosClientIdForCurrentPlatform,
      serverClientId: serverClientIdForSelectedProfile,
    );
  }
}

Future<void> _initializeSharedGoogleSignIn({
  String? clientId,
  String? serverClientId,
}) {
  return platformGoogleAuth.native.initialize(
    clientId: clientId,
    serverClientId: serverClientId,
  );
}

/// The only production owner of GoogleSignIn.instance initialization.
final sharedGoogleSignInInitialization = GoogleSignInInitialization._(
  _initializeSharedGoogleSignIn,
);
