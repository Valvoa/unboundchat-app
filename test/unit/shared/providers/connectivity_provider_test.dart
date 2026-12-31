// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:connectivity_plus/connectivity_plus.dart';
// ignore: depend_on_referenced_packages
import 'package:connectivity_plus_platform_interface/connectivity_plus_platform_interface.dart';
// ignore: depend_on_referenced_packages
import 'package:connectivity_plus_platform_interface/method_channel_connectivity.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
// ignore: depend_on_referenced_packages
import 'package:nm/nm.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/shared/providers/connectivity_monitor.dart';
import 'package:unboundchat/services/sync/supabase_connectivity_service.dart';
import '../../../helpers/controlled_deadline_clock.dart';
import '../../../helpers/service_failure_logs.dart';

class _Connectivity extends Fake implements SupabaseConnectivityService {}

class _NetworkManagerClient extends Fake implements NetworkManagerClient {
  // Created per attempt, like the real async connect(): the attempt's future
  // belongs to the caller's zone, and Dart reports a future's error in its own
  // error zone.
  late Completer<void> connection;
  int connectCalls = 0;
  int closeCalls = 0;

  @override
  Future<void> connect() {
    connectCalls++;
    connection = Completer<void>();
    return connection.future;
  }

  @override
  NetworkManagerConnectivityState get connectivity =>
      NetworkManagerConnectivityState.full;

  @override
  String get primaryConnectionType => '802-3-ethernet';

  @override
  Stream<List<String>> get propertiesChanged => const Stream.empty();

  /// When set, close() completes only when the test completes it. The plugin
  /// does not await its client shutdown.
  Completer<void>? shutdown;

  @override
  Future<void> close() async {
    closeCalls++;
    await shutdown?.future;
  }
}

/// Like nm's connect() with no system D-Bus: one unawaited failure leaks into
/// the calling zone, and the connection never completes.
class _LeakingNetworkManagerClient extends _NetworkManagerClient {
  @override
  Future<void> connect() {
    connectCalls++;
    unawaited(Future<void>.error(StateError('private-dbus-leak')));
    return Completer<void>().future;
  }
}

/// Subscribes in a zone that records errors no owner handled, against a Linux
/// plugin that hands out [clients] in order.
ProviderContainer _linuxContainer(
  List<_NetworkManagerClient> clients,
  List<Object> uncaught,
  void Function(ProviderContainer container) subscribe,
) {
  final previousPlatform = ConnectivityPlatform.instance;
  addTearDown(() => ConnectivityPlatform.instance = previousPlatform);
  late final ProviderContainer container;
  runZonedGuarded(() {
    final remaining = clients.iterator;
    ConnectivityPlatform.instance = ConnectivityPlusLinuxPlugin()
      ..createClient = () {
        if (!remaining.moveNext()) throw StateError('Unexpected Linux client');
        return remaining.current;
      };
    container = ProviderContainer();
    subscribe(container);
  }, (error, _) => uncaught.add(error));
  addTearDown(container.dispose);
  return container;
}

int _streamFailures(List<String> logs) => logs
    .where((line) => line.contains('event=api.connectivity_stream.failed'))
    .length;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  testWidgets(
    'Linux listener connection failure is diagnosed while snapshot recovers',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final previousPlatform = ConnectivityPlatform.instance;
      addTearDown(() => ConnectivityPlatform.instance = previousPlatform);

      late final _NetworkManagerClient listener;
      late final _NetworkManagerClient snapshot;
      late final ProviderContainer container;
      final uncaught = <Object>[];
      runZonedGuarded(() {
        listener = _NetworkManagerClient();
        snapshot = _NetworkManagerClient();
        final clients = [listener, snapshot].iterator;
        ConnectivityPlatform.instance = ConnectivityPlusLinuxPlugin()
          ..createClient = () {
            if (!clients.moveNext()) {
              throw StateError('Unexpected Linux client');
            }
            return clients.current;
          };
        container = ProviderContainer();
        container.listen(connectivityStreamProvider, (_, _) {});
      }, (error, _) => uncaught.add(error));
      addTearDown(container.dispose);
      await tester.pump();
      expect(listener.connectCalls, 1);
      expect(snapshot.connectCalls, 1);

      const sentinel = 'private-connectivity-listener-failure';
      listener.connection.completeError(StateError(sentinel));
      await tester.pump();
      snapshot.connection.complete();
      await tester.pump();

      expect(snapshot.closeCalls, 1);
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
      expect(logs.join('\n'), isNot(contains(sentinel)));
      expect(
        (
          uncaught: uncaught.length,
          diagnostics: logs
              .where(
                (line) => line.contains('event=api.connectivity_stream.failed'),
              )
              .length,
        ),
        (uncaught: 0, diagnostics: 1),
        reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
      );
    },
  );

  testWidgets(
    'a connected Linux listener and snapshot report online without failures',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final listener = _NetworkManagerClient();
      final snapshot = _NetworkManagerClient();
      final uncaught = <Object>[];
      final container = _linuxContainer(
        [listener, snapshot],
        uncaught,
        (container) => container.listen(connectivityStreamProvider, (_, _) {}),
      );
      await tester.pump();
      expect(listener.connectCalls, 1);
      expect(snapshot.connectCalls, 1);

      listener.connection.complete();
      snapshot.connection.complete();
      await tester.pump();

      expect(
        container.read(platformConnectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
      expect(snapshot.closeCalls, 1);
      expect(listener.closeCalls, 0);
      container.dispose();
      await tester.pump();
      expect(listener.closeCalls, 1);
      expect(
        (uncaught: uncaught.length, diagnostics: _streamFailures(logs)),
        (uncaught: 0, diagnostics: 0),
        reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
      );
    },
  );

  testWidgets(
    'a stopped Linux listener failure is diagnosed without reaching its replacement',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final retired = _NetworkManagerClient();
      final replacement = _NetworkManagerClient();
      final uncaught = <Object>[];
      final states = <AsyncValue<NetworkStatus>>[];
      final container = _linuxContainer(
        [retired, replacement],
        uncaught,
        (container) => container.listen(
          platformConnectivityStreamProvider,
          (_, next) => states.add(next),
        ),
      );
      await tester.pump();
      expect(retired.connectCalls, 1);

      container.invalidate(platformConnectivityStreamProvider);
      expect(retired.closeCalls, 1);
      // Fires the provider refresh the invalidation scheduled.
      await tester.pump(Duration.zero);
      expect(replacement.connectCalls, 1);

      const sentinel = 'private-retired-listener-failure';
      retired.connection.completeError(StateError(sentinel));
      await tester.pump();
      replacement.connection.complete();
      await tester.pump();

      expect(states.where((state) => state.hasError), isEmpty);
      expect(
        container.read(platformConnectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
      expect(logs.join('\n'), isNot(contains(sentinel)));
      expect(
        (uncaught: uncaught.length, diagnostics: _streamFailures(logs)),
        (uncaught: 0, diagnostics: 1),
        reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
      );
    },
  );

  testWidgets(
    'a Linux snapshot whose connect leaks a failure and hangs fails at once in its own zone',
    (tester) async {
      final client = _LeakingNetworkManagerClient();
      final uncaught = <Object>[];
      Object? failure;
      _linuxContainer([client], uncaught, (container) {
        container
            .read(connectivityCheckProvider)()
            .then(
              (_) {},
              onError: (Object error) {
                failure = error;
              },
            );
      });
      await tester.pump();

      expect(client.connectCalls, 1);
      expect(
        (uncaught: uncaught.length, failed: failure is StateError),
        (uncaught: 0, failed: true),
        reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
      );
    },
  );

  testWidgets(
    'a monitor logs each leaked Linux snapshot failure once and never reports online',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final clients = [
        _LeakingNetworkManagerClient(),
        _LeakingNetworkManagerClient(),
      ];
      final uncaught = <Object>[];
      final statuses = <NetworkStatus>[];
      late final ConnectivityMonitor monitor;
      _linuxContainer(clients, uncaught, (container) {
        monitor = ConnectivityMonitor(
          container.read(connectivityCheckProvider),
        );
        monitor.stream.listen(statuses.add);
      });
      int probeFailures() => logs
          .where((line) => line.contains('event=api.connectivity_probe.failed'))
          .length;

      await tester.pump();
      expect(
        (connects: clients.first.connectCalls, failures: probeFailures()),
        (connects: 1, failures: 1),
      );
      await tester.pump(ConnectivityMonitor.retryInterval);
      expect(
        (connects: clients.last.connectCalls, failures: probeFailures()),
        (connects: 1, failures: 2),
      );
      expect(statuses, isNot(contains(NetworkStatus.online)));
      expect(logs.join('\n'), isNot(contains('private-dbus-leak')));
      expect(
        uncaught,
        isEmpty,
        reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
      );
      monitor.dispose();
      await tester.pump();
    },
  );

  group('platform stream failure ownership', () {
    testWidgets(
      'a captured Linux listener failure is not restarted while its client shuts down; snapshots recover',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final listener = _NetworkManagerClient()..shutdown = Completer<void>();
        final startup = _NetworkManagerClient();
        final poll = _NetworkManagerClient();
        final uncaught = <Object>[];
        final container = _linuxContainer(
          [listener, startup, poll],
          uncaught,
          (container) =>
              container.listen(connectivityStreamProvider, (_, _) {}),
        );
        await tester.pump();
        expect((listener.connectCalls, startup.connectCalls), (1, 1));

        const sentinel = 'private-captured-listener-exception';
        // Without a startup snapshot, only the monitor's polling can recover.
        startup.connection.completeError(StateError('private-startup-probe'));
        // An Exception, which Riverpod's default retry would restart.
        listener.connection.completeError(Exception(sentinel));
        await tester.pump();
        // Past Riverpod's first default retry delay.
        await tester.pump(const Duration(seconds: 1));

        final failed = container.read(platformConnectivityStreamProvider);
        expect(
          (
            listens: listener.connectCalls,
            closes: listener.closeCalls,
            retrying: failed.isLoading,
          ),
          (listens: 1, closes: 0, retrying: false),
          reason:
              'A restart would reuse the client the plugin is still closing.',
        );
        expect(failed.hasError, isTrue);

        await tester.pump(ConnectivityMonitor.retryInterval);
        expect(poll.connectCalls, 1);
        poll.connection.complete();
        await tester.pump();
        expect(
          container.read(connectivityStreamProvider).asData?.value,
          NetworkStatus.online,
        );
        expect(poll.closeCalls, 1);

        // Longer than Riverpod's whole default retry schedule.
        await tester.pump(const Duration(minutes: 2));
        container.dispose();
        await tester.pump();
        expect(
          (listens: listener.connectCalls, closes: listener.closeCalls),
          (listens: 1, closes: 1),
        );
        listener.shutdown!.complete();
        await tester.pump();
        expect(listener.connectCalls, 1);
        expect(logs.join('\n'), isNot(contains(sentinel)));
        expect(
          (uncaught: uncaught.length, diagnostics: _streamFailures(logs)),
          (uncaught: 0, diagnostics: 1),
          reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
        );
      },
    );

    testWidgets(
      'a captured Linux listener failure is reported once when its paused subscription is disposed',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final listener = _NetworkManagerClient();
        final uncaught = <Object>[];
        late final ProviderSubscription<AsyncValue<NetworkStatus>> dependent;
        final container = _linuxContainer([listener], uncaught, (container) {
          dependent = container.listen(
            platformConnectivityStreamProvider,
            (_, _) {},
          );
        });
        await tester.pump();
        expect(listener.connectCalls, 1);

        // The last dependent leaves: Riverpod pauses the stream subscription,
        // and a failure that arrives now waits for a resume.
        dependent.close();
        const sentinel = 'private-paused-listener-failure';
        listener.connection.completeError(Exception(sentinel));
        await tester.pump();
        expect(listener.closeCalls, 0);

        // Invalidated before anything resumes it: cancelling drops that event.
        container.invalidate(platformConnectivityStreamProvider);
        await tester.pump();
        expect(
          (listens: listener.connectCalls, closes: listener.closeCalls),
          (listens: 1, closes: 1),
        );
        expect(logs.join('\n'), isNot(contains(sentinel)));
        expect(
          (uncaught: uncaught.length, diagnostics: _streamFailures(logs)),
          (uncaught: 0, diagnostics: 1),
          reason: 'Captured error types: ${uncaught.map((e) => e.runtimeType)}',
        );
      },
    );

    testWidgets(
      'an ordinary platform stream failure is reported once and keeps the default retry',
      (tester) async {
        final logs = captureServiceFailureLogs();
        final previousPlatform = ConnectivityPlatform.instance;
        addTearDown(() => ConnectivityPlatform.instance = previousPlatform);
        final platform = MethodChannelConnectivity();
        ConnectivityPlatform.instance = platform;
        final messenger = tester.binding.defaultBinaryMessenger;
        addTearDown(
          () => messenger.setMockStreamHandler(platform.eventChannel, null),
        );
        var listens = 0;
        messenger.setMockStreamHandler(
          platform.eventChannel,
          MockStreamHandler.inline(
            onListen: (_, events) {
              if (++listens == 1) {
                events.error(code: 'connectivity_unavailable');
              } else {
                events.success(<String>['wifi']);
              }
            },
          ),
        );
        final container = ProviderContainer();
        addTearDown(container.dispose);
        container.listen(platformConnectivityStreamProvider, (_, _) {});
        await tester.pump();
        expect(listens, 1);
        final failed = container.read(platformConnectivityStreamProvider);
        expect((failed.hasError, failed.isLoading), (true, true));

        // Riverpod's first default retry delay is 200 ms.
        await tester.pump(const Duration(milliseconds: 200));
        await tester.pump();
        expect(listens, 2);
        expect(
          container.read(platformConnectivityStreamProvider).asData?.value,
          NetworkStatus.online,
        );
        expect(_streamFailures(logs), 1);
      },
    );
  });

  testWidgets('successful traffic overrides stuck offline snapshots', (
    tester,
  ) async {
    final logs = captureServiceFailureLogs();
    final monitor = ConnectivityMonitor(() async => NetworkStatus.offline);
    final statuses = <NetworkStatus>[];
    final sub = monitor.stream.listen(statuses.add);
    await tester.pump();
    expect(statuses.last, NetworkStatus.offline);
    ConnectivityMonitor.reportTrafficSuccess();
    await tester.pump();
    expect(statuses.last, NetworkStatus.online);
    monitor.observe(NetworkStatus.offline);
    await monitor.refresh('send');
    await tester.pump();
    expect(statuses.last, NetworkStatus.online);
    await tester.pump(ConnectivityMonitor.trafficValidity);
    expect(statuses.last, NetworkStatus.offline);
    expect(
      logs.any(
        (line) =>
            line.contains('event=api.connectivity_offline.ok') &&
            line.contains('source=traffic'),
      ),
      isTrue,
    );
    monitor.dispose();
    unawaited(sub.cancel());
    await tester.pump();
  });

  group('failed snapshot back-off', () {
    // Every probe throws, as on a Linux host whose NetworkManager request
    // fails. Leaves the monitor backed off after ten minutes of fake time.
    Future<({ConnectivityMonitor monitor, int Function() checks})> backedOff(
      WidgetTester tester,
    ) async {
      captureServiceFailureLogs();
      var checks = 0;
      final monitor = ConnectivityMonitor(() async {
        checks++;
        throw StateError('network manager unavailable');
      });
      addTearDown(monitor.dispose);
      await tester.pump();
      expect(checks, 1);
      await tester.pump(const Duration(minutes: 10));
      return (monitor: monitor, checks: () => checks);
    }

    testWidgets('repeated failed snapshots slow the retry down', (
      tester,
    ) async {
      final (:monitor, :checks) = await backedOff(tester);
      // The first failures still retry every three seconds.
      expect(checks(), greaterThanOrEqualTo(4));
      expect(checks(), lessThanOrEqualTo(15));
      monitor.dispose();
      await tester.pump();
    });

    testWidgets('a platform stream event restores the three second retry', (
      tester,
    ) async {
      final (:monitor, :checks) = await backedOff(tester);
      final backedOffChecks = checks();
      await tester.pump(ConnectivityMonitor.retryInterval);
      expect(checks(), backedOffChecks);

      monitor.observe(NetworkStatus.offline);
      await tester.pump(
        ConnectivityMonitor.retryInterval - const Duration(milliseconds: 1),
      );
      expect(checks(), backedOffChecks);
      await tester.pump(const Duration(milliseconds: 1));
      expect(checks(), backedOffChecks + 1);
      monitor.dispose();
      await tester.pump();
    });

    testWidgets('an app resume restores the three second retry', (
      tester,
    ) async {
      final (:monitor, :checks) = await backedOff(tester);
      final backedOffChecks = checks();

      monitor.didChangeAppLifecycleState(AppLifecycleState.resumed);
      await tester.pump();
      expect(checks(), backedOffChecks + 1);
      await tester.pump(ConnectivityMonitor.retryInterval);
      expect(checks(), backedOffChecks + 2);
      monitor.dispose();
      await tester.pump();
    });

    testWidgets('offline snapshots that succeed keep the three second retry', (
      tester,
    ) async {
      var checks = 0;
      final monitor = ConnectivityMonitor(() async {
        checks++;
        return NetworkStatus.offline;
      });
      addTearDown(monitor.dispose);
      await tester.pump();
      await tester.pump(const Duration(minutes: 1));
      expect(checks, 21);
      monitor.dispose();
      await tester.pump();
    });
  });

  testWidgets('late offline snapshot cannot erase successful traffic', (
    tester,
  ) async {
    final snapshot = Completer<NetworkStatus>();
    final monitor = ConnectivityMonitor(() => snapshot.future);
    final statuses = <NetworkStatus>[];
    final sub = monitor.stream.listen(statuses.add);
    await tester.pump();
    monitor.observe(NetworkStatus.offline);
    ConnectivityMonitor.reportTrafficSuccess();
    snapshot.complete(NetworkStatus.offline);
    await tester.pump();
    expect(statuses.last, NetworkStatus.online);
    monitor.dispose();
    unawaited(sub.cancel());
    await tester.pump();
  });

  testWidgets(
    'dispose synchronously cancels the in-flight startup probe timer',
    (tester) async {
      final timers = <Timer>[];
      await runZoned(
        () async {
          var checks = 0;
          final snapshot = Completer<NetworkStatus>();
          final monitor = ConnectivityMonitor(() {
            checks++;
            return snapshot.future;
          });
          await tester.pump();
          expect(checks, 1);
          expect(timers.where((timer) => timer.isActive), hasLength(1));

          monitor.dispose();
          // No pump or microtask flush: disposal must release the deadline now.
          expect(timers.where((timer) => timer.isActive), isEmpty);
          unawaited(monitor.refresh('send'));
          monitor.didChangeAppLifecycleState(AppLifecycleState.resumed);
          snapshot.complete(NetworkStatus.offline);
          await tester.pump(const Duration(seconds: 10));
          expect(checks, 1);
          expect(timers.where((timer) => timer.isActive), isEmpty);
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final timer = parent.createTimer(zone, duration, callback);
            timers.add(timer);
            return timer;
          },
        ),
      );
    },
  );

  testWidgets('dispose before the startup microtask prevents every check', (
    tester,
  ) async {
    var checks = 0;
    final monitor = ConnectivityMonitor(() async {
      checks++;
      return NetworkStatus.offline;
    });
    monitor.dispose();
    monitor.dispose();
    await monitor.refresh('send');
    await tester.pump(const Duration(seconds: 10));
    expect(checks, 0);
  });

  testWidgets(
    'dispose cancels offline retries and consumes late probe errors',
    (tester) async {
      final logs = captureServiceFailureLogs();
      final snapshot = Completer<NetworkStatus>();
      var checks = 0;
      final monitor = ConnectivityMonitor(() {
        checks++;
        return snapshot.future;
      });
      await tester.pump();
      monitor.observe(NetworkStatus.offline);
      monitor.dispose();
      monitor.dispose();
      snapshot.completeError(StateError('retired-probe'));
      await tester.pump(const Duration(seconds: 10));
      expect(checks, 1);
      expect(logs.where((line) => line.contains('probe.failed')), isEmpty);
    },
  );

  testWidgets(
    'a hung probe is diagnosed and recovery takes at most five seconds',
    (tester) async {
      final logs = captureServiceFailureLogs();
      var checks = 0;
      final monitor = ConnectivityMonitor(() {
        checks++;
        return checks == 1
            ? Completer<NetworkStatus>().future
            : Future.value(NetworkStatus.online);
      });
      final statuses = <NetworkStatus>[];
      final subscription = monitor.stream.listen(statuses.add);
      await tester.pump();
      monitor.observe(NetworkStatus.offline);
      await tester.pump(ConnectivityMonitor.probeTimeout);
      expect(
        logs.any(
          (line) =>
              line.contains('event=performance.bounded_operation.timed_out') &&
              line.contains('boundedEvent=api_connectivity_probe_failed'),
        ),
        isTrue,
      );
      await tester.pump(ConnectivityMonitor.retryInterval);
      expect(checks, 2);
      expect(statuses, [NetworkStatus.offline, NetworkStatus.online]);
      monitor.dispose();
      unawaited(subscription.cancel());
      await tester.pump();
    },
  );

  Future<void> advanceToRetry(
    ControlledDeadlineClock clock,
    ProviderContainer container,
    int Function() probeCount,
  ) async {
    const tick = Duration(milliseconds: 1);
    final initialChecks = probeCount();
    expect(ConnectivityMonitor.retryInterval, const Duration(seconds: 3));
    clock.elapse(ConnectivityMonitor.retryInterval - tick);
    await Future<void>.delayed(Duration.zero);
    expect(probeCount(), initialChecks);
    expect(
      container.read(connectivityStreamProvider).asData?.value,
      NetworkStatus.offline,
    );
    clock.elapse(tick);
    await Future<void>.delayed(Duration.zero);
    expect(probeCount(), initialChecks + 1);
    expect(
      container.read(connectivityStreamProvider).asData?.value,
      NetworkStatus.online,
    );
    // Keep the original observation window after the retry fires.
    clock.elapse(const Duration(milliseconds: 100));
    await Future<void>.delayed(Duration.zero);
    expect(probeCount(), initialChecks + 1);
  }

  for (final platformStatus in [NetworkStatus.offline]) {
    test(
      'offline snapshot recovers without a platform event: $platformStatus',
      () async {
        final clock = ControlledDeadlineClock();
        await clock.run(() async {
          final logs = captureServiceFailureLogs();
          var checks = 0;
          final container = ProviderContainer(
            overrides: [
              platformConnectivityStreamProvider.overrideWith(
                (_) => Stream.value(platformStatus),
              ),
              connectivityCheckProvider.overrideWithValue(() async {
                checks++;
                return checks == 1
                    ? NetworkStatus.offline
                    : NetworkStatus.online;
              }),
            ],
          );
          addTearDown(container.dispose);
          final sub = container.listen(connectivityStreamProvider, (_, _) {});
          addTearDown(sub.close);
          await Future<void>.delayed(Duration.zero);
          expect(
            container.read(connectivityStreamProvider).asData?.value,
            NetworkStatus.offline,
          );
          await advanceToRetry(clock, container, () => checks);
          expect(
            container.read(connectivityStreamProvider).asData?.value,
            NetworkStatus.online,
          );
          expect(checks, greaterThanOrEqualTo(2));
          expect(
            logs.any(
              (line) =>
                  line.contains('event=api.connectivity_offline.degraded') &&
                  line.contains(
                    'source=${platformStatus == NetworkStatus.offline ? 'platform_stream' : 'startup'}',
                  ),
            ),
            isTrue,
          );
          expect(
            logs.any(
              (line) =>
                  line.contains('event=api.connectivity_offline.ok') &&
                  line.contains('source=offline_timer') &&
                  line.contains('durationMs='),
            ),
            isTrue,
          );
        });
      },
    );
  }
  test('connected platform recovers after one failed snapshot', () async {
    final clock = ControlledDeadlineClock();
    await clock.run(() async {
      var checks = 0;
      final container = ProviderContainer(
        overrides: [
          platformConnectivityStreamProvider.overrideWith(
            (_) => Stream.value(NetworkStatus.online),
          ),
          connectivityCheckProvider.overrideWithValue(() async {
            checks++;
            return checks == 2 ? NetworkStatus.offline : NetworkStatus.online;
          }),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(connectivityStreamProvider, (_, _) {});
      addTearDown(sub.close);
      await Future<void>.delayed(Duration.zero);
      await container.read(connectivityMonitorProvider).refresh('send');
      await Future<void>.delayed(Duration.zero);
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.offline,
      );
      await advanceToRetry(clock, container, () => checks);
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
      expect(checks, 3);
    });
  });

  test(
    'failed snapshot is diagnosed and a send triggers a fresh check',
    () async {
      final logs = captureServiceFailureLogs();
      var checks = 0;
      final container = ProviderContainer(
        overrides: [
          platformConnectivityStreamProvider.overrideWith(
            (_) => Stream.value(NetworkStatus.offline),
          ),
          connectivityCheckProvider.overrideWithValue(() async {
            if (++checks == 1) throw StateError('private-failure-content');
            return NetworkStatus.online;
          }),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(connectivityStreamProvider, (_, _) {});
      addTearDown(sub.close);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.offline,
      );
      container.read(connectivityRefreshProvider)();
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
      expect(
        logs.any(
          (line) => line.contains('event=api.connectivity_probe.failed'),
        ),
        isTrue,
      );
      expect(logs.join(), isNot(contains('private-failure-content')));
    },
  );

  test(
    'a late snapshot cannot overwrite a newer platform observation',
    () async {
      final platform = StreamController<NetworkStatus>();
      final snapshot = Completer<NetworkStatus>();
      addTearDown(platform.close);
      final container = ProviderContainer(
        overrides: [
          platformConnectivityStreamProvider.overrideWith(
            (_) => platform.stream,
          ),
          connectivityCheckProvider.overrideWithValue(() => snapshot.future),
        ],
      );
      addTearDown(container.dispose);
      final sub = container.listen(connectivityStreamProvider, (_, _) {});
      addTearDown(sub.close);
      platform.add(NetworkStatus.online);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      snapshot.complete(NetworkStatus.offline);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(
        container.read(connectivityStreamProvider).asData?.value,
        NetworkStatus.online,
      );
    },
  );

  testWidgets('disposing the owner cancels a pending probe deadline', (
    tester,
  ) async {
    final container = ProviderContainer(
      overrides: [
        platformConnectivityStreamProvider.overrideWith(
          (_) => const Stream.empty(),
        ),
        connectivityCheckProvider.overrideWithValue(
          () => Completer<NetworkStatus>().future,
        ),
      ],
    );
    container.listen(connectivityStreamProvider, (_, _) {});
    await tester.pump();
    container.dispose();
    await tester.pump();
  });

  test('resume probes without a platform event', () async {
    var connected = false;
    final container = ProviderContainer(
      overrides: [
        platformConnectivityStreamProvider.overrideWith(
          (_) => Stream.value(NetworkStatus.offline),
        ),
        connectivityCheckProvider.overrideWithValue(
          () async => connected ? NetworkStatus.online : NetworkStatus.offline,
        ),
      ],
    );
    addTearDown(container.dispose);
    final sub = container.listen(connectivityStreamProvider, (_, _) {});
    addTearDown(sub.close);
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      container.read(connectivityStreamProvider).asData?.value,
      NetworkStatus.offline,
    );
    WidgetsBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.paused,
    );
    connected = true;
    WidgetsBinding.instance.handleAppLifecycleStateChanged(
      AppLifecycleState.resumed,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(
      container.read(connectivityStreamProvider).asData?.value,
      NetworkStatus.online,
    );
  });

  test(
    'a failed connectivity source logs and keeps the unknown state',
    () async {
      final failureLogs = captureServiceFailureLogs();
      final container = ProviderContainer(
        overrides: [
          connectivityStreamProvider.overrideWith(
            (_) => Stream.error(StateError('private-failure-content')),
          ),
          supabaseConnectivityProvider.overrideWithValue(_Connectivity()),
        ],
      );
      addTearDown(container.dispose);
      final listener = container.listen(networkStatusProvider, (_, _) {});
      addTearDown(listener.close);
      await expectLater(
        container.read(connectivityStreamProvider.future),
        throwsStateError,
      );
      expect(container.read(networkStatusProvider), NetworkStatus.unknown);
      expectServiceFailureLog(
        failureLogs,
        event: 'api.provider.failed',
        source: 'connectivity_provider',
      );
    },
  );
}
