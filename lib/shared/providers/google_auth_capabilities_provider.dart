// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unbound_platform/unbound_platform.dart';

/// The selected native provider; tests can substitute a fake or the FOSS port.
final googleSignInPortProvider = Provider<GoogleSignInPort>(
  (ref) => platformGoogleAuth.native,
);

/// Whether native Google controls belong in this distribution.
final nativeGoogleAuthAvailableProvider = Provider<bool>(
  (ref) => ref.watch(googleSignInPortProvider).supported,
);

/// Connector browser OAuth is already supported on Windows and Linux only.
final googleConnectorAvailableProvider = Provider<bool>(
  (ref) =>
      ref.watch(nativeGoogleAuthAvailableProvider) ||
      (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux)),
);

/// Sync retains its existing desktop browser OAuth, including macOS.
final googleSyncSignInAvailableProvider = Provider<bool>(
  (ref) =>
      ref.watch(nativeGoogleAuthAvailableProvider) ||
      (!kIsWeb &&
          (defaultTargetPlatform == TargetPlatform.windows ||
              defaultTargetPlatform == TargetPlatform.linux ||
              defaultTargetPlatform == TargetPlatform.macOS)),
);
