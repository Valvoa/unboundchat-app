// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/features/settings/data/providers/download_location_provider.dart';

import '../../helpers/service_failure_logs.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(() {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() => debugDefaultTargetPlatformOverride = null);

  test('acknowledged custom path and ask mode survive restart', () async {
    final logs = captureServiceFailureLogs();
    final first = ProviderContainer();
    addTearDown(first.dispose);
    expect(
      (await first.read(downloadLocationProvider.future)).modeToken,
      'default',
    );
    await first
        .read(downloadLocationProvider.notifier)
        .setLocation(
          const DownloadLocation(
            customPath: '/private-sentinel',
            askEveryTime: true,
          ),
        );
    final restarted = ProviderContainer();
    addTearDown(restarted.dispose);
    final loaded = await restarted.read(downloadLocationProvider.future);
    expect(loaded.customPath, '/private-sentinel');
    expect(loaded.askEveryTime, true);
    expect(
      logs.join(),
      contains('storage.download_mode.observed mode=default'),
    );
    expect(logs.join(), contains('storage.download_mode.observed mode=ask'));
    expect(logs.join(), isNot(contains('private-sentinel')));
  });

  test('hydration waits instead of admitting an unsaved default', () async {
    final gate = Completer<SharedPreferences>();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(gate.future),
      ],
    );
    addTearDown(container.dispose);
    var hydrated = false;
    final loading = container.read(downloadLocationProvider.future).then((
      value,
    ) {
      hydrated = true;
      return value;
    });
    await Future<void>.delayed(Duration.zero);
    expect(hydrated, false);
    gate.complete(await SharedPreferences.getInstance());
    expect((await loading).modeToken, 'default');
  });

  test('Guest and account switches hydrate only their own choice', () async {
    const guest = LocalDataIdentity.guest();
    final account = LocalDataIdentity.authenticated('download-fixture');
    SharedPreferences.setMockInitialValues({
      downloadLocationPreferenceKey: const DownloadLocation(
        customPath: '/guest',
      ).encode(),
      localDataPreferenceKey(account, downloadLocationPreferenceKey):
          const DownloadLocation(askEveryTime: true).encode(),
    });
    final container = ProviderContainer(
      overrides: [localDataIdentityProvider.overrideWith(_Identity.new)],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(downloadLocationProvider, (_, _) {});
    addTearDown(subscription.close);
    expect(
      (await container.read(downloadLocationProvider.future)).customPath,
      '/guest',
    );
    (container.read(localDataIdentityProvider.notifier) as _Identity).switchTo(
      account,
    );
    expect(
      (await container.read(downloadLocationProvider.future)).modeToken,
      'ask',
    );
    (container.read(localDataIdentityProvider.notifier) as _Identity).switchTo(
      guest,
    );
    expect(
      (await container.read(downloadLocationProvider.future)).customPath,
      '/guest',
    );
  });

  for (final mode in ['false_ack', 'readback_mismatch']) {
    test(
      'persistence $mode never acknowledges a choice and logs failure',
      () async {
        final logs = captureServiceFailureLogs();
        final prefs = _Preferences()..mode = mode;
        final container = ProviderContainer(
          overrides: [
            localDataSharedPreferencesProvider(
              const LocalDataIdentity.guest(),
            ).overrideWithValue(Future.value(prefs)),
          ],
        );
        addTearDown(container.dispose);
        await container.read(downloadLocationProvider.future);
        await expectLater(
          container
              .read(downloadLocationProvider.notifier)
              .setLocation(
                const DownloadLocation(customPath: '/private-sentinel'),
              ),
          throwsStateError,
        );
        expect(container.read(downloadLocationProvider).hasError, true);
        expect(logs.join(), contains('storage.download_preference.failed'));
        expect(logs.join(), contains('errorCode=download_preference_failed'));
        expect(logs.join(), isNot(contains('private-sentinel')));
      },
    );
  }

  test('choice is not exposed until persistence and readback settle', () async {
    final prefs = _Preferences()..gate = Completer<bool>();
    final container = ProviderContainer(
      overrides: [
        localDataSharedPreferencesProvider(
          const LocalDataIdentity.guest(),
        ).overrideWithValue(Future.value(prefs)),
      ],
    );
    addTearDown(container.dispose);
    await container.read(downloadLocationProvider.future);
    final saving = container
        .read(downloadLocationProvider.notifier)
        .setAskEveryTime(true);
    await Future<void>.delayed(Duration.zero);
    expect(container.read(downloadLocationProvider).isLoading, true);
    prefs.gate!.complete(true);
    await saving;
    expect(
      container.read(downloadLocationProvider).requireValue.askEveryTime,
      true,
    );
  });

  test(
    'partition close waits for write and refuses late publication',
    () async {
      final logs = captureServiceFailureLogs();
      final prefs = _Preferences()..gate = Completer<bool>();
      final container = ProviderContainer(
        overrides: [
          localDataSharedPreferencesProvider(
            const LocalDataIdentity.guest(),
          ).overrideWithValue(Future.value(prefs)),
        ],
      );
      addTearDown(container.dispose);
      await container.read(downloadLocationProvider.future);
      final saving = container
          .read(downloadLocationProvider.notifier)
          .setAskEveryTime(true);
      final refused = expectLater(
        saving,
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
      prefs.gate!.complete(true);
      await refused;
      await closing;
      expect(closed, true);
      expect(logs.join(), contains('storage.download_preference.failed'));
    },
  );

  test('cancelled folder picker leaves preference unchanged', () async {
    final container = ProviderContainer(
      overrides: [
        downloadFolderPickerProvider.overrideWithValue(() async => null),
      ],
    );
    addTearDown(container.dispose);
    await container.read(downloadLocationProvider.future);
    await container.read(downloadLocationProvider.notifier).chooseFolder();
    expect((await SharedPreferences.getInstance()).getKeys(), isEmpty);
  });

  test('corrupt persisted choice logs a failed hydration', () async {
    final logs = captureServiceFailureLogs();
    SharedPreferences.setMockInitialValues({
      downloadLocationPreferenceKey: '{bad',
    });
    final container = ProviderContainer();
    addTearDown(container.dispose);
    await expectLater(
      container.read(downloadLocationProvider.future),
      throwsA(isA<FormatException>()),
    );
    expect(logs.join(), contains('storage.download_preference.failed'));
  });
}

class _Identity extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() => const LocalDataIdentity.guest();
  void switchTo(LocalDataIdentity value) => state = value;
}

class _Preferences implements SharedPreferences {
  String? value;
  String? mode;
  Completer<bool>? gate;
  @override
  String? getString(String key) => value;
  @override
  Future<bool> setString(String key, String proposed) async {
    if (mode == 'false_ack') return false;
    final acknowledged = await (gate?.future ?? Future.value(true));
    if (acknowledged && mode != 'readback_mismatch') value = proposed;
    return acknowledged;
  }

  @override
  Future<void> reload() async {}
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
