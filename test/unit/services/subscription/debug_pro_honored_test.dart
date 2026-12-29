// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/settings/dev_mode_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';

/// Synchronous dev-mode notifier that skips SharedPreferences so the gating
/// invariant can be asserted deterministically.
class _FakeDevMode extends Notifier<bool> implements DevModeNotifier {
  _FakeDevMode(this._initial);

  final bool _initial;

  @override
  bool build() => _initial;

  @override
  Future<void> setEnabled(bool enabled) async => state = enabled;
}

bool _honored({required bool debugBuild, required bool devMode}) {
  final container = ProviderContainer(
    overrides: [
      isDebugBuildProvider.overrideWithValue(debugBuild),
      devModeProvider.overrideWith(() => _FakeDevMode(devMode)),
    ],
  );
  addTearDown(container.dispose);
  return container.read(debugProHonoredProvider);
}

void main() {
  group('debugProHonoredProvider', () {
    test('debug builds always honor the dev Pro override', () {
      expect(_honored(debugBuild: true, devMode: false), isTrue);
      expect(_honored(debugBuild: true, devMode: true), isTrue);
    });

    test('release builds never honor it, including with Dev Mode enabled', () {
      expect(_honored(debugBuild: false, devMode: false), isFalse);
      expect(_honored(debugBuild: false, devMode: true), isFalse);
    });

    test('release Dev Mode grant cannot unlock Pro or sync', () {
      final container = ProviderContainer(
        overrides: [
          isDebugBuildProvider.overrideWithValue(false),
          devModeProvider.overrideWith(() => _FakeDevMode(true)),
          entitlementNowProvider.overrideWithValue(() => DateTime(2026, 7, 21)),
          subscriptionStatusProvider.overrideWithValue(
            AsyncData(
              SubscriptionStatus.free(
                verification: EntitlementVerification.reconciled,
              ),
            ),
          ),
          debugProActiveProvider.overrideWith((_) => Future.value(true)),
          debugProExpirationProvider.overrideWith(
            (_) => Future.value(DateTime(2030)),
          ),
        ],
      );
      addTearDown(container.dispose);

      expect(container.read(effectiveProProvider), isFalse);
      expect(container.read(syncAccessProvider), isFalse);
    });
  });
}
