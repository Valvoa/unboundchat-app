// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/main.dart' as startup;
import 'package:unboundchat/shared/widgets/first_frame.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/local_data/startup_wait_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_supabase_auth_storage.dart';
import 'package:unboundchat/shared/widgets/open_rail/wait_indicator.dart';

void main() {
  setUp(
    () => PackageInfo.setMockInitialValues(
      appName: 'UnboundChat',
      packageName: 'test.unboundchat',
      version: '1.5.198',
      buildNumber: '583',
      buildSignature: '',
    ),
  );
  setUp(() => SharedPreferences.setMockInitialValues({'app_locale': 'en'}));

  testWidgets('first frame precedes five second store and auth recovery', (
    tester,
  ) async {
    final owner = StartupWaitController();
    var dependenciesStarted = false;
    var dataReady = false;
    final directory = (await tester.runAsync(
      () => Directory('build').createTemp('startup-lock-'),
    ))!;
    addTearDown(() async => directory.delete(recursive: true));
    final store = _SlowStartupFile('${directory.path}/log.txt');
    final logger = AppLogger.forTesting(logFile: store, initialized: false);
    late Future<void> storageStart;
    final launchedAt = tester.binding.clock.now();
    final boot =
        paintFirstFrame(
          startup.startupLoadingSurface(null, startup: owner),
        ).then((_) async {
          dependenciesStarted = true;
          await owner.wait(
            'logger',
            () => storageStart = tester.runAsync(logger.start),
          );
          await owner.wait(
            'auth_restore',
            () => Future<void>.delayed(const Duration(seconds: 5)),
          );
          await owner.wait(
            'local_data',
            () => Future<void>.delayed(const Duration(seconds: 5)),
          );
          dataReady = true;
        });
    // Drain microtasks without granting a frame. Plugin work must not start.
    await tester.idle();
    expect(dependenciesStarted, isFalse);
    await tester.pump();
    expect(
      tester.binding.clock.now().difference(launchedAt),
      lessThan(const Duration(milliseconds: 500)),
    );
    expect(store.ready, isFalse);
    expect(find.byType(MaterialApp), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(dataReady, isFalse);
    await storageStart;
    await tester.pump();
    // Initialization now acquires a real cross-engine history lock. Join that
    // I/O before advancing the controlled five-second storage delay.
    await tester.runAsync(() => store.entered.future);
    await tester.pump(const Duration(seconds: 5));
    store.release.complete();
    expect(dataReady, isFalse);
    await tester.pump(const Duration(seconds: 4));
    expect(dataReady, isFalse);
    await tester.pump(const Duration(seconds: 1));
    await tester.runAsync(() async {
      await logger.init();
      await logger.waitForPendingWrites();
    });
    expect(store.ready, isTrue);
    await boot;
    expect(dataReady, isTrue);
    await tester.pumpWidget(const SizedBox.shrink());
    owner.dispose();
  });

  for (final step in [
    'logger',
    'preferences',
    'auth_restore',
    'local_data',
    'auth_callbacks',
    'independent_services',
    'desktop_services',
    'app_lock',
    'sentry',
  ]) {
    testWidgets('a slow $step shows progress without a no-op retry', (
      tester,
    ) async {
      final process = ProviderContainer();
      final owner = StartupWaitController();
      final reply = Completer<void>();
      var calls = 0;
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final completion = owner.wait(step, () {
        calls++;
        return reply.future;
      });
      await tester.pumpWidget(
        startup.startupLoadingSurface(process, startup: owner),
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle(
        const Duration(milliseconds: 100),
        EnginePhase.sendSemanticsUpdate,
        const Duration(seconds: 1),
      );
      expect(find.text('Taking longer than usual…'), findsOneWidget);
      expect(find.text('Unknown error'), findsNothing);
      expect(owner.state, StartupWaitState.slow);
      expect(find.text('Try again'), findsNothing);
      expect(find.byType(PixelHopIndicator), findsOneWidget);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      expect(
        logs.any(
          (line) =>
              line.contains('ui.guarded_action.timed_out') &&
              line.contains('timedOut=true') &&
              line.contains('step=$step'),
        ),
        isTrue,
      );
      expect(calls, 1, reason: 'a live key write must keep its owner');
      reply.complete();
      await tester.pump();
      await completion;
      await tester.pumpWidget(const SizedBox.shrink());
      owner.dispose();
      process.dispose();
    });
  }

  void mockDeviceAuthentication(WidgetTester tester) {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.flutter.io/local_auth'),
      (call) async =>
          call.method == 'getAvailableBiometrics' ? <String>[] : false,
    );
  }

  testWidgets(
    'unavailable device lock storage keeps startup covered until Retry',
    (tester) async {
      mockDeviceAuthentication(tester);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      const privacy = MethodChannel('test/app_lock_snapshot_privacy');
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(privacy, (_) async => null);
      final read = Completer<void>();
      var unavailable = true;
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      messenger.setMockMethodCallHandler(channel, (_) async {
        await read.future;
        if (unavailable) throw PlatformException(code: 'unavailable');
        return null;
      });
      final process = ProviderContainer(
        overrides: [
          appLockServiceProvider.overrideWith(
            () => AppLockService(snapshotPrivacyChannel: privacy),
          ),
        ],
      );
      addTearDown(process.dispose);
      final owner = StartupWaitController();
      addTearDown(owner.dispose);
      var enteredHome = false;
      final completion = owner
          .wait('app_lock', () => waitForStartupAppLock(process))
          .then((_) => enteredHome = true);
      await tester.pumpWidget(
        startup.startupLoadingSurface(process, startup: owner),
      );
      const challenge = {'sceneId': 'startup', 'nonce': 'retry'};
      const codec = StandardMethodCodec();
      final response = Completer<Object?>();
      unawaited(
        messenger.handlePlatformMessage(
          privacy.name,
          codec.encodeMethodCall(const MethodCall('frameReady', challenge)),
          (reply) => response.complete(
            reply == null ? null : codec.decodeEnvelope(reply),
          ),
        ),
      );
      await tester.pump();
      expect(response.isCompleted, isFalse);
      expect(find.text('Try again'), findsNothing);
      read.complete();
      await tester.idle();
      expect(process.read(appLockServiceProvider).startupFailure, isNotNull);
      expect(response.isCompleted, isFalse);
      await tester.pump();
      expect(find.text('Try again'), findsOneWidget);
      expect(find.byType(ChatApp, skipOffstage: false), findsNothing);
      expect(enteredHome, isFalse);
      expect(process.read(isAppLockResolvedProvider), isFalse);
      expect(process.read(isAppLockedProvider), isTrue);
      expect(response.isCompleted, isTrue);
      expect(await response.future, challenge);
      unavailable = false;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      expect(enteredHome, isTrue);
      await completion;
      expect(process.read(isAppLockedProvider), isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets('an unresolved lock read is bounded without bypassing the lock', (
    tester,
  ) async {
    mockDeviceAuthentication(tester);
    final heldRead = Completer<void>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (_) async {
        await heldRead.future;
        return null;
      },
    );
    final process = ProviderContainer();
    final owner = StartupWaitController();
    var enteredHome = false;
    final completion = owner
        .wait('app_lock', () => waitForStartupAppLock(process))
        .then((_) => enteredHome = true);
    await tester.pumpWidget(
      startup.startupLoadingSurface(process, startup: owner),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsNothing);
    expect(enteredHome, isFalse);
    heldRead.complete();
    await tester.pump();
    expect(enteredHome, isTrue);
    await completion;
    await tester.pumpWidget(const SizedBox.shrink());
    owner.dispose();
    process.dispose();
  });

  testWidgets('early startup has a retry view before a container is loaded', (
    tester,
  ) async {
    final owner = StartupWaitController();
    final reply = Completer<void>();
    final completion = owner.wait('preferences', () => reply.future);
    await tester.pumpWidget(
      startup.startupLoadingSurface(null, startup: owner),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsNothing);
    reply.complete();
    await tester.pump();
    await completion;
    await tester.pumpWidget(const SizedBox.shrink());
    owner.dispose();
  });

  testWidgets('a settled failure retries once and can reach home', (
    tester,
  ) async {
    final owner = StartupWaitController();
    final process = ProviderContainer();
    var calls = 0;
    final completion = owner.wait('local_data', () async {
      if (++calls == 1) throw StateError('storage unavailable');
    });
    await tester.pumpWidget(
      startup.startupLoadingSurface(process, startup: owner),
    );
    await tester.pumpAndSettle();
    expect(find.text('Try again'), findsOneWidget);
    expect(find.text("UnboundChat couldn't start"), findsOneWidget);
    expect(find.text('Taking longer than usual…'), findsNothing);
    expect(find.byType(PixelHopIndicator), findsNothing);
    expect(owner.state, StartupWaitState.failed);
    owner.retry();
    owner.retry();
    await tester.pump();
    await completion;
    expect(calls, 2);
    await tester.pumpWidget(const MaterialApp(home: Text('home')));
    await tester.pumpAndSettle();
    expect(find.text('home'), findsOneWidget);
    owner.dispose();
    process.dispose();
  });

  testWidgets('a failed sign-in restore asks for a restart, not a retry', (
    tester,
  ) async {
    final owner = StartupWaitController();
    final process = ProviderContainer();
    var calls = 0;
    final completion = owner.wait('auth_restore', () async {
      calls++;
      throw SecureAuthBootstrapFailure(
        SecureAuthBootstrapFailureReason.lateObserver,
      );
    });
    // The step never settles in this process; retiring the owner ends it.
    Object? retired;
    unawaited(
      completion.then<void>((_) {}, onError: (Object error) => retired = error),
    );
    await tester.pumpWidget(
      startup.startupLoadingSurface(process, startup: owner),
    );
    await tester.pumpAndSettle();
    expect(owner.state, StartupWaitState.failed);
    expect(find.text('Close and reopen UnboundChat'), findsOneWidget);
    expect(find.text('Close UnboundChat'), findsOneWidget);
    expect(find.text('Try again'), findsNothing);
    expect(find.byKey(const ValueKey('startup_retry')), findsNothing);
    expect(calls, 1);
    await tester.pumpWidget(const SizedBox.shrink());
    owner.dispose();
    await tester.pump();
    expect(retired, isStateError);
    process.dispose();
  });

  testWidgets('a slow step reaches home when it finishes without Retry', (
    tester,
  ) async {
    final owner = StartupWaitController();
    final ready = ValueNotifier(false);
    final reply = Completer<void>();
    final process = ProviderContainer();
    var calls = 0;
    var retries = 0;
    final completion = owner
        .wait('local_data', () {
          calls++;
          return reply.future;
        }, onRetry: () => retries++)
        .then((_) => ready.value = true);
    await tester.pumpWidget(
      ValueListenableBuilder<bool>(
        valueListenable: ready,
        builder: (_, enteredHome, child) => enteredHome
            ? const MaterialApp(home: Text('home'))
            : startup.startupLoadingSurface(process, startup: owner),
      ),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Taking longer than usual…'), findsOneWidget);
    expect(find.text('Unknown error'), findsNothing);
    expect(find.text('home'), findsNothing);

    reply.complete();
    await tester.pumpAndSettle();
    await completion;
    expect(find.text('home'), findsOneWidget);
    expect(calls, 1);
    expect(retries, 0);
    expect(owner.state, StartupWaitState.waiting);
    await tester.pumpWidget(const SizedBox.shrink());
    owner.dispose();
    process.dispose();
    ready.dispose();
  });

  testWidgets('a slow step that fails shows the error until Retry', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    final owner = StartupWaitController();
    final reply = Completer<void>();
    var calls = 0;
    final completion = owner.wait('local_data', () {
      calls++;
      return calls == 1 ? reply.future : Future<void>.value();
    });
    await tester.pumpWidget(
      startup.startupLoadingSurface(null, startup: owner),
    );
    await tester.pump(const Duration(seconds: 6));
    await tester.pumpAndSettle();
    expect(find.text('Taking longer than usual…'), findsOneWidget);
    expect(
      tester.getSemantics(find.text('Taking longer than usual…')),
      matchesSemantics(label: 'Taking longer than usual…', isLiveRegion: true),
    );

    reply.completeError(StateError('storage unavailable'));
    await tester.pumpAndSettle();
    expect(find.text("UnboundChat couldn't start"), findsOneWidget);
    expect(find.text('Taking longer than usual…'), findsNothing);
    expect(find.byType(PixelHopIndicator), findsNothing);
    expect(owner.state, StartupWaitState.failed);
    expect(
      tester.getSemantics(
        find.text(
          'Something went wrong while opening your data. The diagnostic log shows what failed.',
        ),
      ),
      matchesSemantics(
        label:
            'Something went wrong while opening your data. The diagnostic log shows what failed.',
      ),
    );
    expect(calls, 1, reason: 'a late failure must wait for Retry');
    await tester.tap(find.text('Try again'));
    await tester.pump();
    await completion;
    expect(calls, 2);
    await tester.pumpWidget(const SizedBox.shrink());
    owner.dispose();
    semantics.dispose();
  });

  for (final dark in [false, true]) {
    testWidgets('Retry has focus and fits at large text, dark=$dark', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(320, 480);
      tester.view.devicePixelRatio = 1;
      tester.platformDispatcher.textScaleFactorTestValue = 2;
      addTearDown(tester.view.reset);
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      SharedPreferences.setMockInitialValues({
        'app_locale': 'en',
        'theme_mode': dark ? 2 : 1,
      });
      final owner = StartupWaitController();
      final reply = Completer<void>();
      var retries = 0;
      final completion = owner.wait(
        'local_data',
        () => reply.future,
        onRetry: () => retries++,
      );
      final process = ProviderContainer();
      await tester.pumpWidget(
        startup.startupLoadingSurface(process, startup: owner),
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.pumpAndSettle();
      final semantics = tester.ensureSemantics();
      expect(find.text('Try again'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(retries, 0);
      expect(tester.takeException(), isNull);
      reply.complete();
      await tester.pump();
      await completion;
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      owner.dispose();
      process.dispose();
    });
  }
}

/// The test releases storage after five widget-clock seconds, independently of
/// auth; synchronous gates also let runAsync join the real history-lock I/O.
class _SlowStartupFile implements File {
  _SlowStartupFile(this.path);
  final entered = Completer<void>.sync();
  final release = Completer<void>.sync();
  bool ready = false;
  @override
  final String path;
  @override
  Future<FileStat> stat() => File(path).stat();
  @override
  Future<bool> exists() async {
    if (!entered.isCompleted) entered.complete();
    await release.future;
    ready = true;
    return true;
  }

  @override
  Future<int> length() async => 0;
  @override
  Future<File> writeAsBytes(
    List<int> bytes, {
    FileMode mode = FileMode.write,
    bool flush = false,
  }) async => this;
  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
