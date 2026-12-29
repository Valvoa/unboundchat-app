// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_settings_provider.dart';
import 'package:unboundchat/services/update/app_update_service.dart';
import 'package:unboundchat/services/update/play_update_port.dart';
import 'package:unboundchat/services/update/update_info.dart';
import 'package:unboundchat/services/update/update_provider.dart';

import '../../../helpers/fake_play_updates.dart';
import '../../../helpers/update_manifest_adapter.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late FakePlayUpdates play;
  late UpdateManifestAdapter manifest;
  late List<String> logs;

  void package({String? installer = 'com.android.vending'}) {
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.marko.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: installer,
    );
  }

  AppUpdateService service() => AppUpdateService(
    dio: Dio()..httpClientAdapter = manifest,
    playUpdates: play,
    isWindows: () => false,
    isAndroid: () => true,
    isDirectAndroid: () => false,
  );

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    package();
    play = FakePlayUpdates();
    manifest = UpdateManifestAdapter();
    logs = [];
    AppLogger.instance
      ..updateSettings(
        const LogSettings(debugEnabled: true, analyticsEnabled: true),
      )
      ..installSessionSink(logs.add);
  });
  tearDown(() {
    AppLogger.instance
      ..clearSessionSink()
      ..updateSettings(const LogSettings());
  });

  test(
    'malformed Play manifest fields stay out of both formatted sinks',
    () async {
      const version = 'ManifestVersionCanary';
      const minimum = 'ManifestMinimumCanary';
      final directory = await Directory(
        'build',
      ).createTemp('play-manifest-log-');
      final file = File('${directory.path}/app.log');
      final logger = AppLogger.forTesting(logFile: file)
        ..installSessionSink(logs.add);
      AppLogger.instanceForTesting = logger;
      addTearDown(() async {
        AppLogger.instanceForTesting = null;
        await directory.delete(recursive: true);
      });
      manifest.pendingResponse = Future.value(
        ResponseBody.fromString(
          '{"version":"$version","build_number":2,'
          '"android_min_version":"$minimum",'
          '"download_url":"https://unboundchat.net/download"}',
          200,
        ),
      );

      expect(
        (await service().checkForUpdates()).playAction,
        PlayUpdateAction.flexible,
      );
      await logger.waitForPendingWrites();
      final sinks = {
        'session': logs.join('\n'),
        'durable': await file.readAsString(),
      };
      for (final output in sinks.values) {
        expect(
          output,
          contains(
            'event=ui.update_version_comparison.degraded operation=parse',
          ),
        );
        expect(
          output,
          contains(
            'event=ui.update_version_comparison.degraded operation=compare',
          ),
        );
        expect(output, contains('Error type: FormatException'));
      }
      expect([
        for (final entry in sinks.entries)
          for (final sentinel in [version, minimum])
            if (entry.value.contains(sentinel)) '${entry.key}: $sentinel',
      ], isEmpty);
    },
  );

  test('Play available offers the flexible flow', () async {
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.flexible);
    expect(result.isForced, isFalse);
    expect(play.flexibleStarts, 0);
  });

  test(
    'behind count uses the Play code rather than the manifest build',
    () async {
      play.versionCode = 6;
      final result = await service().checkForUpdates();
      expect(result.latestBuildCode, 6);
      expect(result.behindCount, 5);
      expect(
        logs,
        contains(
          allOf(contains('result=available'), contains('behindCount=5')),
        ),
      );
    },
  );

  test('unknown Play code does not use a different manifest build', () async {
    play.pendingCheck = Future.value(
      const StoreUpdate(
        available: true,
        flexibleAllowed: true,
        immediateAllowed: true,
        downloaded: false,
      ),
    );
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.flexible);
    expect(result.latestBuildCode, isNull);
    expect(result.behindCount, isNull);
    expect(logs, isNot(contains(contains('behindCount='))));
  });

  test('manifest fallback calculates behind count without Play', () async {
    package(installer: null);
    final result = await service().checkForUpdates();
    expect(play.checks, 0);
    expect(result.latestBuildCode, 2);
    expect(result.behindCount, 1);
    expect(
      logs,
      contains(allOf(contains('result=available'), contains('behindCount=1'))),
    );
  });

  test('below Android minimum offers immediate', () async {
    manifest = UpdateManifestAdapter(minimum: '1.0.1');
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.immediate);
    expect(result.isForced, isTrue);
  });

  test('high Play priority offers immediate', () async {
    play.priority = 4;
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.immediate);
    expect(result.isForced, isFalse);
  });

  test('Play says none suppresses a newer manifest banner', () async {
    play.availability = FakeUpdateAvailability.updateNotAvailable;
    final result = await service().checkForUpdates();
    expect(result.updateAvailable, isFalse);
    expect(play.checks, 1);
    expect(logs, contains(contains('result=play_no_update')));
  });

  test('API unavailable falls back only for a newer manifest', () async {
    play.error = PlatformException(code: 'ERROR_API_NOT_AVAILABLE');
    final result = await service().checkForUpdates();
    expect(result.updateAvailable, isTrue);
    expect(result.playAction, isNull);
    expect(result.error, isNull);
    expect(play.checks, 1);
  });

  test('API unavailable and current manifest has no banner', () async {
    play.error = MissingPluginException();
    manifest = UpdateManifestAdapter(newer: false);
    final result = await service().checkForUpdates();
    expect(result.updateAvailable, isFalse);
  });

  test('sideload keeps fallback without calling Play', () async {
    package(installer: null);
    final result = await service().checkForUpdates();
    expect(result.updateAvailable, isTrue);
    expect(result.playAction, isNull);
    expect(play.checks, 0);
  });

  test('downloaded Play update offers restart', () async {
    play.status = FakeInstallStatus.downloaded;
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.restart);
  });

  test('automatic checks query Play at most hourly', () async {
    final updater = service();
    await updater.checkForUpdates();
    await updater.checkForUpdates();
    expect(play.checks, 1);
    expect(manifest.requests, 1);
  });
  testWidgets('Play timeout is unknown and keeps the newer manifest fallback', (
    tester,
  ) async {
    play.pendingCheck = Completer<StoreUpdate>().future;
    final pending = service().checkForUpdates();
    await tester.pump();
    await tester.pump(const Duration(seconds: 7));
    final result = await pending;
    expect(result.updateAvailable, isTrue);
    expect(result.playAction, isNull);
    expect(logs, contains(contains('timedOut=true')));
    expect(logs, isNot(contains(contains('event=ui.update_check.failed'))));
  });

  test('Play flow not allowed keeps the store fallback', () async {
    play.flexibleAllowed = false;
    final result = await service().checkForUpdates();
    expect(result.updateAvailable, isTrue);
    expect(result.playAction, isNull);
  });

  test('resumes an interrupted immediate update', () async {
    play.availability =
        FakeUpdateAvailability.developerTriggeredUpdateInProgress;
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.immediate);
  });

  test('forced update is not hidden by a skipped version', () async {
    SharedPreferences.setMockInitialValues({'skipped_update_version': '1.1.0'});
    manifest = UpdateManifestAdapter(minimum: '1.0.1');
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.immediate);
  });

  test('two concurrent checks share one native query', () async {
    final updater = service();
    await Future.wait([updater.checkForUpdates(), updater.checkForUpdates()]);
    expect(play.checks, 1);
    expect(manifest.requests, 1);
  });

  testWidgets('same_check_starts_play_while_manifest_is_unresolved', (
    tester,
  ) async {
    final response = Completer<ResponseBody>();
    manifest.pendingResponse = response.future;
    final check = service().checkForUpdates();
    await tester.pump(Duration.zero);
    expect(manifest.requests, 1);
    expect(response.isCompleted, isFalse);
    final queriesBeforeManifestSettled = play.checks;
    response.complete(
      ResponseBody.fromString(
        '{"version":"1.1.0","build_number":2,'
        '"download_url":"https://unboundchat.net/download"}',
        200,
      ),
    );
    await tester.pump(Duration.zero);
    expect((await check).playAction, PlayUpdateAction.flexible);
    expect(queriesBeforeManifestSettled, 1);
  });

  testWidgets('a stalled manifest preserves affirmative Play evidence', (
    tester,
  ) async {
    manifest.pendingResponse = Completer<ResponseBody>().future;
    UpdateCheckResult? result;
    unawaited(
      service().checkForUpdates().then<void>((value) {
        result = value;
      }),
    );
    await tester.pump();
    await tester.pump(const Duration(seconds: 24));
    expect(result?.playAction, PlayUpdateAction.flexible);
    expect(result!.latestBuildCode, 2);
    expect(result!.updateInfo?.releaseNotes, isNull);
    expect(logs, contains(contains('timedOut=true')));
  });

  testWidgets('an expired manifest cannot query Play after a successor', (
    tester,
  ) async {
    play.availability = FakeUpdateAvailability.unknown;
    final oldManifest = Completer<ResponseBody>();
    manifest.pendingResponse = oldManifest.future;
    final container = ProviderContainer.test(
      overrides: [appUpdateServiceProvider.overrideWithValue(service())],
    );
    final results = <UpdateCheckResult>[];
    container.listen(
      updateNotifierProvider.select((state) => state.lastResult),
      (_, result) {
        if (result != null) results.add(result);
      },
    );
    final notifier = container.read(updateNotifierProvider.notifier);
    final expired = notifier.checkForUpdates(force: true);
    await tester.pump(Duration.zero);
    expect(manifest.requests, 1);
    expect(play.checks, 1);

    await tester.pump(const Duration(seconds: 25));
    await expired;
    final timeout = container.read(updateNotifierProvider).lastResult!;
    expect(timeout.error, AppErrorCode.updateManifestFailureUnclassified);

    manifest.pendingResponse = null;
    play.availability = FakeUpdateAvailability.updateAvailable;
    play.versionCode = 3;
    final successor = notifier.checkForUpdates(force: true);
    await tester.pump(Duration.zero);
    await successor;
    final offer = container.read(updateNotifierProvider).lastResult!;
    expect(manifest.requests, 2);
    expect(play.checks, 2);
    expect(offer.latestBuildCode, 3);
    expect(offer.playAction, PlayUpdateAction.flexible);

    oldManifest.complete(
      ResponseBody.fromString(
        '{"version":"1.1.0","build_number":2,'
        '"download_url":"https://unboundchat.net/download"}',
        200,
      ),
    );
    await tester.pump(Duration.zero);
    expect(results, [same(timeout), same(offer)]);
    expect(container.read(updateNotifierProvider).lastResult, same(offer));
    expect(
      logs.where((line) => line.contains('event=ui.update_check.observed')),
      [contains('result=available')],
      reason: 'Releasing the old manifest must not report a second offer',
    );
    expect(
      play.checks,
      2,
      reason: 'A late manifest must not start another Play read',
    );
    expect(logs.where((line) => line.contains('timedOut=true')), [
      allOf(contains('operation=manifest_check'), contains('timedOut=true')),
    ]);
  });

  test('priority three still offers flexible', () async {
    play.priority = 3;
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.flexible);
  });

  test(
    'Play can offer a rolled-out build before the manifest catches up',
    () async {
      manifest = UpdateManifestAdapter(newer: false);
      final result = await service().checkForUpdates();
      expect(result.updateAvailable, isTrue);
      expect(result.playAction, PlayUpdateAction.flexible);
    },
  );
  test('a skipped Play build stays skipped', () async {
    SharedPreferences.setMockInitialValues({
      'skipped_update_version': 'play_2',
    });
    final result = await service().checkForUpdates();
    expect(result.updateAvailable, isFalse);
  });

  test('skipping one Play build does not hide the next Play build', () async {
    SharedPreferences.setMockInitialValues({
      'skipped_update_version': 'play_2',
    });
    play.versionCode = 3;
    final result = await service().checkForUpdates();
    expect(result.playAction, PlayUpdateAction.flexible);
    expect(result.skipIdentity, 'play_3');
  });
}
