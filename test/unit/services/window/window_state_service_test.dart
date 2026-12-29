// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:screen_retriever/screen_retriever.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/accent_presets.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/navigation/navigator_keys.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/system_tray/system_tray_service.dart';
import 'package:unbound_platform/unbound_platform.dart';
import 'package:unboundchat/services/window/desktop_exit_guard.dart';
import 'package:unboundchat/services/window/window_state_service.dart';
import 'package:unboundchat/shared/widgets/lock_overlay.dart';
import 'package:unboundchat/shared/widgets/quit_while_working_dialog.dart';

import '../../../helpers/silent_error_log_capture.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  const windowChannel = MethodChannel('window_manager');
  const screenChannel = MethodChannel(
    'dev.leanflutter.plugins/screen_retriever',
  );
  const primary = Display(
    id: 'primary',
    size: Size(1920, 1080),
    visiblePosition: Offset(0, 24),
    visibleSize: Size(1920, 1016),
  );
  final calls = <MethodCall>[];
  late SilentErrorLogCapture logs;
  late Completer<void> focused;

  setUp(() {
    calls.clear();
    focused = Completer<void>();
    logs = SilentErrorLogCapture()..install();
    messenger.setMockMethodCallHandler(windowChannel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'isFullScreen':
        case 'isMaximized':
        case 'isMinimized':
          return false;
        case 'getBounds':
          return {'x': 0.0, 'y': 0.0, 'width': 1280.0, 'height': 720.0};
        case 'focus':
          if (!focused.isCompleted) focused.complete();
      }
      return null;
    });
    // window_manager also queries screens for its initial/fallback centering.
    messenger.setMockMethodCallHandler(screenChannel, (call) async {
      switch (call.method) {
        case 'getPrimaryDisplay':
          return primary.toJson();
        case 'getAllDisplays':
          return {
            'displays': [primary.toJson()],
          };
        case 'getCursorScreenPoint':
          return {'dx': 100.0, 'dy': 100.0};
      }
      throw StateError('Unexpected screen method: ${call.method}');
    });
  });

  tearDown(() {
    logs.clear();
    messenger.setMockMethodCallHandler(windowChannel, null);
    messenger.setMockMethodCallHandler(screenChannel, null);
  });

  group('desktop exit log drain', () {
    late AppLogger logger;
    late File file;
    late Completer<void> releaseWrites;
    late Future<void> queuedOperation;

    setUp(() async {
      SharedPreferences.setMockInitialValues({
        AnalyticsService.enabledPreferenceKey: true,
        'analytics_enabled_explicit': true,
      });
      final directory = await Directory.systemTemp.createTemp('exit-log-test-');
      addTearDown(() => directory.delete(recursive: true));
      file = File('${directory.path}/app_logs.txt')..createSync();
      logger = AppLogger.forTesting(logFile: file);
      AppLogger.instanceForTesting = logger;
      final entered = Completer<void>();
      releaseWrites = Completer<void>();
      queuedOperation = logger.runSerializedLogFileOperation((_) async {
        entered.complete();
        await releaseWrites.future;
      });
      addTearDown(() async {
        if (!releaseWrites.isCompleted) releaseWrites.complete();
        await queuedOperation;
        await logger.waitForPendingWrites();
        AppLogger.instanceForTesting = null;
      });
      await entered.future;
    });

    // On the old exit path the gate stays closed until after the disk check.
    // On the new path the deadline being armed lets the held write proceed.
    // A deadline of [expireAtOnce] length expires at once.
    Future<void> closeWithPendingWrites(
      Future<void> Function() close, {
      void Function()? onDeadline,
      void Function()? onDiagnosticsDeadline,
      Duration? expireAtOnce,
    }) => runZoned(
      close,
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, duration, callback) {
          if (duration == expireAtOnce) {
            return parent.createTimer(zone, Duration.zero, callback);
          }
          if (duration == const Duration(milliseconds: 500)) {
            if (onDeadline != null) {
              return parent.createTimer(zone, Duration.zero, () {
                onDeadline();
                callback();
              });
            }
            if (!releaseWrites.isCompleted) releaseWrites.complete();
            return parent.createTimer(
              zone,
              const Duration(minutes: 1),
              callback,
            );
          }
          if (duration == const Duration(seconds: 2) &&
              onDiagnosticsDeadline != null) {
            return parent.createTimer(zone, Duration.zero, () {
              onDiagnosticsDeadline();
              callback();
            });
          }
          return parent.createTimer(zone, duration, callback);
        },
      ),
    );

    const drainTimedOut = 'logging.exit_drain.timed_out';

    Future<List<Map<String, dynamic>>> captureRemoteTimeouts(
      List<String> order,
    ) async {
      final sent = <Map<String, dynamic>>[];
      final analytics = AnalyticsService(
        emitRemotely: true,
        rpc: (_, parameters) async {
          if (parameters['p_event'] == drainTimedOut) {
            order.add('remote timeout');
            sent.add(Map<String, dynamic>.from(parameters));
          }
          return 'recorded';
        },
      );
      await analytics.initialize();
      logger.installRemoteSink(analytics);
      addTearDown(logger.clearRemoteSink);
      return sent;
    }

    // A duration bucket and a queue size, both numeric; no free text.
    void expectTimeoutFields(Map<String, dynamic> call) {
      expect(call['p_level'], 'warning');
      final fields = Map<String, dynamic>.from(call['p_fields'] as Map);
      expect(fields['budgetMs'], '500');
      expect(fields['queuedBytes'], matches(RegExp(r'^[1-9]\d*$')));
      expect(fields['timedOut'], 'true');
    }

    for (final (path, minimizeToTray, expectedCode, event) in [
      (
        'fast path',
        false,
        0,
        'event=ui.window_close.observed result=fast_path_exit',
      ),
      (
        'normal exit',
        true,
        0,
        'event=ui.window_close.observed result=normal_exit',
      ),
      ('failed exit attempt', true, 1, 'event=ui.window_close.failed'),
    ]) {
      test('$path log is on disk at process exit', () async {
        String? logAtExit;
        int? exitCode;
        const desktopChannel = MethodChannel('com.marko.unboundchat/desktop');
        messenger.setMockMethodCallHandler(desktopChannel, (_) async => false);
        addTearDown(
          () => messenger.setMockMethodCallHandler(desktopChannel, null),
        );
        final tray = SystemTrayService();
        await tray.setMinimizeToTray(minimizeToTray);
        final listener = WindowStateListener(
          systemTrayService: tray,
          exitProcess: (code) {
            if (code == 0 && expectedCode == 1) {
              throw StateError('simulated exit failure');
            }
            exitCode = code;
            logAtExit = file.readAsStringSync();
          },
        );

        await closeWithPendingWrites(listener.onWindowClose);

        expect(exitCode, expectedCode);
        expect(logAtExit, contains(event));
      });
    }

    test('exit proceeds when the file queue misses its deadline', () async {
      int? exitCode;
      var deadlineExpired = false;
      final order = <String>[];
      final remote = await captureRemoteTimeouts(order);
      final local = <String>[];
      logger.installSessionSink(local.add);
      final listener = WindowStateListener(
        systemTrayService: SystemTrayService(),
        exitProcess: (code) {
          exitCode = code;
          order.add('exit');
        },
      );

      await closeWithPendingWrites(
        listener.onWindowClose,
        onDeadline: () => deadlineExpired = true,
      );

      expect(deadlineExpired, isTrue);
      expect(exitCode, 0);
      expect(releaseWrites.isCompleted, isFalse);
      expect(file.readAsStringSync(), isEmpty);
      expect(order, ['remote timeout', 'exit']);
      expectTimeoutFields(remote.single);
      expect(
        local.where((line) => line.contains('event=$drainTimedOut ')).single,
        allOf(
          contains('budgetMs=500'),
          matches(RegExp(r'queuedBytes=[1-9]\d* ')),
          contains('timedOut=true'),
        ),
      );
    });

    test(
      'tray quit event is on disk before native window destruction',
      () async {
        final order = <String>[];
        String? logAtDiagnosticsClose;
        String? logAtDestroy;
        final tray = SystemTrayService(
          diagnostics: _CloseDiagnostics(() {
            order.add('diagnostics');
            logAtDiagnosticsClose = file.readAsStringSync();
          }),
          exitProcess: (_) => order.add('exit'),
        );
        messenger.setMockMethodCallHandler(windowChannel, (call) async {
          if (call.method == 'destroy') {
            order.add('destroy');
            logAtDestroy = file.readAsStringSync();
          }
          if (call.method == 'isMinimized' || call.method == 'isMaximized') {
            return false;
          }
          if (call.method == 'getBounds') {
            return {'x': 0.0, 'y': 0.0, 'width': 1280.0, 'height': 720.0};
          }
          return null;
        });

        await closeWithPendingWrites(tray.quitApp);

        expect(order, ['diagnostics', 'destroy', 'exit']);
        expect(
          logAtDiagnosticsClose,
          contains('event=ui.system_tray_quit.started'),
        );
        expect(logAtDestroy, contains('event=ui.system_tray_quit.started'));
      },
    );
    test('tray exits while disk and diagnostics are still stalled', () async {
      final order = <String>[];
      final remote = await captureRemoteTimeouts(order);
      logger.installSessionSink((line) {
        if (line.contains('event=$drainTimedOut ')) order.add('local timeout');
      });
      final stalledClose = Completer<void>();
      final tray = SystemTrayService(
        diagnostics: _CloseDiagnostics(() {
          order.add('diagnostics');
          return stalledClose.future;
        }),
        exitProcess: (_) => order.add('exit'),
      );
      addTearDown(stalledClose.complete);

      await closeWithPendingWrites(
        tray.quitApp,
        onDeadline: () => order.add('disk deadline'),
        onDiagnosticsDeadline: () => order.add('diagnostics deadline'),
      );

      expect(order.first, 'disk deadline');
      // The timeout report is sent before diagnostics close, so its remote
      // send shares that bound; nothing waits for it on its own.
      expect(
        order,
        containsAllInOrder([
          'disk deadline',
          'local timeout',
          'diagnostics',
          'diagnostics deadline',
          'exit',
        ]),
      );
      expect(order.indexOf('remote timeout'), lessThan(order.indexOf('exit')));
      expectTimeoutFields(remote.first);
      expect(stalledClose.isCompleted, isFalse);
      expect(releaseWrites.isCompleted, isFalse);
    });

    test('native destroy failure is on disk at fallback exit', () async {
      String? logAtExit;
      final tray = SystemTrayService(
        exitProcess: (_) => logAtExit = file.readAsStringSync(),
      );
      messenger.setMockMethodCallHandler(windowChannel, (call) async {
        if (call.method == 'destroy') throw PlatformException(code: 'destroy');
        if (call.method == 'isMaximized') return false;
        if (call.method == 'getBounds') {
          return {'x': 0.0, 'y': 0.0, 'width': 1280.0, 'height': 720.0};
        }
        return null;
      });

      await closeWithPendingWrites(tray.quitApp);

      expect(
        logAtExit,
        contains('event=ui.system_tray_quit.degraded phase=window_destroy'),
      );
    });

    test('native destroy deadline is on disk at fallback exit', () async {
      String? logAtExit;
      final tray = SystemTrayService(
        exitProcess: (_) => logAtExit = file.readAsStringSync(),
      );
      messenger.setMockMethodCallHandler(windowChannel, (call) {
        if (call.method == 'destroy') return Completer<Object?>().future;
        if (call.method == 'isMaximized') return Future.value(false);
        if (call.method == 'getBounds') {
          return Future.value({
            'x': 0.0,
            'y': 0.0,
            'width': 1280.0,
            'height': 720.0,
          });
        }
        return Future.value();
      });

      // The 3 s destroy deadline expires at once; each exit drain waits for
      // the disk instead of its real 500 ms deadline.
      await closeWithPendingWrites(
        tray.quitApp,
        expireAtOnce: const Duration(seconds: 3),
      ).timeout(const Duration(seconds: 5));

      expect(
        logAtExit,
        allOf(
          contains('event=ui.guarded_action.timed_out '),
          contains('operation=desktop_exit phase=window_destroy '),
        ),
      );
    });
  });

  group('window close during a tray quit', () {
    testWidgets('X joins the owned-work deadline of a stalled tray quit', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      // The quit starts owned work, such as speech cleanup, that never
      // answers. X pressed at 4 s waits out the last second of that work's
      // 5 s deadline: it neither skips the work nor starts it a second time.
      var ownedWorkRuns = 0;
      final windowExitCodes = <int>[];
      final tray = SystemTrayService(
        beforeExit: () {
          ownedWorkRuns++;
          return Completer<void>().future;
        },
        exitProcess: (_) {},
      );
      final listener = WindowStateListener(
        systemTrayService: tray,
        exitProcess: windowExitCodes.add,
      );

      unawaited(tray.quitApp());
      await tester.pump(const Duration(seconds: 4));
      expect(tray.isQuitting, isTrue);

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(milliseconds: 900));

      expect(windowExitCodes, isEmpty);
      expect(ownedWorkRuns, 1);

      await tester.pump(const Duration(milliseconds: 200));

      expect(windowExitCodes, [0]);
    });

    testWidgets('X exits before a tray quit that is still stalled', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      // Three bounded quit steps never answer: the window-state save (1 s),
      // diagnostics close (2 s) and native destroy (3 s). The quit's own exit
      // comes at least 6 s after it starts, so at least 5.9 s after X is
      // pressed 100 ms later.
      messenger.setMockMethodCallHandler(windowChannel, (call) {
        if (call.method == 'getBounds' || call.method == 'destroy') {
          return Completer<Object?>().future;
        }
        return Future.value(call.method == 'isMaximized' ? false : null);
      });
      final exits = <String>[];
      final tray = SystemTrayService(
        diagnostics: _CloseDiagnostics(() => Completer<void>().future),
        exitProcess: (_) => exits.add('tray quit'),
      );
      final listener = WindowStateListener(
        systemTrayService: tray,
        exitProcess: (code) => exits.add('window close $code'),
      );

      unawaited(tray.quitApp());
      await tester.pump(const Duration(milliseconds: 100));
      expect(tray.isQuitting, isTrue);

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(milliseconds: 3500));

      expect(exits, ['window close 0']);

      await tester.pump(const Duration(seconds: 10));

      expect(exits, ['window close 0', 'tray quit']);
    });
  });

  group('exit while work is running', () {
    const trayChannel = MethodChannel('tray_manager');
    const desktopChannel = MethodChannel('com.marko.unboundchat/desktop');
    late List<String> events;
    late int asked;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      events = <String>[];
      asked = 0;
      messenger.setMockMethodCallHandler(trayChannel, (_) async => true);
      messenger.setMockMethodCallHandler(desktopChannel, (_) async => true);
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(trayChannel, null);
      messenger.setMockMethodCallHandler(desktopChannel, null);
    });

    AskToQuit answer(Future<QuitChoice> Function() choice) => (count) {
      asked++;
      events.add('asked $count');
      return choice();
    };

    WindowStateListener closeListener(
      DesktopExitGuard guard,
      AskToQuit askToQuit, {
      SystemTrayService? tray,
    }) => WindowStateListener(
      systemTrayService: tray ?? SystemTrayService(exitProcess: (_) {}),
      exitGuard: guard,
      askToQuit: askToQuit,
      exitProcess: (code) => events.add('exit $code'),
    );

    bool logged(String result) => logs.lines.any(
      (line) =>
          line.contains('event=${LogEvents.uiWindowCloseObserved.id} ') &&
          line.contains('result=$result'),
    );

    testWidgets('no running work exits once without asking', (tester) async {
      final listener = closeListener(
        _FakeExitGuard(0, events),
        answer(() async => QuitChoice.keepWorking),
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 5));

      expect(events, ['exit 0']);
      expect(asked, 0);
    });

    testWidgets('keep working leaves the app running and the work alone', (
      tester,
    ) async {
      final listener = closeListener(
        _FakeExitGuard(1, events),
        answer(() async => QuitChoice.keepWorking),
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 10));

      expect(events, ['asked 1']);
      expect(
        logs.lines,
        contains(
          allOf(contains('result=asked_running_work'), contains('count=1')),
        ),
      );
      expect(logged('kept_working'), isTrue);
    });

    testWidgets('stop and quit stops the work once, then exits', (
      tester,
    ) async {
      final listener = closeListener(
        _FakeExitGuard(2, events),
        answer(() async => QuitChoice.stopAndQuit),
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 5));

      expect(events, ['asked 2', 'stop', 'exit 0']);
      expect(logged('stopped_and_quit'), isTrue);
    });

    testWidgets('a stop that never settles still exits after 3 s', (
      tester,
    ) async {
      final listener = closeListener(
        _FakeExitGuard(1, events, stop: () => Completer<void>().future),
        answer(() async => QuitChoice.stopAndQuit),
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(milliseconds: 2900));
      expect(events, ['asked 1', 'stop']);

      await tester.pump(const Duration(seconds: 5));
      expect(events, ['asked 1', 'stop', 'exit 0']);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiActionTimedOut.id} '),
            contains('operation=desktop_exit phase=stop_work '),
          ),
        ),
      );
    });

    testWidgets('a second close while asking fronts the window, no exit', (
      tester,
    ) async {
      final choice = Completer<QuitChoice>();
      final listener = closeListener(
        _FakeExitGuard(1, events),
        answer(() => choice.future),
      );

      unawaited(listener.onWindowClose());
      await tester.pump();
      calls.clear();
      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 5));

      expect(asked, 1);
      expect(events, ['asked 1']);
      expect(calls.map((call) => call.method), containsAll(['show', 'focus']));

      choice.complete(QuitChoice.keepWorking);
      await tester.pump(const Duration(seconds: 5));
      expect(events, ['asked 1']);
    });

    testWidgets('hiding to the tray keeps the work without asking', (
      tester,
    ) async {
      final tray = SystemTrayService(exitProcess: (_) {});
      await tray.setMinimizeToTray(true);
      final listener = closeListener(
        _FakeExitGuard(1, events),
        answer(() async => QuitChoice.stopAndQuit),
        tray: tray,
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 10));

      expect(asked, 0);
      expect(events, isEmpty);
      expect(calls.map((call) => call.method), contains('hide'));
    });

    testWidgets('tray Quit with keep working does not start quitting', (
      tester,
    ) async {
      final tray = SystemTrayService(
        exitGuard: _FakeExitGuard(1, events),
        askToQuit: answer(() async => QuitChoice.keepWorking),
        exitProcess: (code) => events.add('exit $code'),
      );

      unawaited(tray.quitApp());
      await tester.pump(const Duration(seconds: 10));

      expect(events, ['asked 1']);
      expect(tray.isQuitting, isFalse);
      expect(calls.map((call) => call.method), containsAll(['show', 'focus']));
    });

    testWidgets('tray Quit with stop and quit stops, then quits once', (
      tester,
    ) async {
      final tray = SystemTrayService(
        exitGuard: _FakeExitGuard(1, events),
        askToQuit: answer(() async => QuitChoice.stopAndQuit),
        exitProcess: (code) => events.add('tray exit $code'),
      );

      unawaited(tray.quitApp());
      await tester.pump(const Duration(seconds: 15));

      expect(events, ['asked 1', 'stop', 'tray exit 0']);
      expect(tray.isQuitting, isTrue);
    });

    testWidgets(
      'a close the tray does not hide asks, then exits normally',
      (tester) async {
        // No Linux tray host: the close request declines to hide.
        messenger.setMockMethodCallHandler(desktopChannel, (_) async => false);
        final tray = SystemTrayService(exitProcess: (_) {});
        await tray.setMinimizeToTray(true);
        final listener = closeListener(
          _FakeExitGuard(1, events),
          answer(() async => QuitChoice.stopAndQuit),
          tray: tray,
        );

        unawaited(listener.onWindowClose());
        await tester.pump(const Duration(seconds: 10));

        expect(events, ['asked 1', 'stop', 'exit 0']);
        expect(logged('normal_exit'), isTrue);
        expect(calls.map((call) => call.method), isNot(contains('hide')));
      },
      skip: !Platform.isLinux,
    );

    // Stop and quit clears the running work before its stop settles; a
    // second exit in that gap must not start a second shutdown.
    _FakeExitGuard stoppingGuard() {
      late final _FakeExitGuard guard;
      return guard = _FakeExitGuard(
        1,
        events,
        stop: () {
          guard.runningWorkCount = 0;
          return Completer<void>().future;
        },
      );
    }

    testWidgets('a close while tray Quit stops the work does not exit', (
      tester,
    ) async {
      final guard = stoppingGuard();
      final tray = SystemTrayService(
        exitGuard: guard,
        askToQuit: answer(() async => QuitChoice.stopAndQuit),
        exitProcess: (code) => events.add('tray exit $code'),
      );
      final listener = closeListener(
        guard,
        answer(() async => QuitChoice.stopAndQuit),
        tray: tray,
      );

      unawaited(tray.quitApp());
      await tester.pump(const Duration(seconds: 1));
      expect(events, ['asked 1', 'stop']);

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 15));

      expect(events, ['asked 1', 'stop', 'tray exit 0']);
    });

    testWidgets('tray Quit while a close stops the work does not quit', (
      tester,
    ) async {
      final guard = stoppingGuard();
      final tray = SystemTrayService(
        exitGuard: guard,
        askToQuit: answer(() async => QuitChoice.stopAndQuit),
        exitProcess: (code) => events.add('tray exit $code'),
      );
      final listener = closeListener(
        guard,
        answer(() async => QuitChoice.stopAndQuit),
        tray: tray,
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 1));
      expect(events, ['asked 1', 'stop']);

      unawaited(tray.quitApp());
      await tester.pump(const Duration(seconds: 15));

      expect(events, ['asked 1', 'stop', 'exit 0']);
      expect(tray.isQuitting, isFalse);
    });

    testWidgets('closing under app lock fronts the lock, asks after unlock', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = true;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      Widget app({required bool locked}) => MaterialApp(
        navigatorKey: appNavigatorKey,
        localizationsDelegates: AppLocalizations.localizationsDelegates,
        supportedLocales: AppLocalizations.supportedLocales,
        theme: AppTheme.fromSeed(AccentPresets.defaultSeed, Brightness.light),
        builder: (_, child) => LockOverlay(
          locked: locked,
          lock: (_) => const ColoredBox(color: Color(0xFF000000)),
          child: child!,
        ),
        home: const Scaffold(body: SizedBox.expand()),
      );
      const keep = ValueKey('quit-working-keep');
      await tester.pumpWidget(app(locked: true));
      final listener = WindowStateListener(
        systemTrayService: SystemTrayService(exitProcess: (_) {}),
        exitGuard: _FakeExitGuard(1, events),
        exitProcess: (code) => events.add('exit $code'),
      );

      calls.clear();
      unawaited(listener.onWindowClose());
      await tester.pumpAndSettle();
      expect(calls.map((call) => call.method), containsAll(['show', 'focus']));
      expect(find.byKey(keep).hitTestable(), findsNothing);

      calls.clear();
      unawaited(listener.onWindowClose());
      await tester.pumpAndSettle();
      expect(calls.map((call) => call.method), containsAll(['show', 'focus']));
      expect(events, isEmpty);

      await tester.pumpWidget(app(locked: false));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(keep).hitTestable());
      await tester.pumpAndSettle();
      expect(events, isEmpty);
      expect(logged('kept_working'), isTrue);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  });

  group('desktop exit steps with their own deadlines', () {
    const trayChannel = MethodChannel('tray_manager');
    const desktopChannel = MethodChannel('com.marko.unboundchat/desktop');
    late List<int> exitCodes;

    setUp(() {
      SharedPreferences.setMockInitialValues({});
      exitCodes = <int>[];
      messenger.setMockMethodCallHandler(desktopChannel, (_) async => true);
    });
    tearDown(() {
      messenger.setMockMethodCallHandler(trayChannel, null);
      messenger.setMockMethodCallHandler(desktopChannel, null);
    });

    // Every native call answers except the named one, which never replies.
    void stall({String? windowMethod, String? trayMethod}) {
      messenger.setMockMethodCallHandler(windowChannel, (call) {
        calls.add(call);
        if (call.method == windowMethod) return Completer<Object?>().future;
        return Future.value(switch (call.method) {
          'isMaximized' => false,
          'getBounds' => {'x': 0.0, 'y': 0.0, 'width': 1280.0, 'height': 720.0},
          _ => null,
        });
      });
      messenger.setMockMethodCallHandler(trayChannel, (call) {
        if (call.method == trayMethod) return Completer<Object?>().future;
        return Future.value(true);
      });
    }

    void expectExitAfterDeadline(String phase) {
      expect(exitCodes, [0]);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiActionTimedOut.id} '),
            contains('operation=desktop_exit phase=$phase '),
            contains('timedOut=true'),
          ),
        ),
      );
    }

    testWidgets('window close exits when the state save never answers', (
      tester,
    ) async {
      stall(windowMethod: 'getBounds');
      final listener = WindowStateListener(
        systemTrayService: SystemTrayService(exitProcess: (_) {}),
        exitProcess: exitCodes.add,
      );

      unawaited(listener.onWindowClose());
      await tester.pump(const Duration(seconds: 5));

      expectExitAfterDeadline('window_state_save');
    });

    testWidgets(
      'window close exits when the tray close request never answers',
      (tester) async {
        stall(trayMethod: 'setIcon');
        final tray = SystemTrayService(exitProcess: (_) {});
        await tray.setMinimizeToTray(true);
        final listener = WindowStateListener(
          systemTrayService: tray,
          exitProcess: exitCodes.add,
        );

        unawaited(listener.onWindowClose());
        await tester.pump(const Duration(seconds: 10));

        expectExitAfterDeadline('close_request');
        expect(calls.map((call) => call.method), isNot(contains('hide')));
      },
      skip: !Platform.isLinux,
    );

    for (final (phase, windowMethod, trayMethod) in [
      ('owned_work_close', null, null),
      ('icon_remove', null, 'destroy'),
      ('window_state_save', 'getBounds', null),
      ('window_destroy', 'destroy', null),
    ]) {
      testWidgets(
        'tray quit exits when the $phase step never answers',
        (tester) async {
          stall(windowMethod: windowMethod, trayMethod: trayMethod);
          final tray = SystemTrayService(
            beforeExit: phase == 'owned_work_close'
                ? () => Completer<void>().future
                : null,
            exitProcess: exitCodes.add,
          );
          if (phase == 'icon_remove') {
            await tray.setMinimizeToTray(true);
            expect(await tray.handleCloseRequest(), isTrue);
          }

          unawaited(tray.quitApp());
          await tester.pump(const Duration(seconds: 15));

          expectExitAfterDeadline(phase);
        },
        skip: phase == 'icon_remove' && !Platform.isLinux,
      );
    }
  });

  Future<void> restore(
    Rect bounds, {
    List<Display> displays = const [primary],
    Future<List<Display>> Function()? getAllDisplays,
    bool maximized = false,
    Rect? physical,
    PhysicalWindowBounds? physicalBounds,
  }) async {
    SharedPreferences.setMockInitialValues({
      'window_state': jsonEncode({
        'x': bounds.left,
        'y': bounds.top,
        'width': bounds.width,
        'height': bounds.height,
        'isMaximized': maximized,
        if (physical != null)
          'physical': {
            'x': physical.left,
            'y': physical.top,
            'width': physical.width,
            'height': physical.height,
          },
      }),
    });
    await WindowStateService.initialize(
      getAllDisplays: getAllDisplays ?? () async => displays,
      physicalBounds: physicalBounds,
    );
    // The plugin accepts a VoidCallback and does not await the async restore.
    await focused.future.timeout(const Duration(seconds: 5));
  }

  List<Map<dynamic, dynamic>> boundsCalls() => calls
      .where((call) => call.method == 'setBounds')
      .map((call) => call.arguments as Map<dynamic, dynamic>)
      .toList();

  void expectApplied(Rect bounds) {
    final applied = boundsCalls().where(
      (args) => args.containsKey('x') && args.containsKey('width'),
    );
    expect(applied, hasLength(1));
    expect(applied.single, containsPair('x', bounds.left));
    expect(applied.single, containsPair('y', bounds.top));
    expect(applied.single, containsPair('width', bounds.width));
    expect(applied.single, containsPair('height', bounds.height));
    expect(
      boundsCalls().where((args) => !args.containsKey('width')),
      hasLength(1),
    );
  }

  // The bounds the window is shown at: the last setBounds before show.
  Map<dynamic, dynamic> boundsBeforeShow() =>
      calls
              .takeWhile((call) => call.method != 'show')
              .lastWhere((call) => call.method == 'setBounds')
              .arguments
          as Map<dynamic, dynamic>;

  void expectShownAt(Rect bounds) {
    expect(
      boundsBeforeShow(),
      allOf(
        containsPair('x', bounds.left),
        containsPair('y', bounds.top),
        containsPair('width', bounds.width),
        containsPair('height', bounds.height),
      ),
    );
  }

  // The default rectangle in the fake primary display's work area.
  const primaryDefault = Rect.fromLTWH(320, 172, 1280, 720);

  void expectFallback() {
    // The saved bounds are not applied; the default rectangle is.
    expect(
      boundsCalls().where(
        (args) => args.containsKey('x') && args.containsKey('width'),
      ),
      hasLength(1),
    );
    expectShownAt(primaryDefault);
    // Only the initial center from WindowOptions is position-only.
    expect(
      boundsCalls().where((args) => !args.containsKey('width')),
      hasLength(1),
    );
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=${LogEvents.uiWindowStateDegraded.id}'),
          contains('reason=bounds_offscreen'),
          contains('fallback=defaults'),
        ),
      ),
    );
  }

  group('saved window display validation', () {
    test('removed display falls back without applying saved bounds', () async {
      await restore(const Rect.fromLTWH(2200, 100, 900, 700));
      expectFallback();
    });

    test(
      'negative coordinates on a real left display stay unchanged',
      () async {
        const bounds = Rect.fromLTWH(-1800, -150, 900, 700);
        await restore(
          bounds,
          displays: const [
            primary,
            Display(
              id: 'left',
              size: Size(1920, 1080),
              visiblePosition: Offset(-1920, -200),
              visibleSize: Size(1920, 1040),
            ),
          ],
        );
        expectApplied(bounds);
      },
    );

    test(
      'partly visible with a 48 pixel grab margin stays unchanged',
      () async {
        const bounds = Rect.fromLTWH(1872, 992, 900, 700);
        await restore(bounds);
        expectApplied(bounds);
      },
    );

    test('horizontal sliver falls back', () async {
      await restore(const Rect.fromLTWH(1873, 100, 900, 700));
      expectFallback();
    });

    test('vertical sliver falls back', () async {
      await restore(const Rect.fromLTWH(100, 993, 900, 700));
      expectFallback();
    });

    test('visible body with an inaccessible title bar falls back', () async {
      await restore(const Rect.fromLTWH(100, -100, 900, 700));
      expectFallback();
    });

    test('work area excludes reserved desktop edges', () async {
      await restore(const Rect.fromLTWH(100, 1040, 900, 700));
      expectFallback();
    });

    test('display lookup failure logs and applies saved bounds', () async {
      const bounds = Rect.fromLTWH(2200, 100, 900, 700);
      await restore(
        bounds,
        getAllDisplays: () async => throw StateError('private-canary'),
      );
      expectApplied(bounds);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiWindowStateDegraded.id}'),
            contains('reason=display_lookup_failed'),
            contains('fallback=saved_bounds'),
            contains('errorCode=async_read_failed'),
            contains('errorType=StateError'),
          ),
        ),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    });

    test('maximized restore keeps existing bounds and skips lookup', () async {
      const bounds = Rect.fromLTWH(2200, 100, 900, 700);
      var lookups = 0;
      await restore(
        bounds,
        maximized: true,
        getAllDisplays: () async {
          lookups++;
          return [primary];
        },
      );
      expectApplied(bounds);
      expect(lookups, 0);
      expect(calls.map((call) => call.method), contains('maximize'));
    });

    test('empty display list falls back', () async {
      await restore(const Rect.fromLTWH(100, 100, 900, 700), displays: []);
      expectFallback();
    });

    test('display without work area cannot validate saved bounds', () async {
      await restore(
        const Rect.fromLTWH(100, 100, 900, 700),
        displays: const [Display(id: 'unknown', size: Size(1920, 1080))],
      );
      expectFallback();
    });
  });

  group('default window bounds on small work areas', () {
    // Full HD at 150 % and at 175 % with the Windows 11 taskbar.
    const laptop150 = Rect.fromLTWH(0, 0, 1280, 672);
    const laptop175 = Rect.fromLTWH(0, 0, 1097, 569);
    const primaryWorkArea = Rect.fromLTWH(0, 24, 1920, 1016);

    Display displayWith(Rect workArea) => Display(
      id: 'display',
      size: Size(workArea.width, workArea.height + 48),
      visiblePosition: workArea.topLeft,
      visibleSize: workArea.size,
    );

    Future<void> startWithoutSavedState(
      Display display, {
      Future<Offset> Function()? getCursorScreenPoint,
    }) async {
      SharedPreferences.setMockInitialValues({});
      await WindowStateService.initialize(
        getAllDisplays: () async => [display],
        getPrimaryDisplay: () async => display,
        getCursorScreenPoint:
            getCursorScreenPoint ?? () async => const Offset(100, 100),
      );
      await focused.future.timeout(const Duration(seconds: 5));
    }

    for (final (workArea, expected) in [
      (laptop150, laptop150),
      (laptop175, const Rect.fromLTWH(0, 0, 1097, 600)),
      (primaryWorkArea, primaryDefault),
      (
        const Rect.fromLTWH(-1280, -200, 1280, 672),
        const Rect.fromLTWH(-1280, -200, 1280, 672),
      ),
    ]) {
      test('defaultBoundsFor $workArea is $expected', () {
        expect(WindowStateService.defaultBoundsFor(workArea), expected);
      });
    }

    for (final (workArea, expected) in [
      (laptop150, laptop150),
      (laptop175, const Rect.fromLTWH(0, 0, 1097, 600)),
    ]) {
      test(
        'first start on work area ${workArea.size} keeps the title bar on screen',
        () async {
          await startWithoutSavedState(displayWith(workArea));

          expectShownAt(expected);
          expect(
            boundsCalls().where(
              (args) => args.containsKey('y') && (args['y'] as num) < 0,
            ),
            isEmpty,
          );
        },
      );
    }

    for (final workArea in [laptop150, laptop175, primaryWorkArea]) {
      test(
        'default bounds on ${workArea.size} are restored unchanged',
        () async {
          final bounds = WindowStateService.defaultBoundsFor(workArea);
          await restore(bounds, displays: [displayWith(workArea)]);

          expectApplied(bounds);
          expect(logs.lines.join('\n'), isNot(contains('bounds_offscreen')));
        },
      );
    }

    // The physical rectangle window_manager produces for the default at
    // 150 % and 175 %, in the physical work area of the same laptop.
    for (final (physical, physicalWorkArea) in [
      (
        const Rect.fromLTWH(0, 0, 1920, 1008),
        const Rect.fromLTWH(0, 0, 1920, 1032),
      ),
      (
        const Rect.fromLTWH(0, 0, 1919, 1050),
        const Rect.fromLTWH(0, 0, 1920, 996),
      ),
    ]) {
      test('physical default $physical is restored unchanged', () async {
        final physicalBounds = _FakePhysicalBounds(areas: [physicalWorkArea]);
        await restore(
          laptop150,
          physical: physical,
          physicalBounds: physicalBounds,
        );

        expect(physicalBounds.applied, [physical]);
        expect(logs.lines.join('\n'), isNot(contains('bounds_offscreen')));
      });
    }

    test('display lookup failure logs and lets the plugin center', () async {
      await startWithoutSavedState(
        displayWith(laptop150),
        getCursorScreenPoint: () async => throw StateError('private-canary'),
      );

      expect(boundsBeforeShow(), isNot(contains('width')));
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiWindowStateDegraded.id}'),
            contains('action=default_bounds'),
            contains('reason=display_lookup_failed'),
            contains('fallback=plugin_center'),
            contains('errorCode=async_read_failed'),
            contains('errorType=StateError'),
          ),
        ),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    });

    test('display without work area logs and lets the plugin center', () async {
      await startWithoutSavedState(
        const Display(id: 'unknown', size: Size(1920, 1080)),
      );

      expect(boundsBeforeShow(), isNot(contains('width')));
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiWindowStateDegraded.id}'),
            contains('action=default_bounds'),
            contains('reason=work_area_missing'),
            contains('fallback=plugin_center'),
          ),
        ),
      );
    });
  });

  group('physical window bounds on Windows', () {
    // A 150 % laptop at the left and a 100 % monitor to its right.
    const workAreas = [
      Rect.fromLTWH(0, 0, 2880, 1740),
      Rect.fromLTWH(2880, 0, 1920, 1040),
    ];
    const external = Rect.fromLTWH(3200, 100, 1200, 800);

    List<Map<dynamic, dynamic>> pluginBoundsCalls() => boundsCalls()
        .where((args) => args.containsKey('x') && args.containsKey('width'))
        .toList();

    test('restore applies the saved physical rectangle exactly', () async {
      final physical = _FakePhysicalBounds(areas: workAreas);
      await restore(external, physical: external, physicalBounds: physical);

      expect(physical.applied, [external]);
      expect(pluginBoundsCalls(), isEmpty);
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiWindowStateObserved.id}'),
            contains('x=3200'),
            contains('y=100'),
            contains('width=1200'),
            contains('height=800'),
            contains('physical=true'),
          ),
        ),
      );
    });

    test(
      'physical rectangle without a visible grab strip falls back',
      () async {
        final physical = _FakePhysicalBounds(areas: workAreas);
        const offscreen = Rect.fromLTWH(4753, 100, 1200, 800);
        await restore(offscreen, physical: offscreen, physicalBounds: physical);

        expect(physical.applied, isEmpty);
        expectFallback();
      },
    );

    test('a failed physical move logs and falls back to centred', () async {
      final physical = _FakePhysicalBounds(
        areas: workAreas,
        onApply: () => throw StateError('apply failed'),
      );
      await restore(external, physical: external, physicalBounds: physical);

      expect(pluginBoundsCalls(), hasLength(1));
      expectShownAt(primaryDefault);
      expect(
        boundsCalls().where((args) => !args.containsKey('width')),
        hasLength(1),
      );
      expect(
        logs.lines,
        contains(
          allOf(
            contains('event=${LogEvents.uiWindowStateDegraded.id}'),
            contains('action=restore'),
            contains('errorType=StateError'),
          ),
        ),
      );
    });

    test('entry without a physical rectangle uses the logical path', () async {
      final physical = _FakePhysicalBounds(areas: workAreas);
      const bounds = Rect.fromLTWH(100, 100, 900, 700);
      await restore(bounds, physicalBounds: physical);

      expect(physical.applied, isEmpty);
      expectApplied(bounds);
    });

    test('save writes the physical rectangle beside the logical one', () async {
      SharedPreferences.setMockInitialValues({});

      await WindowStateService.saveWindowState(
        physicalBounds: _FakePhysicalBounds(current: external),
      );

      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString('window_state')!), {
        'x': 0.0,
        'y': 0.0,
        'width': 1280.0,
        'height': 720.0,
        'isMaximized': false,
        'physical': {'x': 3200.0, 'y': 100.0, 'width': 1200.0, 'height': 800.0},
      });
    });

    test('maximized restore maximizes after the physical rectangle', () async {
      final physical = _FakePhysicalBounds(
        areas: workAreas,
        onApply: () => calls.add(const MethodCall('physicalApply')),
      );
      await restore(
        external,
        physical: external,
        physicalBounds: physical,
        maximized: true,
      );

      expect(physical.applied, [external]);
      expect(pluginBoundsCalls(), isEmpty);
      expect(
        calls.map((call) => call.method),
        containsAllInOrder(['physicalApply', 'maximize']),
      );
    });
  });
}

class _FakePhysicalBounds implements PhysicalWindowBounds {
  _FakePhysicalBounds({this.current, this.areas = const [], this.onApply});

  final Rect? current;
  final List<Rect> areas;
  final void Function()? onApply;
  final applied = <Rect>[];

  @override
  Rect? read() => current;

  @override
  void apply(Rect bounds) {
    onApply?.call();
    applied.add(bounds);
  }

  @override
  List<Rect> workAreas() => areas;
}

class _FakeExitGuard implements DesktopExitGuard {
  _FakeExitGuard(this.runningWorkCount, this.events, {this.stop});

  @override
  int runningWorkCount;
  final List<String> events;
  final Future<void> Function()? stop;

  @override
  Future<void> stopRunningWork() {
    events.add('stop');
    return stop?.call() ?? Future.value();
  }
}

class _CloseDiagnostics extends Fake implements CrashReportingPort {
  _CloseDiagnostics(this.onClose);

  final FutureOr<void> Function() onClose;

  @override
  Future<void> close() async => onClose();
}
