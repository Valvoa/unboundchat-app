// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/interaction_budgets.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/e2e/data/agent_profile_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_runtime_provider.dart';
import 'package:unboundchat/features/e2e/data/e2e_gateway_providers.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  testWidgets(
    'slow enrollment probe retains completion-driven recovery and runtime evidence',
    (tester) async {
      final first = Completer<void>();
      var calls = 0;
      final container = ProviderContainer(
        overrides: [
          agentReachabilityProbeProvider.overrideWithValue((_) async {
            if (++calls == 1) return first.future;
            throw StateError('transport_pending');
          }),
        ],
      );
      addTearDown(container.dispose);
      final state = await _pinEnrollment(tester);
      await _enroll(container, state);
      final status = agentReachabilityProvider('gw-vector');
      final sub = container.listen(status, (_, _) {});
      addTearDown(sub.close);
      await tester.pump();
      await tester.pump(const Duration(seconds: 9));
      expect(calls, 1);
      first.completeError(StateError('admission_failed'));
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
      await tester.pump();
      expect(calls, 2, reason: 'A busy probe must not spend all retry slots');
      final evidence = container.read(hermesRuntimeConnectivityProvider);
      evidence.observe('gw-vector', true);
      await tester.pump();
      expect(container.read(status).asData?.value, isTrue);
      evidence.observe('another-binding', false);
      await tester.pump();
      expect(container.read(status).asData?.value, isTrue);
      evidence.observe('gw-vector', false);
      await tester.pump();
      expect(container.read(status).asData?.value, isFalse);
      evidence.observe('gw-vector', null);
      await tester.pump();
      expect(container.read(status).asData?.value, isNull);
      expect(
        (await container.read(hermesE2eGatewayStoreProvider).gateways()).keys,
        contains('gw-vector'),
        reason: 'Connectivity cannot erase authority',
      );
      sub.close();
      container.dispose();
    },
  );

  testWidgets('new runtime failure fences an older successful probe', (
    tester,
  ) async {
    final first = Completer<void>();
    final container = ProviderContainer(
      overrides: [
        agentReachabilityProbeProvider.overrideWithValue((_) => first.future),
      ],
    );
    addTearDown(container.dispose);
    final status = agentReachabilityProvider('gw-vector');
    final sub = container.listen(status, (_, _) {});
    addTearDown(sub.close);
    await tester.pump();
    container
        .read(hermesRuntimeConnectivityProvider)
        .observe('gw-vector', false);
    await tester.pump();
    first.complete();
    await tester.pump();
    expect(container.read(status).asData?.value, isFalse);
    sub.close();
    container.dispose();
  });

  for (final reachable in [false, true]) {
    testWidgets(
      'repeated runtime evidence $reachable supersedes a newer probe',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var probeReachable = true;
        final container = ProviderContainer(
          overrides: [
            agentReachabilityProbeProvider.overrideWithValue((_) async {
              if (!probeReachable) throw StateError('transport_pending');
            }),
          ],
        );
        addTearDown(container.dispose);
        final status = agentReachabilityProvider('existing-binding');
        final sub = container.listen(status, (_, _) {});
        addTearDown(sub.close);
        await tester.pump();
        final evidence = container.read(hermesRuntimeConnectivityProvider);
        evidence.observe('existing-binding', reachable);
        await tester.pump();
        expect(container.read(status).asData?.value, reachable);

        probeReachable = !reachable;
        await container
            .read(agentReachabilityControllerProvider('existing-binding'))
            .refresh();
        await tester.pump();
        expect(container.read(status).asData?.value, !reachable);

        evidence.observe('existing-binding', reachable);
        await tester.pump();
        expect(container.read(status).asData?.value, reachable);
        expect(
          logs.where((line) => line.contains('operation=runtime_connectivity')),
          hasLength(2),
        );
        sub.close();
        container.dispose();
      },
    );
  }

  testWidgets('ordinary failing refresh probes exactly once', (tester) async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var connected = true, calls = 0;
    final container = ProviderContainer(
      overrides: [
        agentReachabilityProbeProvider.overrideWithValue((_) async {
          calls++;
          if (!connected) throw StateError('PRIVATE_CANARY');
        }),
      ],
    );
    addTearDown(container.dispose);
    final status = agentReachabilityProvider('existing-binding');
    final subscription = container.listen(status, (_, _) {});
    addTearDown(subscription.close);
    await tester.pump();
    expect(calls, 1);
    expect(container.read(status).asData?.value, isTrue);
    connected = false;
    await container
        .read(agentReachabilityControllerProvider('existing-binding'))
        .refresh();
    await tester.pump();
    await tester.pump(const Duration(seconds: 8));
    await tester.pump();
    expect(calls, 2);
    await tester.pump(InteractionBudgets.hermesRead * 2);
    await tester.pump();
    expect(calls, 2, reason: 'Ordinary failures do not start idle polling');
    expect(container.read(status).asData?.value, isFalse);
    expect(
      logs.join('\n'),
      allOf(
        contains('event=api.hermes_connect.degraded'),
        contains('operation=agent_reachability'),
        contains('errorRuntimeType=StateError'),
        contains('errorCode=async_read_failed'),
        isNot(contains('PRIVATE_CANARY')),
      ),
    );
    subscription.close();
    container.dispose();
  });

  testWidgets(
    'initial enrollment retry stays checking and connects by three seconds',
    (tester) async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var calls = 0, offline = false;
      final observations = <bool?>[];
      final container = ProviderContainer(
        overrides: [
          agentReachabilityProbeProvider.overrideWithValue((_) async {
            if (++calls <= 3 || offline) {
              throw StateError('transient_enrollment');
            }
          }),
        ],
      );
      addTearDown(container.dispose);
      final state = await _pinEnrollment(tester);
      await _enroll(container, state);
      final status = agentReachabilityProvider('gw-vector');
      final sub = container.listen(status, (_, next) {
        if (next.hasValue) observations.add(next.asData?.value);
      });
      addTearDown(sub.close);
      await tester.pump();
      expect(container.read(status).isLoading, isTrue);
      for (var second = 0; second < 3; second++) {
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
      }
      expect(container.read(status).asData?.value, isTrue);
      expect(observations, [true]);
      expect(calls, 4);
      expect(
        logs.join('\n'),
        allOf(
          contains('event=api.hermes_connect.degraded'),
          contains('mode=enrollment_recovery'),
          contains('errorRuntimeType=StateError'),
          contains('errorCode=async_read_failed'),
          contains('state=ok'),
        ),
      );
      offline = true;
      await container
          .read(agentReachabilityControllerProvider('gw-vector'))
          .refresh();
      await tester.pump(const Duration(seconds: 8));
      await tester.pump();
      expect(calls, 5, reason: 'Success ends the enrollment burst');
      expect(container.read(status).asData?.value, isFalse);
      expect(logs.join('\n'), contains('mode=on_demand'));
      sub.close();
      container.dispose();
    },
  );

  for (final age in [59, 60]) {
    testWidgets('enrollment retry window is bounded at age $age seconds', (
      tester,
    ) async {
      var calls = 0;
      final container = ProviderContainer(
        overrides: [
          agentReachabilityProbeProvider.overrideWithValue((_) async {
            calls++;
            throw StateError('offline');
          }),
        ],
      );
      addTearDown(container.dispose);
      final state = await _pinEnrollment(tester);
      await _enroll(container, state);
      await tester.pump(Duration(seconds: age));
      // An ordinary list/route commit cannot renew the original window.
      await _enroll(container, state);
      final status = agentReachabilityProvider('gw-vector');
      final sub = container.listen(status, (_, _) {});
      addTearDown(sub.close);
      await tester.pump();
      expect(container.read(status).isLoading, age < 60);
      for (var second = 0; second < 8; second++) {
        await tester.pump(const Duration(seconds: 1));
        await tester.pump();
      }
      expect(calls, 1, reason: 'No short retry after the enrollment window');
      expect(container.read(status).asData?.value, isFalse);
      sub.close();
      container.dispose();
    });
  }

  testWidgets('enrollment recovery belongs to one binding and partition', (
    tester,
  ) async {
    final container = ProviderContainer();
    addTearDown(container.dispose);
    final state = await _pinEnrollment(tester);
    await _enroll(container, state);
    final enrollments = container.read(recentAgentEnrollmentsProvider);
    expect(enrollments.isPending('gw-vector'), isTrue);
    expect(enrollments.isPending('another-binding'), isFalse);
    container
        .read(localDataIdentityProvider.notifier)
        .setForTesting(LocalDataIdentity.authenticated('another-account'));
    expect(
      container.read(recentAgentEnrollmentsProvider).isPending('gw-vector'),
      isFalse,
    );
    expect(enrollments.isPending('gw-vector'), isFalse);
    container.dispose();
  });

  testWidgets('reachability probes immediately without assuming success', (
    tester,
  ) async {
    final reply = Completer<void>();
    var calls = 0;
    final container = ProviderContainer(
      overrides: [
        agentReachabilityProbeProvider.overrideWithValue((_) {
          calls++;
          return reply.future;
        }),
      ],
    );
    addTearDown(container.dispose);
    final status = agentReachabilityProvider('test-gateway');
    final subscription = container.listen(status, (_, _) {});
    addTearDown(subscription.close);
    await tester.pump();
    expect(calls, 1);
    expect(container.read(status).asData?.value, isNull);
    await container
        .read(agentReachabilityControllerProvider('test-gateway'))
        .refresh();
    expect(calls, 1, reason: 'Manual refresh shares the in-flight probe');
    reply.complete();
    await tester.pump();
    expect(container.read(status).asData?.value, isTrue);
    await tester.pump(InteractionBudgets.hermesRead * 100);
    expect(calls, 1, reason: 'Verified idle state does not need polling');
    await container
        .read(agentReachabilityControllerProvider('test-gateway'))
        .refresh();
    expect(calls, 2, reason: 'Explicit refresh still checks reachability');
    subscription.close();
    container.dispose();
  });

  for (final timeout in [false, true]) {
    testWidgets(
      'reachability ${timeout ? 'timeout' : 'error'} logs and recovers',
      (tester) async {
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var failed = true, calls = 0;
        final stalled = Completer<void>();
        final container = ProviderContainer(
          overrides: [
            agentReachabilityProbeProvider.overrideWithValue((_) async {
              calls++;
              if (!failed) return;
              if (timeout) return stalled.future;
              throw StateError('PRIVATE_CANARY');
            }),
          ],
        );
        addTearDown(container.dispose);
        final status = agentReachabilityProvider('test-gateway');
        final subscription = container.listen(status, (_, _) {});
        addTearDown(subscription.close);
        await tester.pump(InteractionBudgets.hermesRead);
        await tester.pump();
        if (timeout) {
          await tester.pump(InteractionBudgets.hermesRead);
          await tester.pump();
        }
        expect(
          container.read(status).asData?.value,
          timeout ? isNull : isFalse,
        );
        expect(logs.join('\n'), contains('operation=agent_reachability'));
        expect(
          logs.join('\n'),
          contains(
            timeout ? 'causeType=TimeoutException' : 'causeType=StateError',
          ),
        );
        expect(
          logs.join('\n'),
          contains(
            timeout
                ? 'errorCode=provider_timeout'
                : 'errorCode=async_read_failed',
          ),
        );
        expect(
          logs.join('\n'),
          contains(timeout ? 'state=timed_out' : 'state=degraded'),
        );
        expect(logs.join('\n'), isNot(contains('PRIVATE_CANARY')));
        failed = false;
        // Let timed-out underlying work settle before the next read.
        if (timeout) {
          await tester.pump(InteractionBudgets.hermesRead * 2);
          await container
              .read(agentReachabilityControllerProvider('test-gateway'))
              .refresh();
          expect(
            calls,
            1,
            reason: 'A timed-out owner must not accumulate probes',
          );
          stalled.complete();
          await tester.pump();
        }
        await container
            .read(agentReachabilityControllerProvider('test-gateway'))
            .refresh();
        await tester.pump();
        expect(container.read(status).asData?.value, isTrue);
        expect(logs.join('\n'), contains('state=ok'));
        expect(calls, greaterThanOrEqualTo(2));
        subscription.close();
        container.dispose();
        final before = calls;
        await tester.pump(InteractionBudgets.hermesRead * 2);
        expect(calls, before);
      },
    );
  }
}

Future<SecureProtocolStore> _pinEnrollment(WidgetTester tester) async {
  // Use the signed protocol vector so recovery is opened by a real protected
  // enrollment commit, independently of the controlled reachability probe.
  return (await tester.runAsync(() async {
    final vector = protocolMap(
      jsonDecode(File('test/fixtures/protocol/e2e-v1.json').readAsStringSync()),
    );
    final list = protocolMap(vector['list']);
    final state = SecureProtocolStore(
      identity: const LocalDataIdentity.guest(),
      binding: 'gw-vector',
      requireCurrent: () {},
    );
    await state.transaction(
      (s) => pinDeviceList(s, list, list['body']['owner_key'] as String),
    );
    return state;
  }))!;
}

Future<void> _enroll(
  ProviderContainer container,
  SecureProtocolStore state,
) async {
  container
      .read(localDataPartitionAccessProvider.notifier)
      .setAccess(LocalDataPartitionAccess.ready);
  await container
      .read(hermesE2eGatewayStoreProvider)
      .paired(state, url: 'wss://mailbox.example/e2e/v1', routing: 'hosted');
}
