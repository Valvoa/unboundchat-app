// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart';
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

const _expiredStamp = 1;
const _stampKey = 'flutter.last_update_check';
const _stampFailureDetail = 'synthetic preference failure canary';
const _preferencesChannel = MethodChannel(
  'plugins.flutter.io/shared_preferences',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _StampStore store;
  late List<String> logs;

  AppUpdateService service(
    UpdateManifestAdapter manifest, {
    PlayUpdatePort? play,
  }) => AppUpdateService(
    dio: Dio()..httpClientAdapter = manifest,
    playUpdates: play,
    isAndroid: () => true,
    isWindows: () => false,
    isDirectAndroid: () => false,
  );

  setUp(() {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    SharedPreferences.resetStatic();
    store = _StampStore();
    messenger.setMockMethodCallHandler(_preferencesChannel, store.handleCall);
    addTearDown(() {
      messenger.setMockMethodCallHandler(_preferencesChannel, null);
      SharedPreferences.resetStatic();
    });
    // PackageInfo has no public reset. This mock is scoped to the test-file isolate.
    PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'com.marko.unboundchat',
      version: '1.0.0',
      buildNumber: '1',
      buildSignature: '',
      installerStore: 'com.android.vending',
    );
  });

  void captureLogs() {
    logs = [];
    AppLogger.instance
      ..updateSettings(
        const LogSettings(debugEnabled: true, analyticsEnabled: true),
      )
      ..installSessionSink(logs.add);
    addTearDown(() {
      AppLogger.instance
        ..clearSessionSink()
        ..updateSettings(const LogSettings());
    });
  }

  for (final throwsOnWrite in [true, false]) {
    final name = throwsOnWrite
        ? 'known_play_offer_survives_a_failed_stamp_write'
        : 'a_false_stamp_write_preserves_the_offer_and_does_not_throttle';
    testWidgets(name, (tester) async {
      captureLogs();
      final write = Completer<bool>();
      store.pendingWrite = write.future;
      final play = FakePlayUpdates();
      final manifest = UpdateManifestAdapter();
      final updater = service(manifest, play: play);

      final check = updater.checkForUpdates();
      await tester.pump(Duration.zero);
      expect(store.writes, 1);
      if (throwsOnWrite) {
        write.completeError(StateError(_stampFailureDetail));
      } else {
        write.complete(false);
      }
      await tester.pump(Duration.zero);
      final offer = await check;
      expect(offer.error, isNull);
      expect(offer.updateAvailable, isTrue);
      expect(offer.playAction, PlayUpdateAction.flexible);
      expect(offer.latestBuildCode, 2);
      expect(play.checks, 1);
      expect(manifest.requests, 1);
      expect(await store.stamp(), _expiredStamp);

      store.pendingWrite = null;
      play.versionCode = 3;
      final retry = updater.checkForUpdates();
      await tester.pump(Duration.zero);
      expect(
        play.checks,
        2,
        reason: 'A failed stamp must not throttle recheck',
      );
      expect(manifest.requests, 2);
      expect((await retry).latestBuildCode, 3);
      expect(store.writes, 2);
      expect(await store.stamp(), greaterThan(_expiredStamp));
      expect(
        logs.where(
          (line) => line.contains('event=settings.update_check.degraded'),
        ),
        [contains('operation=automatic_play_stamp')],
      );
      expect(logs.join('\n'), isNot(contains(_stampFailureDetail)));

      final throttled = updater.checkForUpdates();
      await tester.pump(Duration.zero);
      expect((await throttled).updateAvailable, isFalse);
      expect(play.checks, 2);
      expect(manifest.requests, 2);
      expect(store.writes, 2);
    });
  }

  testWidgets('unavailable_play_check_never_advances_the_hour_stamp', (
    tester,
  ) async {
    final messenger =
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    const channel = MethodChannel('com.marko.unboundchat/play_update');
    debugDefaultTargetPlatformOverride = TargetPlatform.android;
    try {
      final manifest = UpdateManifestAdapter(newer: false);
      final metadata = Completer<ResponseBody>();
      final unavailable = Completer<void>();
      final calls = <String>[];
      manifest.pendingResponse = metadata.future;
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        if (calls.length == 1) {
          await unavailable.future;
          throw PlatformException(code: 'unavailable');
        }
        return {
          'available': false,
          'availabilityKnown': true,
          'flexibleAllowed': false,
          'immediateAllowed': false,
          'downloaded': false,
          'inProgress': false,
          'priority': 0,
        };
      });

      final updater = service(manifest);
      final check = updater.checkForUpdates();
      await tester.pump(Duration.zero);
      expect(calls, ['check']);
      expect(manifest.requests, 1);
      expect(await store.stamp(), _expiredStamp);
      expect(store.writes, 0);

      unavailable.complete();
      metadata.complete(
        ResponseBody.fromString(
          '{"version":"1.0.0","build_number":1,'
          '"download_url":"https://unboundchat.net/download"}',
          200,
        ),
      );
      await tester.pump(Duration.zero);
      final result = await check;
      expect(result.updateAvailable, isFalse);
      expect(result.error, isNull);
      expect(await store.stamp(), _expiredStamp);
      expect(store.writes, 0);
      expect(calls, ['check']);
      expect(manifest.requests, 1);

      manifest.pendingResponse = null;
      final known = updater.checkForUpdates();
      await tester.pump(Duration.zero);
      expect((await known).updateAvailable, isFalse);
      expect(calls, ['check', 'check']);
      expect(manifest.requests, 2);
      expect(store.writes, 1);
      expect(await store.stamp(), greaterThan(_expiredStamp));
    } finally {
      messenger.setMockMethodCallHandler(channel, null);
      debugDefaultTargetPlatformOverride = null;
    }
  });
  for (final (name, newer, failWrite) in [
    ('current manifest', false, false),
    ('newer manifest', true, false),
    ('failed stamp', true, true),
  ]) {
    testWidgets('forced check writes before reading with $name', (
      tester,
    ) async {
      final stamp = Completer<bool>();
      store.pendingWrite = stamp.future;
      final play = FakePlayUpdates()
        ..error = PlatformException(code: 'ERROR_API_NOT_AVAILABLE');
      final manifest = UpdateManifestAdapter(newer: newer);
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('skipped_update_version', '1.1.0');
      final pending = service(
        manifest,
        play: play,
      ).checkForUpdates(force: true);

      await tester.pump(Duration.zero);
      expect(store.writes, 1);
      expect(await store.stamp(), _expiredStamp);
      expect(play.checks, 0);
      expect(manifest.requests, 0);

      if (failWrite) {
        stamp.completeError(StateError('fixture stamp failure'));
      } else {
        stamp.complete(true);
      }
      await tester.pump(Duration.zero);
      final result = await pending;
      expect(result.updateAvailable, newer && !failWrite);
      expect(result.playAction, isNull);
      expect(result.error, failWrite ? isNotNull : isNull);
      expect(play.checks, failWrite ? 0 : 1);
      expect(manifest.requests, failWrite ? 0 : 1);
    });
  }

  testWidgets('a held stamp reaches the outer bound without an offer', (
    tester,
  ) async {
    final stamp = Completer<bool>();
    store.pendingWrite = stamp.future;
    final play = FakePlayUpdates();
    final manifest = UpdateManifestAdapter();
    final updater = service(manifest, play: play);
    final container = ProviderContainer.test(
      overrides: [appUpdateServiceProvider.overrideWithValue(updater)],
    );
    final published = <UpdateCheckResult>[];
    container.listen(
      updateNotifierProvider.select((state) => state.lastResult),
      (_, result) {
        if (result != null) published.add(result);
      },
    );
    final notifier = container.read(updateNotifierProvider.notifier);

    final check = notifier.checkForUpdates();
    await tester.pump(Duration.zero);
    expect(store.writes, 1);
    await tester.pump(const Duration(seconds: 24));
    expect(published, isEmpty);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);

    await tester.pump(const Duration(seconds: 1));
    expect(published, hasLength(1));
    final timeout = published.single;
    expect(
      timeout.error,
      AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
    );
    expect(timeout.updateAvailable, isFalse);
    expect(timeout.playAction, isNull);
    expect(container.read(updateNotifierProvider).isChecking, isFalse);
    await check;

    // Let a successor finish while the first store call is still outstanding.
    final previousChecks = play.checks;
    store.pendingWrite = null;
    play.versionCode = 3;
    final successor = notifier.checkForUpdates(force: true);
    await tester.pump(Duration.zero);
    expect(play.checks, previousChecks + 1);
    expect(published, hasLength(2));
    final offer = published.last;
    expect(offer.playAction, PlayUpdateAction.flexible);
    expect(offer.latestBuildCode, 3);
    await successor;

    stamp.complete(true);
    await tester.pump(Duration.zero);
    expect(published, [same(timeout), same(offer)]);
    expect(play.checks, previousChecks + 1);
  });

  testWidgets('a non-forced check discards a Play reply after outer expiry', (
    tester,
  ) async {
    captureLogs();
    final preferencesRead = Completer<void>();
    store.pendingRead = preferencesRead.future;
    final latePlay = Completer<StoreUpdate>();
    final play = FakePlayUpdates()..pendingCheck = latePlay.future;
    final manifest = UpdateManifestAdapter();
    final updater = service(manifest, play: play);
    final container = ProviderContainer.test(
      overrides: [appUpdateServiceProvider.overrideWithValue(updater)],
    );
    final published = <UpdateCheckResult>[];
    container.listen(
      updateNotifierProvider.select((state) => state.lastResult),
      (_, result) {
        if (result != null) published.add(result);
      },
    );
    final notifier = container.read(updateNotifierProvider.notifier);

    final check = notifier.checkForUpdates();
    await tester.pump(Duration.zero);
    // Delay admission until the Play deadline falls after the outer deadline.
    await tester.pump(const Duration(seconds: 21));
    expect(play.checks, 0);
    expect(manifest.requests, 0);
    preferencesRead.complete();
    await tester.pump(Duration.zero);
    expect(play.checks, 1);
    expect(manifest.requests, 1);
    expect(store.writes, 0);

    await tester.pump(const Duration(seconds: 3));
    expect(published, isEmpty);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);
    await tester.pump(const Duration(seconds: 1));
    expect(published, hasLength(1));
    await check;
    final timeout = published.single;
    expect(
      timeout.error,
      AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
    );
    expect(timeout.updateAvailable, isFalse);
    expect(timeout.playAction, isNull);
    expect(container.read(updateNotifierProvider).isChecking, isFalse);
    expect(logs.where((line) => line.contains('timedOut=true')), [
      contains('operation=bounded_update_check'),
    ]);
    expect(store.writes, 0);

    final nextPlay = Completer<StoreUpdate>();
    play.pendingCheck = nextPlay.future;
    final successor = notifier.checkForUpdates();
    await tester.pump(Duration.zero);
    expect(play.checks, 2);
    expect(manifest.requests, 2);

    latePlay.complete(
      const StoreUpdate(
        available: true,
        flexibleAllowed: true,
        immediateAllowed: false,
        downloaded: false,
        inProgress: false,
        priority: 0,
        versionCode: 2,
      ),
    );
    await tester.pump(Duration.zero);
    expect(published, [same(timeout)]);
    expect(store.writes, 0);
    expect(await store.stamp(), _expiredStamp);
    expect(container.read(updateNotifierProvider).isChecking, isTrue);

    nextPlay.complete(
      const StoreUpdate(
        available: true,
        flexibleAllowed: true,
        immediateAllowed: false,
        downloaded: false,
        inProgress: false,
        priority: 0,
        versionCode: 3,
      ),
    );
    await tester.pump(Duration.zero);
    expect(published, hasLength(2));
    await successor;
    expect(published.last.latestBuildCode, 3);
    expect(published.last.playAction, PlayUpdateAction.flexible);
    expect(store.writes, 1);
  });

  testWidgets('a successor joins the check while the stamp is held', (
    tester,
  ) async {
    final stamp = Completer<bool>();
    store.pendingWrite = stamp.future;
    final play = FakePlayUpdates();
    final manifest = UpdateManifestAdapter();
    final updater = service(manifest, play: play);
    final first = updater.checkForUpdates();

    await tester.pump(Duration.zero);
    expect(store.writes, 1);
    final playChecks = play.checks;
    final manifestRequests = manifest.requests;
    final successor = updater.checkForUpdates();
    await tester.pump(Duration.zero);

    expect(successor, same(first));
    expect(store.writes, 1);
    expect(play.checks, playChecks);
    expect(manifest.requests, manifestRequests);

    stamp.complete(true);
    await tester.pump(Duration.zero);
    final result = await first;
    expect(result.playAction, PlayUpdateAction.flexible);
    expect(await successor, same(result));
    expect(play.checks, 1);
    expect(manifest.requests, 1);
  });

  for (final throwsOnWrite in [false, true]) {
    final failure = throwsOnWrite ? 'throws' : 'returns false';
    testWidgets(
      'an automatic successor finds an offer before a stamp $failure',
      (tester) async {
        captureLogs();
        final stamp = Completer<bool>();
        store.pendingWrite = stamp.future;
        final play = FakePlayUpdates();
        final manifest = UpdateManifestAdapter();
        final updater = service(manifest, play: play);
        final container = ProviderContainer.test(
          overrides: [appUpdateServiceProvider.overrideWithValue(updater)],
        );
        final published = <UpdateCheckResult>[];
        container.listen(
          updateNotifierProvider.select((state) => state.lastResult),
          (_, result) {
            if (result != null) published.add(result);
          },
        );
        final notifier = container.read(updateNotifierProvider.notifier);

        final first = notifier.checkForUpdates();
        await tester.pump(Duration.zero);
        expect(store.writes, 1);
        await tester.pump(const Duration(seconds: 25));
        await first;
        final timeout = published.single;
        expect(
          timeout.error,
          AppErrorCode.remoteOperationOutcomeUnknownUnclassified,
        );
        expect(timeout.updateAvailable, isFalse);
        expect(await store.stamp(), _expiredStamp);

        store.pendingWrite = null;
        play.versionCode = 3;
        final successor = notifier.checkForUpdates();
        await tester.pump(Duration.zero);
        await successor;

        if (throwsOnWrite) {
          stamp.completeError(StateError(_stampFailureDetail));
        } else {
          stamp.complete(false);
        }
        await tester.pump(Duration.zero);
        expect(published.map((result) => result.latestBuildCode), [null, 3]);
        expect(published.first, same(timeout));
        expect(published.last.playAction, PlayUpdateAction.flexible);
        expect(published.last.error, isNull);
        expect(play.checks, 2);
        expect(manifest.requests, 2);
        expect(store.writes, 2);
        expect(await store.stamp(), store.attemptedStamps.last);
        expect(logs.where((line) => line.contains('timedOut=true')), [
          contains('operation=bounded_update_check'),
        ]);
        expect(
          logs.join('\n'),
          isNot(contains('operation=automatic_play_stamp')),
        );
        expect(logs.join('\n'), isNot(contains(_stampFailureDetail)));
      },
    );
  }

  for (final work in [
    null,
    const StoreUpdateOperation(
      id: 'retained_download',
      immediate: false,
      phase: StoreUpdatePhase.downloaded,
      versionCode: 2,
    ),
  ]) {
    final evidence = work == null
        ? 'wholly unknown availability'
        : 'cached work with unknown status';
    testWidgets('$evidence leaves the stored stamp alone', (tester) async {
      final play = FakePlayUpdates()
        ..pendingCheck = Future.value(
          StoreUpdate(
            available: false,
            flexibleAllowed: false,
            immediateAllowed: false,
            downloaded: work != null,
            availabilityKnown: false,
            operationStatusKnown: false,
            operation: work,
          ),
        );
      final manifest = UpdateManifestAdapter(newer: false);
      final check = service(manifest, play: play).checkForUpdates();
      await tester.pump(Duration.zero);

      final result = await check;
      expect(result.error, isNull);
      expect(result.updateAvailable, work != null);
      expect(result.playAction, work == null ? null : PlayUpdateAction.restart);
      expect(play.checks, 1);
      expect(manifest.requests, 1);
      expect(await store.stamp(), _expiredStamp);
      expect(store.writes, 0);
    });
  }

  testWidgets('a Play timeout within the outer deadline does not stamp', (
    tester,
  ) async {
    captureLogs();
    final reply = Completer<StoreUpdate>();
    final play = FakePlayUpdates()..pendingCheck = reply.future;
    final manifest = UpdateManifestAdapter(newer: false);
    final check = service(manifest, play: play).checkForUpdates();
    await tester.pump(Duration.zero);
    expect(play.checks, 1);
    expect(manifest.requests, 1);
    await tester.pump(const Duration(seconds: 6));

    final result = await check;
    expect(result.updateAvailable, isFalse);
    expect(result.error, isNull);
    expect(await store.stamp(), _expiredStamp);
    expect(store.writes, 0);
    expect(logs.where((line) => line.contains('timedOut=true')), [
      contains('operation=play_check'),
    ]);
  });

  testWidgets('a manifest error with a known compatibility offer stamps once', (
    tester,
  ) async {
    final play = FakePlayUpdates()..versionCode = 3;
    final manifest = UpdateManifestAdapter()
      ..pendingResponse = Future.value(ResponseBody.fromString('', 503));
    final check = service(manifest, play: play).checkForUpdates();
    await tester.pump(Duration.zero);

    final result = await check;
    expect(result.error, isNull);
    expect(result.updateAvailable, isTrue);
    expect(result.playAction, PlayUpdateAction.flexible);
    expect(result.latestBuildCode, 3);
    expect(play.checks, 1);
    expect(manifest.requests, 1);
    expect(await store.stamp(), greaterThan(_expiredStamp));
    expect(await store.stamp(), store.attemptedStamps.single);
    expect(store.writes, 1);
  });

  testWidgets('a pending write retains the recent confirmed throttle', (
    tester,
  ) async {
    const available = StoreUpdate(
      available: true,
      flexibleAllowed: true,
      immediateAllowed: false,
      downloaded: false,
      versionCode: 2,
    );
    final reply = Completer<StoreUpdate>();
    final heldPlay = FakePlayUpdates()..pendingCheck = reply.future;
    final held = service(
      UpdateManifestAdapter(),
      play: heldPlay,
    ).checkForUpdates();
    await tester.pump(Duration.zero);
    expect(heldPlay.checks, 1);
    expect(store.writes, 0);

    final confirm = service(
      UpdateManifestAdapter(),
      play: FakePlayUpdates(),
    ).checkForUpdates();
    await tester.pump(Duration.zero);
    expect((await confirm).updateAvailable, isTrue);
    final confirmed = store.attemptedStamps.single;
    expect(await store.stamp(), confirmed);

    final heldWrite = Completer<bool>();
    store.pendingWrite = heldWrite.future;
    reply.complete(available);
    await tester.pump(Duration.zero);
    expect(store.writes, 2);
    expect(await store.stamp(), confirmed);

    final play = FakePlayUpdates();
    final manifest = UpdateManifestAdapter();
    final probe = service(manifest, play: play).checkForUpdates();
    await tester.pump(Duration.zero);
    expect((await probe).updateAvailable, isFalse);
    expect(play.checks, 0);
    expect(manifest.requests, 0);
    expect(store.writes, 2);
    expect(await store.stamp(), confirmed);

    heldWrite.complete(false);
    await tester.pump(Duration.zero);
    expect((await held).updateAvailable, isTrue);
  });
}

class _StampStore {
  final _values = <String, Object>{_stampKey: _expiredStamp};

  int writes = 0;
  final attemptedStamps = <int>[];
  Future<void>? pendingRead;
  Future<bool>? pendingWrite;

  Future<int?> stamp() async => _values[_stampKey] as int?;

  Future<Object?> handleCall(MethodCall call) async {
    switch (call.method) {
      case 'getAll':
        await pendingRead;
        return _values;
      case 'setString':
        _values[call.arguments['key'] as String] =
            call.arguments['value'] as String;
        return true;
      case 'setInt':
        final key = call.arguments['key'] as String;
        if (key != _stampKey) throw MissingPluginException(key);
        final value = call.arguments['value'] as int;
        attemptedStamps.add(value);
        final reply = pendingWrite;
        writes++;
        if (await reply == false) return false;
        _values[key] = value;
        return true;
      default:
        throw MissingPluginException(call.method);
    }
  }
}
