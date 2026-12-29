// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../../helpers/fake_play_updates.dart';
import '../../../helpers/update_manifest_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakePlayUpdates play;
  late ProviderContainer container;

  UpdateNotifier init(PlayUpdateAction action) {
    SharedPreferences.setMockInitialValues({});
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.marko.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: 'com.android.vending',
    );
    play = FakePlayUpdates()
      ..priority = action == PlayUpdateAction.immediate ? 4 : 0
      ..status = action == PlayUpdateAction.restart
          ? FakeInstallStatus.downloaded
          : FakeInstallStatus.unknown;
    final service = AppUpdateService(
      dio: Dio()..httpClientAdapter = UpdateManifestAdapter(),
      playUpdates: play,
      isAndroid: () => true,
      isWindows: () => false,
      isDirectAndroid: () => false,
    );
    container = ProviderContainer(
      overrides: [appUpdateServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    return container.read(updateNotifierProvider.notifier);
  }

  test('flexible flow waits for download and then waits for Restart', () async {
    final notifier = init(PlayUpdateAction.flexible);
    final download = Completer<PlayUpdateResult>();
    play.pendingDownload = download.future;
    await notifier.checkForUpdates();
    final flow = notifier.startPlayUpdate();
    expect(container.read(updateNotifierProvider).isDownloading, isTrue);
    await notifier.startPlayUpdate();
    await Future<void>.delayed(Duration.zero);
    expect(play.flexibleStarts, 1);
    expect(play.completions, 0);
    download.complete(PlayUpdateResult.success);
    await flow;
    expect(
      container.read(updateNotifierProvider).playAction,
      PlayUpdateAction.restart,
    );
    expect(play.completions, 0);
    await notifier.checkForUpdates();
    expect(container.read(updateNotifierProvider).playUpdateReady, isTrue);
    notifier.dismiss();
    await notifier.skipVersion();
    expect(container.read(updateNotifierProvider).hasUpdate, isTrue);
    await notifier.startPlayUpdate();
    expect(play.completions, 1);
  });

  test('immediate choice calls only the immediate API', () async {
    final notifier = init(PlayUpdateAction.immediate);
    await notifier.checkForUpdates();
    await notifier.skipVersion();
    expect(container.read(updateNotifierProvider).hasUpdate, isTrue);
    await notifier.startPlayUpdate();
    expect(play.immediateStarts, 1);
    expect(play.flexibleStarts, 0);
    expect(container.read(updateNotifierProvider).hasUpdate, isFalse);
  });

  test('user denial keeps a retry and never offers Restart', () async {
    final notifier = init(PlayUpdateAction.flexible);
    play.flowResult = PlayUpdateResult.userDeniedUpdate;
    await notifier.checkForUpdates();
    await notifier.startPlayUpdate();
    final state = container.read(updateNotifierProvider);
    expect(state.playUpdateReady, isFalse);
    expect(state.isDownloading, isFalse);
    expect(state.error, isNull);
  });

  test('a failed download gives feedback and never offers Restart', () async {
    final notifier = init(PlayUpdateAction.flexible);
    play.flowResult = PlayUpdateResult.inAppUpdateFailed;
    await notifier.checkForUpdates();
    await notifier.startPlayUpdate();
    final state = container.read(updateNotifierProvider);
    expect(state.playUpdateReady, isFalse);
    expect(state.isDownloading, isFalse);
    expect(state.error, isNotNull);
  });
  test(
    'retry refreshes the offer and hides it if the rollout is gone',
    () async {
      final notifier = init(PlayUpdateAction.flexible);
      play.flowResult = PlayUpdateResult.userDeniedUpdate;
      await notifier.checkForUpdates();
      await notifier.startPlayUpdate();
      play.availability = FakeUpdateAvailability.updateNotAvailable;
      await notifier.startPlayUpdate();
      expect(play.checks, 2);
      expect(play.flexibleStarts, 1);
      expect(container.read(updateNotifierProvider).hasUpdate, isFalse);
    },
  );
  test('Skip hides this Play build and keeps the next build visible', () async {
    final notifier = init(PlayUpdateAction.flexible);
    await notifier.checkForUpdates();
    await notifier.skipVersion();
    expect(container.read(updateNotifierProvider).hasUpdate, isFalse);
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove('last_update_check');
    await notifier.checkForUpdates();
    expect(container.read(updateNotifierProvider).hasUpdate, isFalse);
    play.versionCode = 3;
    await prefs.remove('last_update_check');
    await notifier.checkForUpdates();
    expect(container.read(updateNotifierProvider).hasUpdate, isTrue);
  });

  test('a second automatic check keeps the offered Play update', () async {
    final notifier = init(PlayUpdateAction.flexible);
    await notifier.checkForUpdates();
    await notifier.checkForUpdates();
    expect(
      container.read(updateNotifierProvider).playAction,
      PlayUpdateAction.flexible,
    );
    expect(play.checks, 1);
  });
}
