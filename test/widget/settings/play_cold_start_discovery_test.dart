// SPDX-License-Identifier: MIT
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../helpers/update_manifest_adapter.dart';

const _preferencesChannel = MethodChannel(
  'plugins.flutter.io/shared_preferences',
);
const _playChannel = MethodChannel('com.marko.unboundchat/play_update');
const _offerBuild = 6;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'second_cold_start_finds_play_offer_after_an_unavailable_check',
    () async {
      final persisted = await _coldStart(
        seed: {'flutter.last_update_check': 1},
        playAvailable: false,
        verify: (state, playCalls) {
          expect(playCalls, ['check']);
          expect(state.lastResult, isNotNull);
          expect(state.error, isNull);
          expect(state.hasUpdate, isFalse);
        },
      );

      await _coldStart(
        seed: persisted,
        playAvailable: true,
        verify: (state, playCalls) {
          expect(
            state.hasUpdate,
            isTrue,
            reason: 'Start 2 found the Play offer',
          );
          expect(state.lastResult?.latestBuildCode, _offerBuild);
          expect(state.playAction, PlayUpdateAction.flexible);
          expect(playCalls, ['check']);
        },
      );
    },
  );

  test('a recent stamp still lets startup discover a Play offer', () async {
    final manifest = UpdateManifestAdapter(newer: false);
    await _coldStart(
      seed: {
        'flutter.last_update_check': DateTime.now().millisecondsSinceEpoch,
      },
      playAvailable: true,
      startupManifest: manifest,
      verify: (state, playCalls) {
        expect(
          state.hasUpdate,
          isTrue,
          reason:
              'Play calls: $playCalls. Manifest GETs: ${manifest.requests}.',
        );
        expect(state.lastResult?.latestBuildCode, _offerBuild);
        expect(state.playAction, PlayUpdateAction.flexible);
        expect(playCalls.where((method) => method == 'check'), ['check']);
        expect(manifest.requests, 1);
        expect(playCalls.where((method) => method == 'reconcile'), [
          'reconcile',
        ]);
      },
    );
  });
}

Future<Map<String, Object>> _coldStart({
  required Map<String, Object> seed,
  required bool playAvailable,
  UpdateManifestAdapter? startupManifest,
  required void Function(UpdateState state, List<String> playCalls) verify,
}) async {
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final storedValues = Map<String, Object>.of(seed);
  final playCalls = <String>[];
  final dio = Dio()..httpClientAdapter = UpdateManifestAdapter(newer: false);
  if (startupManifest != null) dio.httpClientAdapter = startupManifest;
  final container = ProviderContainer(
    overrides: [
      appUpdateServiceProvider.overrideWithValue(
        AppUpdateService(
          dio: dio,
          isAndroid: () => true,
          isWindows: () => false,
          isDirectAndroid: () => false,
        ),
      ),
    ],
  );

  SharedPreferences.resetStatic();
  // PackageInfo has no public reset. This mock is scoped to the test-file isolate.
  PackageInfo.setMockInitialValues(
    appName: 'UnboundChat',
    packageName: 'com.marko.unboundchat',
    version: '1.0.0',
    buildNumber: '1',
    buildSignature: '',
    installerStore: 'com.android.vending',
  );
  debugDefaultTargetPlatformOverride = TargetPlatform.android;
  messenger.setMockMethodCallHandler(_preferencesChannel, (call) async {
    switch (call.method) {
      case 'getAll':
        return storedValues;
      case 'setInt':
        storedValues[call.arguments['key'] as String] =
            call.arguments['value'] as int;
        return true;
      default:
        throw MissingPluginException(call.method);
    }
  });
  messenger.setMockMethodCallHandler(_playChannel, (call) async {
    playCalls.add(call.method);
    return switch (call.method) {
      'check' when playAvailable => {
        'available': true,
        'availabilityKnown': true,
        'flexibleAllowed': true,
        'immediateAllowed': false,
        'downloaded': false,
        'inProgress': false,
        'versionCode': _offerBuild,
        'priority': 0,
        'lease': 'selection',
      },
      'check' => throw PlatformException(code: 'unavailable'),
      'reconcile' => {'status': 'ok', 'operation': null},
      _ => throw MissingPluginException(call.method),
    };
  });

  try {
    if (startupManifest != null) {
      await container.read(updateNotifierProvider.notifier).checkOnStartup();
      verify(container.read(updateNotifierProvider), playCalls);
      return storedValues;
    }
    await container.read(updateNotifierProvider.notifier).checkForUpdates();
    verify(container.read(updateNotifierProvider), playCalls);

    // Read back the platform store's committed values between starts.
    return (await _preferencesChannel.invokeMapMethod<String, Object>(
      'getAll',
    ))!;
  } finally {
    container.dispose();
    dio.close(force: true);
    messenger.setMockMethodCallHandler(_playChannel, null);
    messenger.setMockMethodCallHandler(_preferencesChannel, null);
    debugDefaultTargetPlatformOverride = null;
    SharedPreferences.resetStatic();
  }
}
