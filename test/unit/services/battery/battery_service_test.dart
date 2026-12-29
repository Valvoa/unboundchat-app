// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:battery_plus/battery_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/services/battery/battery_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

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
