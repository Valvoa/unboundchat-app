// SPDX-License-Identifier: MIT
import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';

// ignore: avoid_relative_lib_imports
import '../../../../packages/platform_foss/lib/unbound_platform.dart' as foss;

void main() {
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  for (final platform in TargetPlatform.values) {
    test('FOSS Google controls follow qualified routes on $platform', () {
      debugDefaultTargetPlatformOverride = platform;
      final container = ProviderContainer(
        overrides: [
          googleSignInPortProvider.overrideWithValue(
            foss.platformGoogleAuth.native,
          ),
        ],
      );
      addTearDown(container.dispose);
      expect(container.read(nativeGoogleAuthAvailableProvider), isFalse);
      expect(
        container.read(googleConnectorAvailableProvider),
        platform == TargetPlatform.windows || platform == TargetPlatform.linux,
      );
      expect(
        container.read(googleSyncSignInAvailableProvider),
        platform == TargetPlatform.windows ||
            platform == TargetPlatform.linux ||
            platform == TargetPlatform.macOS,
      );
    });
  }
}
