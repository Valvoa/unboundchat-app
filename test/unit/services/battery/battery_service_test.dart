// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:battery_plus/battery_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:battery_plus_platform_interface/battery_plus_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:dbus/dbus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
// ignore: depend_on_referenced_packages
import 'package:upower/upower.dart';

import '../../../helpers/fake_upower_bus.dart';

/// Waits for [reached] instead of a fixed time, so a busy machine is only slow.
Future<void> _until(bool Function() reached) async {
  final elapsed = Stopwatch()..start();
  while (!reached()) {
    if (elapsed.elapsed > const Duration(seconds: 10)) {
      throw StateError('The expected state was not reached');
    }
    await Future<void>.delayed(const Duration(milliseconds: 20));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const methods = MethodChannel('dev.fluttercommunity.plus/battery');
  const events = EventChannel('dev.fluttercommunity.plus/charging');
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  late int level;
  late int queries;
  late BatteryService service;
  late bool saver;
  late bool fail;
  late List<String> logs;

  setUp(() {
    level = 80;
    saver = false;
    fail = false;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
    queries = 0;
    messenger.setMockMethodCallHandler(methods, (call) async {
      switch (call.method) {
        case 'getBatteryLevel':
          queries++;
          if (fail) throw PlatformException(code: 'battery_unavailable');
          return level;
        case 'isInBatterySaveMode':
          return saver;
        case 'getBatteryState':
          return 'discharging';
        default:
          return false;
      }
    });
    messenger.setMockStreamHandler(
      events,
      MockStreamHandler.inline(onListen: (_, _) {}),
    );
    service = BatteryService();
  });

  tearDown(() {
    service.dispose();
    debugDefaultTargetPlatformOverride = null;
    AppLogger.instance.clearSessionSink();
    messenger.setMockMethodCallHandler(methods, null);
    messenger.setMockStreamHandler(events, null);
  });

  testWidgets('level-only changes refresh snapshot and sync providers', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [batteryServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    final reduced = <bool>[];
    container.listen(
      shouldReduceSyncProvider,
      (_, next) => reduced.add(next),
      fireImmediately: true,
    );
    await service.initialize();
    await tester.pump();
    level = 9;
    await tester.pump(const Duration(minutes: 1));
    await tester.pump();
    expect(service.lastKnownInfo.shouldSkipAttachmentSync, isTrue);
    expect(container.read(shouldReduceSyncProvider), isTrue);
    expect(reduced, contains(true));
    level = 80;
    await tester.pump(const Duration(minutes: 1));
    expect(container.read(shouldReduceSyncProvider), isFalse);
    expect(reduced.last, isFalse);
    container.dispose();
    service.dispose();
  });

  testWidgets('foreground resume refreshes without a charging event', (
    tester,
  ) async {
    await service.initialize();
    level = 12;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(service.lastKnownInfo.level, 12);
    service.dispose();
  });

  testWidgets('retirement stops polling and reattach refreshes', (
    tester,
  ) async {
    await service.initialize();
    BatteryService.suspendForEngineRetirement();
    await tester.pump();
    final before = queries;
    level = 8;
    await tester.pump(const Duration(minutes: 2));
    expect(queries, before);
    BatteryService.resumeAfterEngineReattach();
    await tester.pump();
    expect(service.lastKnownInfo.level, 8);
    service.dispose();
  });

  testWidgets('dispose stops polling and closes reactive state', (
    tester,
  ) async {
    await service.initialize();
    final done = Completer<void>();
    service.changes.listen((_) {}, onDone: done.complete);
    service.dispose();
    await tester.pump();
    final before = queries;
    await tester.pump(const Duration(minutes: 2));
    expect(queries, before);
    await tester.pump();
    expect(done.isCompleted, isTrue);
  });

  testWidgets('iOS saver-only changes refresh and log sync policy', (
    tester,
  ) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
    await service.initialize();
    saver = true;
    await tester.pump(const Duration(minutes: 1));
    expect(service.lastKnownInfo.shouldReduceSyncAggressiveness, isTrue);
    expect(service.lastKnownInfo.shouldSkipAttachmentSync, isTrue);
    expect(logs.join('\n'), contains('performance.battery_state.observed'));
    expect(logs.join('\n'), contains('reason=battery_saver'));
    service.dispose();
    debugDefaultTargetPlatformOverride = null;
  });

  testWidgets('poll failure publishes unavailable state with diagnostics', (
    tester,
  ) async {
    await service.initialize();
    final updates = <BatteryInfo>[];
    final subscription = service.changes.listen(updates.add);
    fail = true;
    await tester.pump(const Duration(minutes: 1));
    expect(service.lastKnownInfo.isAvailable, isFalse);
    expect(updates.last.isAvailable, isFalse);
    expect(
      logs.join('\n'),
      contains('performance.battery_info_update.degraded'),
    );
    expect(logs.join('\n'), contains('errorCode='));
    fail = false;
    await tester.pump(const Duration(minutes: 1));
    expect(service.lastKnownInfo.isAvailable, isTrue);
    unawaited(subscription.cancel());
    service.dispose();
  });

  testWidgets(
    'overlapping refreshes share a query; disposed results are ignored',
    (tester) async {
      await service.initialize();
      final pending = Completer<int>();
      messenger.setMockMethodCallHandler(methods, (call) async {
        if (call.method == 'getBatteryLevel') {
          queries++;
          return pending.future;
        }
        return 'discharging';
      });
      final before = queries;
      final first = service.getBatteryInfo();
      final second = service.getBatteryInfo();
      await tester.pump();
      expect(queries, before + 1);
      service.dispose();
      pending.complete(5);
      await first;
      await second;
      expect(service.lastKnownInfo.level, 80);
    },
  );

  testWidgets(
    'a pre-retirement query cannot overwrite the reattached snapshot',
    (tester) async {
      await service.initialize();
      final pending = Completer<int>();
      var hold = true;
      messenger.setMockMethodCallHandler(methods, (call) async {
        if (call.method == 'getBatteryLevel') {
          return hold ? pending.future : 80;
        }
        return call.method == 'getBatteryState' ? 'discharging' : false;
      });
      final oldRefresh = service.getBatteryInfo();
      await tester.pump();
      BatteryService.suspendForEngineRetirement();
      hold = false;
      BatteryService.resumeAfterEngineReattach();
      await tester.pump();
      pending.complete(5);
      await oldRefresh;
      expect(service.lastKnownInfo.level, 80);
      service.dispose();
    },
  );

  for (final leak in [true, false]) {
    testWidgets(
      'a battery query that ${leak ? 'leaks an error and ' : ''}never answers '
      'ends initialization as unavailable',
      (tester) async {
        final hanging = BatteryService(battery: _HangingBattery(leak: leak));
        final zoneErrors = <Object>[];
        var completed = false;
        runZonedGuarded(
          () => unawaited(hanging.initialize().then((_) => completed = true)),
          (error, _) => zoneErrors.add(error),
        );
        await tester.pump(
          InteractionBudgets.storage + const Duration(seconds: 1),
        );
        expect(completed, isTrue);
        expect(hanging.lastKnownInfo.isAvailable, isFalse);
        expect(zoneErrors, isEmpty);
        final log = logs.join('\n');
        expect(
          'performance.battery_info_update.degraded'.allMatches(log),
          hasLength(1),
        );
        expect(log, contains('timedOut=${!leak}'));
        expect(log, contains('performance.battery_initialization.observed'));
        expect(log, contains('available=false'));
        hanging.dispose();
      },
    );
  }

  testWidgets('a battery query failure after its deadline is still reported', (
    tester,
  ) async {
    final slow = BatteryService(
      battery: _HangingBattery(
        leak: false,
        leakAfter: InteractionBudgets.storage + const Duration(seconds: 2),
      ),
    );
    final zoneErrors = <Object>[];
    runZonedGuarded(
      () => unawaited(slow.initialize()),
      (error, _) => zoneErrors.add(error),
    );
    await tester.pump(InteractionBudgets.storage + const Duration(seconds: 1));
    const degraded = 'performance.battery_info_update.degraded';
    expect(degraded.allMatches(logs.join('\n')), hasLength(1));
    expect(slow.lastKnownInfo.isAvailable, isFalse);

    await tester.pump(const Duration(seconds: 2));
    final reports = logs.where((line) => line.contains(degraded)).toList();
    expect(reports, hasLength(2));
    expect(reports.first, contains('timedOut=true'));
    expect(reports.last, contains('errorType=StateError'));
    expect(zoneErrors, isEmpty);
    slow.dispose();
  });

  test('a Linux desktop without a battery has none, a laptop follows its '
      'battery', () async {
    final bus = await FakeUPowerBus.start(battery: false);
    final before = await bus.connections();
    final zoneErrors = <Object>[];
    final desktop = BatteryService();
    addTearDown(desktop.dispose);
    final started = Completer<void>();
    runZonedGuarded(
      () => unawaited(desktop.initialize().then(started.complete)),
      (error, _) => zoneErrors.add(error),
    );
    await started.future;
    await desktop.getBatteryInfo();
    expect(desktop.lastKnownInfo.isAvailable, isFalse);
    expect(desktop.lastKnownInfo.level, isNull);
    expect(desktop.lastKnownInfo.shouldSkipAttachmentSync, isFalse);
    expect(desktop.lastKnownInfo.shouldReduceSyncAggressiveness, isFalse);
    expect(logs.where((line) => line.contains('event=performance.battery_')), [
      allOf(
        contains('event=performance.battery_initialization.observed'),
        contains('available=false'),
        contains('reason=no_battery'),
      ),
    ]);
    // The change listener connects on its own; its connection ends the setup.
    await bus.settle(before + 1);

    // No poll runs in this time: the change signal alone brings the battery.
    Future<BatteryInfo> next(bool available) => desktop.changes
        .firstWhere((info) => info.isAvailable == available)
        .timeout(const Duration(seconds: 5));
    await bus.insertBattery(5);
    final inserted = await next(true);
    expect(inserted.level, 5);
    expect(inserted.shouldSkipAttachmentSync, isTrue);
    expect(inserted.shouldReduceSyncAggressiveness, isTrue);

    await bus.removeBattery();
    final removed = await next(false);
    expect(removed.level, isNull);
    expect(removed.shouldSkipAttachmentSync, isFalse);
    expect(zoneErrors, isEmpty);
    expect(logs.join('\n'), isNot(contains('.degraded')));
  }, skip: Platform.isWindows ? 'needs a unix socket' : false);

  for (final (platform, powerStatusReadable, quiet) in [
    (TargetPlatform.windows, true, true),
    (TargetPlatform.windows, false, false),
    (TargetPlatform.android, true, false),
  ]) {
    testWidgets('${platform.name}: a refused level with a '
        '${powerStatusReadable ? 'readable' : 'failed'} power status is '
        '${quiet ? 'no battery' : 'a failure'}', (tester) async {
      debugDefaultTargetPlatformOverride = platform;
      messenger.setMockMethodCallHandler(methods, (call) async {
        // The Windows plugin gives both calls this text; the code is the
        // last thread error and proves nothing.
        if (call.method == 'getBatteryLevel' ||
            (call.method == 'isInBatterySaveMode' && !powerStatusReadable)) {
          throw PlatformException(
            code: '1008',
            message: 'GetSystemPowerStatus() failed',
          );
        }
        return call.method == 'isInBatterySaveMode' ? false : 'unknown';
      });
      await service.initialize();
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(minutes: 1));
      }
      expect(service.lastKnownInfo.isAvailable, isFalse);
      final log = logs.join('\n');
      expect(
        'performance.battery_info_update.degraded'.allMatches(log),
        hasLength(quiet ? 0 : 4),
      );
      expect('reason=no_battery'.allMatches(log), hasLength(quiet ? 1 : 0));
      service.dispose();
      debugDefaultTargetPlatformOverride = null;
    });
  }

  test(
    'every ended watch closes its bus connection',
    () async {
      final bus = await FakeUPowerBus.start();
      final before = await bus.connections();
      final zoneErrors = <Object>[];
      final finished = Completer<void>();
      runZonedGuarded(() {
        unawaited(
          () async {
            for (var cycle = 0; cycle < 3; cycle++) {
              final watching = BatteryService();
              await watching.initialize();
              await bus.settle(before + 1);
              expect(watching.lastKnownInfo.level, 55);

              await bus.leave();
              await watching.getBatteryInfo();
              expect(watching.lastKnownInfo.isAvailable, isFalse);
              await bus.comeBack();
              await watching.getBatteryInfo();
              expect(watching.lastKnownInfo.level, 55);

              BatteryService.suspendForEngineRetirement();
              await bus.settle(before);
              BatteryService.resumeAfterEngineReattach();
              await bus.settle(before + 1);

              watching.dispose();
              await bus.settle(before);
            }
          }().whenComplete(finished.complete),
        );
      }, (error, _) => zoneErrors.add(error));
      await finished.future;
      expect(zoneErrors, isEmpty);
      expect(logs.join('\n'), isNot(contains('.degraded')));
    },
    skip: Platform.isWindows ? 'needs a unix socket' : false,
  );

  test(
    'a watch that fails to start closes its bus connection',
    () async {
      final bus = await FakeUPowerBus.start();
      final before = await bus.connections();
      // The query's two clients are answered, then the service is gone.
      bus.leaveBeforeClient(3);
      final racing = BatteryService();
      await racing.initialize();
      await _until(() => logs.join('\n').contains('reason=service_absent'));
      await bus.settle(before);
      expect(racing.lastKnownInfo.level, 55);
      racing.dispose();
    },
    skip: Platform.isWindows ? 'needs a unix socket' : false,
  );

  group('without a Linux battery service', () {
    late List<Object> zoneErrors;
    setUp(() => zoneErrors = []);

    Iterable<String> batteryLogs() =>
        logs.where((line) => line.contains('event=performance.battery_'));

    /// Starts [target] and leaves escaped errors in [zoneErrors].
    Future<void> start(BatteryService target) {
      final started = Completer<void>();
      runZonedGuarded(
        () => unawaited(target.initialize().then(started.complete)),
        (error, _) => zoneErrors.add(error),
      );
      return started.future;
    }

    for (final hasBus in [true, false]) {
      test(
        'the real plugin on a ${hasBus ? 'bus without UPower' : 'missing bus'} '
        'gives one quiet event',
        () async {
          final directory = Directory.systemTemp.createTempSync('battery-bus-');
          addTearDown(() => directory.deleteSync(recursive: true));
          var address = DBusAddress.unix(path: '${directory.path}/missing');
          if (hasBus) {
            final server = DBusServer();
            addTearDown(server.close);
            address = await server.listenAddress(
              DBusAddress.unix(path: '${directory.path}/bus'),
            );
          }
          final clients = <_BusClient>[];
          final previous = BatteryPlatform.instance;
          addTearDown(() => BatteryPlatform.instance = previous);
          BatteryPlatform.instance = BatteryPlusLinuxPlugin()
            ..createClient = () {
              final client = _BusClient(DBusClient(address));
              clients.add(client);
              return client;
            };
          final absent = BatteryService();
          addTearDown(absent.dispose);

          await start(absent);
          await absent.getBatteryInfo();
          await _until(
            () =>
                clients.length == 2 &&
                clients.every((client) => client.closed == hasBus) &&
                batteryLogs().isNotEmpty,
          );

          expect(zoneErrors, isEmpty);
          expect(absent.lastKnownInfo.isAvailable, isFalse);
          expect(absent.lastKnownInfo.shouldSkipAttachmentSync, isFalse);
          expect(batteryLogs(), [
            allOf(
              contains('event=performance.battery_initialization.observed'),
              contains('available=false'),
              contains('reason=service_absent'),
            ),
          ]);
          // Closing a client that never got a socket would never finish.
          expect(clients, hasLength(2));
          for (final client in clients) {
            expect(client.closed, hasBus);
          }
          for (final client in clients) {
            if (hasBus) await client.bus.close();
          }
        },
        skip: Platform.isWindows ? 'needs a unix socket' : false,
      );
    }

    testWidgets('a service that appears later is used from the next poll', (
      tester,
    ) async {
      final battery = _ScriptedBattery()..queryError = _serviceUnknown();
      final late = BatteryService(battery: battery);
      unawaited(start(late));
      await tester.pump();
      await tester.pump(const Duration(minutes: 1));
      await tester.pump(const Duration(minutes: 1));
      expect(late.lastKnownInfo.isAvailable, isFalse);
      expect(battery.listens, 0);
      expect(batteryLogs(), hasLength(1));

      battery.queryError = null;
      await tester.pump(const Duration(minutes: 1));
      await tester.pump();
      expect(late.lastKnownInfo.level, 55);
      expect(battery.listens, 1);

      battery.level = 7;
      battery.changes.add(BatteryState.discharging);
      await tester.pump();
      expect(late.lastKnownInfo.shouldSkipAttachmentSync, isTrue);
      expect(zoneErrors, isEmpty);
      late.dispose();
    });

    testWidgets('a service that disappears is one quiet event', (tester) async {
      final battery = _ScriptedBattery();
      final leaving = BatteryService(battery: battery);
      unawaited(start(leaving));
      await tester.pump();
      expect(leaving.lastKnownInfo.level, 55);
      logs.clear();

      battery.queryError = _serviceUnknown();
      battery.changes.addError(_serviceUnknown());
      for (var i = 0; i < 3; i++) {
        await tester.pump(const Duration(minutes: 1));
      }
      expect(leaving.lastKnownInfo.isAvailable, isFalse);
      expect(batteryLogs(), [
        allOf(
          contains('event=performance.battery_state.observed'),
          contains('reason=service_absent'),
        ),
      ]);
      expect(zoneErrors, isEmpty);
      leaving.dispose();
    });

    testWidgets('a change stream that leaks the absence is opened again', (
      tester,
    ) async {
      final battery = _ScriptedBattery()..listenLeak = _serviceUnknown();
      final racing = BatteryService(battery: battery);
      unawaited(start(racing));
      await tester.pump();
      expect(zoneErrors, isEmpty);
      expect(batteryLogs().join('\n'), isNot(contains('.degraded')));
      expect(
        batteryLogs().where((line) => line.contains('reason=service_absent')),
        hasLength(1),
      );

      battery.listenLeak = null;
      await tester.pump(const Duration(minutes: 1));
      await tester.pump();
      expect(battery.listens, 2);
      expect(battery.changes.hasListener, isTrue);
      racing.dispose();
    });

    testWidgets('an unexpected change stream failure stays visible', (
      tester,
    ) async {
      final battery = _ScriptedBattery()..listenLeak = StateError('dbus');
      final broken = BatteryService(battery: battery);
      unawaited(start(broken));
      await tester.pump();
      expect(zoneErrors, isEmpty);
      expect(
        batteryLogs().where(
          (line) =>
              line.contains('event=performance.battery_state_stream.degraded'),
        ),
        [contains('errorType=StateError')],
      );
      expect(broken.lastKnownInfo.level, 55);
      broken.dispose();
    });
  });
}

DBusServiceUnknownException _serviceUnknown() => DBusServiceUnknownException(
  DBusMethodErrorResponse('org.freedesktop.DBus.Error.ServiceUnknown'),
);

class _BusClient extends UPowerClient {
  _BusClient(this.bus) : super(bus: bus);

  final DBusClient bus;
  bool closed = false;

  @override
  Future<void> close() {
    closed = true;
    return super.close();
  }
}

/// A battery whose query and change stream fail on demand. [listenLeak] escapes
/// into the listening zone, as from the Linux plugin's unawaited connect.
class _ScriptedBattery implements Battery {
  Object? queryError;
  Object? listenLeak;
  int level = 55;
  int listens = 0;
  late final changes = StreamController<BatteryState>.broadcast(
    onListen: () {
      listens++;
      if (listenLeak case final error?) {
        unawaited(Future<void>.error(error));
      }
    },
  );

  @override
  Future<int> get batteryLevel async {
    if (queryError case final error?) throw error;
    return level;
  }

  @override
  Future<BatteryState> get batteryState async => BatteryState.discharging;

  @override
  Future<bool> get isInBatterySaveMode async => false;

  @override
  Stream<BatteryState> get onBatteryStateChanged => changes.stream;
}

/// A battery whose platform side never answers, as on Linux without a system
/// D-Bus. With [leak] it also leaks the plugin's unhandled connect failure;
/// with [leakAfter] it leaks that failure only after the given delay.
class _HangingBattery implements Battery {
  _HangingBattery({required this.leak, this.leakAfter});

  final bool leak;
  final Duration? leakAfter;

  @override
  Future<int> get batteryLevel {
    if (leak) unawaited(Future<void>.error(StateError('dbus')));
    if (leakAfter case final delay?) {
      Timer(delay, () => unawaited(Future<void>.error(StateError('dbus'))));
    }
    return Completer<int>().future;
  }

  @override
  Future<BatteryState> get batteryState => Completer<BatteryState>().future;

  @override
  Future<bool> get isInBatterySaveMode => Future.value(false);

  @override
  Stream<BatteryState> get onBatteryStateChanged => const Stream.empty();
}
