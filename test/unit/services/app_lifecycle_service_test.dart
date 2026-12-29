// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/storage/owned_file_lock.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/app_lifecycle_service.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/hermes/hermes_media_vault.dart';
import 'package:unboundchat/services/logging/performance_monitor_service.dart';

class _MockSentryService extends Mock implements SentryService {}

class _MockPerformanceMonitorService extends Mock
    implements PerformanceMonitorService {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late AppLifecycleService service;

  setUp(() {
    service = AppLifecycleService(
      sentry: _MockSentryService(),
      performanceMonitor: _MockPerformanceMonitorService(),
    );
  });

  tearDown(() {
    service.dispose();
    // The fence is process-wide in production; never leak it between tests.
    OwnedFileLock.reattachEngine();
    HermesMediaVault.reattachEngine();
  });

  AppLifecycleService androidService() => AppLifecycleService(
    sentry: _MockSentryService(),
    performanceMonitor: _MockPerformanceMonitorService(),
    retainEngineOnActivityDetach: () => true,
  );

  test('a retained Android engine is not fenced by an activity detach', () {
    final android = androidService();
    android.didChangeAppLifecycleState(AppLifecycleState.detached);
    // A Save whose picker outlives the activity keeps its vault hold.
    expect(OwnedFileLock.isEngineDetached, isFalse);
    expect(android.isInBackground, isTrue);
  });

  test('an engine that dies with its host is fenced synchronously', () {
    service.didChangeAppLifecycleState(AppLifecycleState.detached);
    expect(OwnedFileLock.isEngineDetached, isTrue);
    service.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(OwnedFileLock.isEngineDetached, isFalse);
  });

  test('retirement fences first and agrees only on a later ask', () {
    final android = androidService();
    android.didChangeAppLifecycleState(AppLifecycleState.detached);
    expect(android.prepareEngineDestroy(), isFalse);
    expect(OwnedFileLock.isEngineDetached, isTrue);
    expect(android.prepareEngineDestroy(), isTrue);
    expect(OwnedFileLock.isEngineDetached, isTrue);
  });

  test('a host returning between the asks restarts the retirement fence', () {
    final android = androidService();
    expect(android.prepareEngineDestroy(), isFalse);
    android.didChangeAppLifecycleState(AppLifecycleState.resumed);
    expect(OwnedFileLock.isEngineDetached, isFalse);
    expect(android.prepareEngineDestroy(), isFalse);
    expect(android.prepareEngineDestroy(), isTrue);
  });

  test('retirement waits while an engine file owner is still busy', () async {
    if (Platform.isWindows) return;
    final root = await Directory.systemTemp.createTemp('p157-retire-lock-');
    addTearDown(() => root.delete(recursive: true));
    var busy = true;
    final lock = (await OwnedFileLock.tryAcquire(
      File('${root.path}/held.lock'),
      canCloseOnDetach: () => !busy,
    ))!;
    addTearDown(lock.close);
    final android = androidService();
    android.didChangeAppLifecycleState(AppLifecycleState.detached);
    expect(android.prepareEngineDestroy(), isFalse);
    // Fenced but still held: an isolate dying now would strand the flock.
    expect(android.prepareEngineDestroy(), isFalse);
    expect(lock.isClosed, isFalse);
    busy = false;
    expect(android.prepareEngineDestroy(), isTrue);
    expect(lock.isClosed, isTrue);
  });

  test('new engine work after the fence reopens file owners', () {
    final android = androidService();
    expect(android.prepareEngineDestroy(), isFalse);
    android.cancelEngineRetirement();
    expect(OwnedFileLock.isEngineDetached, isFalse);
    // The next retirement attempt must fence again from scratch.
    expect(android.prepareEngineDestroy(), isFalse);
  });

  test(
    'retirement cancels the charging receiver; a kept engine listens again',
    () async {
      const events = EventChannel('dev.fluttercommunity.plus/charging');
      const methods = MethodChannel('dev.fluttercommunity.plus/battery');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var listens = 0;
      var cancels = 0;
      messenger.setMockStreamHandler(
        events,
        MockStreamHandler.inline(
          onListen: (_, sink) => listens++,
          onCancel: (_) => cancels++,
        ),
      );
      messenger.setMockMethodCallHandler(
        methods,
        (call) async => switch (call.method) {
          'getBatteryLevel' => 80,
          'getBatteryState' => 'charging',
          _ => false,
        },
      );
      addTearDown(() {
        messenger.setMockStreamHandler(events, null);
        messenger.setMockMethodCallHandler(methods, null);
      });
      final battery = BatteryService();
      addTearDown(battery.dispose);
      await battery.initialize();
      expect(listens, 1);

      final android = androidService();
      android.prepareEngineDestroy();
      await pumpEventQueue();
      expect(cancels, 1);

      android.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await pumpEventQueue();
      expect(listens, 2);
      expect(cancels, 1);
    },
  );

  testWidgets('resumed to inactive to hidden to paused fires pause once', (
    tester,
  ) async {
    var pauseCount = 0;
    service.setOnPauseCallback(() async {
      pauseCount++;
    });

    service.didChangeAppLifecycleState(AppLifecycleState.inactive);
    service.didChangeAppLifecycleState(AppLifecycleState.hidden);
    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 101));

    expect(pauseCount, 1);
  });

  for (final platform in [
    TargetPlatform.linux,
    TargetPlatform.macOS,
    TargetPlatform.windows,
  ]) {
    testWidgets(
      '$platform background entry fires pause once until resumed',
      (tester) async {
        var pauseCount = 0;
        service.setOnPauseCallback(() async => pauseCount++);

        service.didChangeAppLifecycleState(AppLifecycleState.inactive);
        await tester.pump(const Duration(milliseconds: 101));
        expect(pauseCount, 1);

        service.didChangeAppLifecycleState(AppLifecycleState.hidden);
        await tester.pump(const Duration(milliseconds: 101));
        service.didChangeAppLifecycleState(AppLifecycleState.inactive);
        await tester.pump(const Duration(milliseconds: 101));
        expect(pauseCount, 1);

        service.didChangeAppLifecycleState(AppLifecycleState.resumed);
        service.didChangeAppLifecycleState(AppLifecycleState.hidden);
        await tester.pump(const Duration(milliseconds: 101));
        expect(pauseCount, 2);
      },
      variant: TargetPlatformVariant({platform}),
    );

    testWidgets(
      '$platform transient inactivity does not fire pause',
      (tester) async {
        var pauseCount = 0;
        service.setOnPauseCallback(() async => pauseCount++);

        service.didChangeAppLifecycleState(AppLifecycleState.inactive);
        await tester.pump(const Duration(milliseconds: 50));
        service.didChangeAppLifecycleState(AppLifecycleState.resumed);
        await tester.pump(const Duration(milliseconds: 101));
        expect(pauseCount, 0);
      },
      variant: TargetPlatformVariant({platform}),
    );
  }

  testWidgets(
    'mobile inactivity waits for paused before invoking callback',
    (tester) async {
      var pauseCount = 0;
      service.setOnPauseCallback(() async => pauseCount++);

      service.didChangeAppLifecycleState(AppLifecycleState.inactive);
      await tester.pump(const Duration(milliseconds: 101));
      service.didChangeAppLifecycleState(AppLifecycleState.hidden);
      await tester.pump(const Duration(milliseconds: 101));
      expect(pauseCount, 0);

      service.didChangeAppLifecycleState(AppLifecycleState.paused);
      await tester.pump(const Duration(milliseconds: 101));
      expect(pauseCount, 1);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.iOS,
    }),
  );

  testWidgets('paused to hidden to inactive to resumed fires resume once', (
    tester,
  ) async {
    var resumeCount = 0;
    service.setOnResumeCallback(() async {
      resumeCount++;
    });

    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    service.didChangeAppLifecycleState(AppLifecycleState.hidden);
    service.didChangeAppLifecycleState(AppLifecycleState.inactive);
    service.didChangeAppLifecycleState(AppLifecycleState.resumed);
    await tester.pump(const Duration(milliseconds: 101));

    expect(resumeCount, 1);
  });

  testWidgets('paused to hidden to paused bounce fires pause once', (
    tester,
  ) async {
    var pauseCount = 0;
    service.setOnPauseCallback(() async {
      pauseCount++;
    });

    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    service.didChangeAppLifecycleState(AppLifecycleState.hidden);
    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 101));

    expect(pauseCount, 1);
  });

  testWidgets('clearOnPauseCallback uses matched callback identity', (
    tester,
  ) async {
    var pauseCount = 0;
    Future<void> registered() async {
      pauseCount++;
    }

    Future<void> different() async {}

    service.setOnPauseCallback(registered);
    service.clearOnPauseCallback(registered);
    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 101));
    expect(pauseCount, 0);

    service.didChangeAppLifecycleState(AppLifecycleState.hidden);
    service.setOnPauseCallback(registered);
    service.clearOnPauseCallback(different);
    service.didChangeAppLifecycleState(AppLifecycleState.paused);
    await tester.pump(const Duration(milliseconds: 101));

    expect(pauseCount, 1);
  });
}
