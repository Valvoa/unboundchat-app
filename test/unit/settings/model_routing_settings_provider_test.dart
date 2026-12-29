// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/data/providers/model_routing_settings_provider.dart';
import 'package:unboundchat/features/settings/domain/model_routing_settings.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'new and existing accounts default to Exacto and opt-out survives restart',
    () async {
      SharedPreferences.setMockInitialValues({});
      final first = ProviderContainer();
      addTearDown(first.dispose);
      final defaults = await first.read(modelRoutingSettingsProvider.future);
      expect(defaults.exactoEnabled, true);
      expect(defaults.nonQuantizedOnly, false);
      await first
          .read(modelRoutingSettingsProvider.notifier)
          .setSettings(
            const ModelRoutingSettings(
              exactoEnabled: false,
              nonQuantizedOnly: false,
            ),
          );
      final restarted = ProviderContainer();
      addTearDown(restarted.dispose);
      final saved = await restarted.read(modelRoutingSettingsProvider.future);
      expect(saved.exactoEnabled, false);
      expect(saved.nonQuantizedOnly, false);
    },
  );

  test(
    'hydration awaits stored opt-out and is scoped to the account',
    () async {
      final account = LocalDataIdentity.authenticated(
        'routing-fixture-account',
      );
      SharedPreferences.setMockInitialValues({
        localDataPreferenceKey(
          account,
          ModelRoutingSettingsNotifier.storageKey,
        ): jsonEncode(
          const ModelRoutingSettings(exactoEnabled: false).toJson(),
        ),
      });
      final held = Completer<SharedPreferences>();
      final container = ProviderContainer(
        overrides: [
          localDataIdentityProvider.overrideWith(() => _Identity(account)),
          localDataSharedPreferencesProvider(
            account,
          ).overrideWithValue(held.future),
        ],
      );
      addTearDown(container.dispose);
      var resolved = false;
      final pending = container.read(modelRoutingSettingsProvider.future).then((
        value,
      ) {
        resolved = true;
        return value;
      });
      await Future<void>.delayed(Duration.zero);
      expect(resolved, false);
      held.complete(await SharedPreferences.getInstance());
      expect((await pending).exactoEnabled, false);
      final guest = ProviderContainer();
      addTearDown(guest.dispose);
      expect(
        (await guest.read(modelRoutingSettingsProvider.future)).exactoEnabled,
        true,
      );
    },
  );

  for (final mode in ['false_ack', 'readback_mismatch']) {
    test('failed persistence ($mode) cannot report a saved opt-out', () async {
      final prefs = _Preferences()..mode = mode;
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(Future.value(prefs)),
        ],
      );
      addTearDown(container.dispose);
      await container.read(modelRoutingSettingsProvider.future);
      await expectLater(
        container
            .read(modelRoutingSettingsProvider.notifier)
            .setSettings(const ModelRoutingSettings(exactoEnabled: false)),
        throwsStateError,
      );
      expect(container.read(modelRoutingSettingsProvider).hasError, true);
    });
  }

  test('partition closure joins actual pending preference write', () async {
    final prefs = _Preferences()..writeGate = Completer<bool>();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(Future.value(prefs)),
      ],
    );
    addTearDown(container.dispose);
    await container.read(modelRoutingSettingsProvider.future);
    final writing = container
        .read(modelRoutingSettingsProvider.notifier)
        .setSettings(const ModelRoutingSettings(exactoEnabled: false));
    final refused = expectLater(
      writing,
      throwsA(isA<LocalDataWorkAdmissionException>()),
    );
    await Future<void>.delayed(Duration.zero);
    var closed = false;
    final closing = container
        .read(localDataWorkAdmissionBarrierProvider)
        .closeAndWait()
        .then((_) => closed = true);
    await Future<void>.delayed(Duration.zero);
    expect(closed, false);
    prefs.writeGate!.complete(true);
    await refused;
    await closing;
    expect(closed, true);
    expect(container.read(modelRoutingSettingsProvider).hasError, true);
  });

  test('malformed stored preferences surface a failed load', () async {
    SharedPreferences.setMockInitialValues({
      ModelRoutingSettingsNotifier.storageKey: '{broken',
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await expectLater(
      container.read(modelRoutingSettingsProvider.future),
      throwsA(isA<FormatException>()),
    );
    expect(container.read(modelRoutingSettingsProvider).hasError, true);
  });
}

class _Identity extends LocalDataIdentityNotifier {
  _Identity(this.identity);
  final LocalDataIdentity identity;
  @override
  LocalDataIdentity build() => identity;
}

class _Preferences implements SharedPreferences {
  String? value;
  String? mode;
  Completer<bool>? writeGate;
  @override
  String? getString(String key) => value;
  @override
  Future<bool> setString(String key, String proposed) async {
    if (mode == 'false_ack') return false;
    final acknowledged = await (writeGate?.future ?? Future.value(true));
    if (acknowledged && mode != 'readback_mismatch') value = proposed;
    return acknowledged;
  }

  @override
  Future<void> reload() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
