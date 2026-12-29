// SPDX-License-Identifier: MIT
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/privacy/ai_transfer_client_admission.dart';
import 'package:unboundchat/services/privacy/privacy_settings_provider.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}

class _Preferences extends Fake implements SharedPreferences {
  _Preferences(this.value);
  bool value;
  @override
  bool? getBool(String key) => value;
  @override
  Future<bool> setBool(String key, bool value) async {
    this.value = value;
    return true;
  }

  @override
  Future<void> reload() async {}
}

/// Real notifier and immutable policy over explicitly isolated preferences.
class RuntimePrivacyFixture {
  RuntimePrivacyFixture(
    this.identity, {
    bool enabled = false,
    LocalDataWorkAdmissionBarrier? barrier,
    Future<SharedPreferences>? preferences,
  }) : barrier = barrier ?? LocalDataWorkAdmissionBarrier(identity) {
    container = ProviderContainer(
      overrides: [
        localDataIdentityProvider.overrideWith(() => _Identity(identity)),
        localDataWorkAdmissionBarrierProvider.overrideWithValue(this.barrier),
        localDataSharedPreferencesProvider(
          identity,
        ).overrideWithValue(preferences ?? Future.value(_Preferences(enabled))),
        entitlementAccessProvider.overrideWithValue(
          const EntitlementAccessState(
            pro: EntitlementDecision.granted,
            sync: EntitlementDecision.granted,
          ),
        ),
      ],
    );
    addTearDown(dispose);
  }
  final LocalDataIdentity identity;
  final LocalDataWorkAdmissionBarrier barrier;
  late final ProviderContainer container;
  bool _disposed = false;
  Future<PrivacyPolicyRequest> read(LocalDataIdentity expected) {
    if (_disposed || expected != identity) {
      throw const AiTransferAdmissionException(
        AiTransferAdmissionFailure.contextChanged,
      );
    }
    return waitForPrivacyPolicy(
      settings: container.read(privacySettingsProvider.notifier),
      readProDecision: () => EntitlementDecision.granted,
      ownerIsCurrent: () => !_disposed,
    );
  }

  Future<void> setEnabled(bool value) =>
      container.read(privacySettingsProvider.notifier).setZdrEnabled(value);
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    container.dispose();
  }
}

/// Production factory remains required; only isolated fixtures choose disabled.
Future<PrivacyPolicyRequest> runtimePrivacyPolicyFixture(
  LocalDataIdentity identity,
) => RuntimePrivacyFixture(identity).read(identity);
