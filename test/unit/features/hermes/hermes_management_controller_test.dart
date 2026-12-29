// SPDX-License-Identifier: MIT
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/analytics/hermes_pairing_analytics.dart';
import '../../services/analytics/metrics_test_support.dart';
import 'package:unboundchat/features/hermes/hermes_device_agents.dart';
import 'package:unboundchat/features/hermes/hermes_management_controller.dart';
import 'package:unboundchat/features/hermes/hermes_management_models.dart';
import 'package:unboundchat/features/hermes/hermes_management_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger_provider.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/hermes/hermes_relay_providers.dart';
import 'package:unboundchat/services/hermes/hermes_ios_apns.dart';

void main() {
  setUp(() => FlutterSecureStorage.setMockInitialValues({}));
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final uncertain in [false, true]) {
    test(
      'enrollment ${uncertain ? 'timeout records nothing' : 'success records setup once'}',
      () async {
        SharedPreferences.setMockInitialValues({
          'analytics_platform_fix_applied': true,
        });
        final calls = <Map<String, dynamic>>[];
        final analytics = MetricsAnalytics();
        final engagement = metricsService(analytics, calls);
        addTearDown(engagement.dispose);
        await engagement.initialize();
        final operation = _RemoteOperation(
          enrollmentAction: uncertain
              ? () async => throw const HermesRelayTransportException(
                  HermesRelayTransportFailure.timedOut,
                )
              : null,
        );
        final container = ProviderContainer(
          overrides: [
            hermesManagementAccessProvider.overrideWithValue(
              HermesManagementAccess.ready,
            ),
            hermesManagementRemoteRepositoryProvider.overrideWithValue(
              _RemoteRepository(operation),
            ),
            hermesManagementCacheRepositoryProvider.overrideWithValue(
              _EmptyCache(),
            ),
            hermesPairingAnalyticsProvider.overrideWithValue(
              HermesPairingAnalytics(analytics, engagement),
            ),
          ],
        );
        addTearDown(container.dispose);
        final subscription = _listen(container);
        addTearDown(subscription.close);
        final controller = container.read(
          hermesManagementControllerProvider.notifier,
        );
        await controller.issueEnrollmentCode();
        await controller.issueEnrollmentCode();
        await drainMetrics();
        expect(
          calls.map((call) => call['p_milestone']),
          uncertain ? isEmpty : ['hermes_pair_started'],
        );
      },
    );
  }

  test(
    'native permission keeps denied enrollment usable and rejects original account A-B-A scope',
    () async {
      final original = _RemoteRepository();
      final foreign = _RemoteRepository();
      final selected = StateProvider<HermesManagementRemoteRepository?>(
        (ref) => original,
      );
      final permission = Completer<Object?>();
      final native = _PermissionPlatform(permission);
      final bridge = HermesIosApnsBridge(platform: native);
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWith(
            (ref) => ref.watch(selected),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
          hermesIosApnsBridgeProvider.overrideWithValue(bridge),
        ],
      );
      final subscription = _listen(container);
      try {
        final controller = container.read(
          hermesManagementControllerProvider.notifier,
        );
        final scope = controller.captureConfirmationScope()!;
        final work = controller.requestPushAuthorization(
          scope: scope,
          isCurrent: () => true,
        );
        await Future<void>.delayed(Duration.zero);
        expect(native.calls, 1);
        container.read(selected.notifier).state = foreign;
        container.read(hermesManagementControllerProvider);
        container.read(selected.notifier).state = original;
        container.read(hermesManagementControllerProvider);
        permission.complete(false);
        expect(await work, isFalse);
        expect(controller.isConfirmationScopeCurrent(scope), isFalse);
        expect(original.operation.enrollmentCalls, 0);
        expect(foreign.operation.enrollmentCalls, 0);
        final current = controller.captureConfirmationScope()!;
        expect(
          await controller.requestPushAuthorization(
            scope: current,
            isCurrent: () => true,
          ),
          isTrue,
        );
        await controller.issueEnrollmentCode();
        expect(original.operation.enrollmentCalls, 1);
      } finally {
        subscription.close();
        container.dispose();
        await bridge.dispose();
      }
    },
  );

  test('feature relay URI follows service configuration and disablement', () {
    final configuredUri = StateProvider<Uri?>((ref) => null);
    final container = ProviderContainer(
      overrides: [
        hermesRelayBaseUriProvider.overrideWith(
          (ref) => ref.watch(configuredUri),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = container.listen(
      hermesManagementRelayBaseUriProvider,
      (previous, next) {},
      fireImmediately: true,
    );
    addTearDown(subscription.close);

    expect(container.read(hermesManagementRelayBaseUriProvider), isNull);

    final configured = Uri.parse('https://relay.example.test/base');
    container.read(configuredUri.notifier).state = configured;
    expect(container.read(hermesManagementRelayBaseUriProvider), configured);

    container.read(configuredUri.notifier).state = null;
    expect(container.read(hermesManagementRelayBaseUriProvider), isNull);
  });

  test(
    'uncertain channel creation sends one POST and refreshes once',
    () async {
      final started = Completer<void>();
      final held = Completer<HermesRemoteManagementChannel>();
      final operation = _RemoteOperation(
        createAction: ({required gatewayId, required displayName}) {
          started.complete();
          return held.future;
        },
      );
      final remote = _RemoteRepository(operation);
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = container.listen(
        hermesManagementControllerProvider,
        (previous, next) {},
        fireImmediately: true,
      );
      addTearDown(subscription.close);

      final pending = container
          .read(hermesManagementControllerProvider.notifier)
          .createChannel('gateway-one', '  General  ');
      await started.future;

      expect(operation.createCalls, 1);
      expect(operation.refreshCalls, 0);
      held.completeError(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.timedOut,
        ),
      );
      final result = await pending;

      expect(result.outcome, HermesManagementOutcome.unknown);
      expect(operation.createCalls, 1);
      expect(operation.refreshCalls, 1);
    },
  );

  for (final alreadyGone in [false, true]) {
    test(
      'U25 confirmed revoke ${alreadyGone ? '404' : 'success'} removes stale projection despite refresh failure',
      () async {
        final operation = _RemoteOperation(
          revokeAction: alreadyGone
              ? (_) async => throw const HermesRelayTransportException(
                  HermesRelayTransportFailure.remoteRejected,
                  statusCode: 404,
                )
              : (_) async {},
        );
        operation.refreshResults.addAll([
          _topology(name: 'private-channel-name'),
          StateError('private-response-body'),
          StateError('private-response-body'),
          StateError('private-response-body'),
        ]);
        final container = _container(_RemoteRepository(operation));
        addTearDown(container.dispose);
        final subscription = _listen(container);
        addTearDown(subscription.close);
        final controller = container.read(
          hermesManagementControllerProvider.notifier,
        );
        await controller.refresh();
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          hasLength(1),
        );

        final result = await controller.revokeGateway('gateway-one');
        expect(
          result.outcome,
          alreadyGone
              ? HermesManagementOutcome.alreadyAbsent
              : HermesManagementOutcome.appliedRefreshPending,
        );
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
        );
        await controller.refresh();
        await controller.refresh();
        expect(
          container.read(hermesManagementControllerProvider).gateways,
          isEmpty,
        );
      },
    );
  }

  for (final remote404 in [false, true]) {
    test(
      'U26 export records revoke and ${remote404 ? '404' : 'local error'} projection reason',
      () async {
        const gatewayId = '11111111-1111-4111-8111-111111111111';
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final operation = _RemoteOperation(revokeAction: (_) async {});
        operation.refreshResults.addAll([
          _topology(name: 'private-channel-name', gatewayId: gatewayId),
          remote404
              ? const HermesRelayTransportException(
                  HermesRelayTransportFailure.remoteRejected,
                  statusCode: 404,
                )
              : StateError('private-response-body'),
        ]);
        final container = _container(_RemoteRepository(operation));
        addTearDown(container.dispose);
        final subscription = _listen(container);
        addTearDown(subscription.close);
        final controller = container.read(
          hermesManagementControllerProvider.notifier,
        );
        await controller.refresh();
        await controller.revokeGateway(gatewayId);
        final output = logs.join('\n');
        expect(output, contains('event=api.hermes_management.started'));
        expect(output, contains('event=api.hermes_management.ok'));
        expect(output, contains('reason=revoke_confirmed'));
        expect(output, contains('reason=retained_after_refresh_error'));
        expect(output, contains('event=api.hermes_management.degraded'));
        expect(
          output,
          contains(
            remote404
                ? 'errorCode=provider_api_error'
                : 'errorCode=api_unclassified',
          ),
        );
        if (remote404) expect(output, contains('statusCode=404'));
        expect(
          output,
          contains(
            remote404
                ? 'errorRuntimeType=ApplicationError'
                : 'errorRuntimeType=StateError',
          ),
        );
        expect(output, contains('gatewayCount=0'));
        expect(output, matches(RegExp(r'gatewayRef=[0-9a-f]{10}')));
        expect(output, isNot(contains(gatewayId)));
        expect(output, isNot(contains('private-channel-name')));
        expect(output, isNot(contains('private-response-body')));
      },
    );
  }

  test('unconfirmed revoke timeout preserves the last known gateway', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final operation = _RemoteOperation(
      revokeAction: (_) async => throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      ),
    );
    operation.refreshResults.addAll([
      _topology(name: 'General'),
      StateError('refresh unavailable'),
    ]);
    final container = _container(_RemoteRepository(operation));
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );
    await controller.refresh();
    expect(
      (await controller.revokeGateway('gateway-one')).outcome,
      HermesManagementOutcome.unknown,
    );
    expect(
      container.read(hermesManagementControllerProvider).gateways,
      hasLength(1),
    );
    final timeout = logs.singleWhere(
      (line) => line.contains('event=api.hermes_management.timed_out'),
    );
    expect(timeout, contains('operation=revoke_gateway'));
    expect(timeout, contains('errorCode=provider_timeout'));
    expect(timeout, contains('errorRuntimeType='));
  });

  test('confirmed revoke excludes stale remote and cold cache rows', () async {
    final operation = _RemoteOperation(revokeAction: (_) async {});
    operation.refreshResults.addAll([
      StateError('initial refresh unavailable'),
      _topology(name: 'General'),
      _topology(name: 'General'),
    ]);
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(_ColdCache()),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    await container.read(hermesCachedManagementTopologyProvider.future);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );
    await controller.refresh();
    expect(
      container.read(hermesManagementControllerProvider).gateways,
      hasLength(1),
    );
    await controller.revokeGateway('gateway-one');
    expect(
      container.read(hermesManagementControllerProvider).gateways,
      isEmpty,
    );
    await controller.refresh();
    expect(
      container.read(hermesManagementControllerProvider).gateways,
      isEmpty,
    );
  });

  test(
    'revocation projection evidence belongs to its repository scope',
    () async {
      final operation = _RemoteOperation(revokeAction: (_) async {});
      final selected = StateProvider<HermesManagementRemoteRepository>(
        (ref) => _RemoteRepository(operation),
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWith(
            (ref) => ref.watch(selected),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      final controller = container.read(
        hermesManagementControllerProvider.notifier,
      );
      await controller.revokeGateway('gateway-one');
      final successor = _RemoteOperation();
      successor.refreshResults.add(_topology(name: 'General'));
      container.read(selected.notifier).state = _RemoteRepository(successor);
      container.read(hermesManagementControllerProvider);
      await controller.refresh();
      expect(
        container.read(hermesManagementControllerProvider).gateways,
        hasLength(1),
      );
    },
  );

  test(
    'collection 404 refresh retains cache without a selected-item error',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final operation = _RemoteOperation()
        ..refreshResults.addAll([
          _topology(name: 'General'),
          const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 404,
            requestStage: HermesRelayRequestStage.topology,
          ),
        ]);
      final container = _container(_RemoteRepository(operation));
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      final controller = container.read(
        hermesManagementControllerProvider.notifier,
      );
      await controller.refresh();

      await controller.refreshIfIdle();

      final state = container.read(hermesManagementControllerProvider);
      expect(state.lastResult!.outcome, HermesManagementOutcome.rejected);
      expect(
        state.lastResult!.problem,
        HermesManagementProblem.temporarilyUnavailable,
      );
      expect(state.freshness, HermesTopologyFreshness.lastKnownRemote);
      expect(state.gateways.single.channels.single.displayName, 'General');
      final failure = logs.singleWhere(
        (line) => line.contains('reason=retained_after_refresh_error'),
      );
      expect(failure, contains('event=api.hermes_management.degraded'));
      expect(failure, contains('requestStage=topology'));
      expect(failure, contains('statusCode=404'));
      expect(failure, contains('errorCode=provider_api_error'));
      expect(failure, contains('errorRuntimeType=ApplicationError'));
    },
  );

  test('failed full refresh keeps the previous complete snapshot', () async {
    final operation = _RemoteOperation();
    operation.refreshResults.addAll([
      _topology(name: 'General'),
      StateError('one channel list failed'),
    ]);
    final remote = _RemoteRepository(operation);
    final container = _container(remote);
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );

    expect(
      (await controller.refresh()).outcome,
      HermesManagementOutcome.applied,
    );
    expect(
      (await controller.refresh()).outcome,
      HermesManagementOutcome.rejected,
    );

    final state = container.read(hermesManagementControllerProvider);
    expect(state.freshness, HermesTopologyFreshness.lastKnownRemote);
    final gateway = state.gateways.single;
    expect(gateway.connected, isTrue);
    expect(gateway.serverCreatedAt, DateTime.utc(2026, 9, 7));
    expect(gateway.channels.single.displayName, 'General');
    expect(gateway.channels.single.serverCreatedAt, DateTime.utc(2026, 9, 7));
    expect(operation.refreshCalls, 2);
  });

  test(
    'confirmation scope survives refresh, successful mutation, and expiry',
    () async {
      final timer = _ManualTimer();
      final operation = _RemoteOperation(
        createAction: ({required gatewayId, required displayName}) async =>
            _channel(name: displayName),
        enrollmentAction: () async => HermesRemoteEnrollmentCode(
          code: 'short-lived-code',
          expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
        ),
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(
            _RemoteRepository(operation),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
          hermesManagementNowProvider.overrideWithValue(
            () => DateTime.utc(2026, 9, 7, 12),
          ),
          hermesManagementTimerFactoryProvider.overrideWithValue((
            duration,
            callback,
          ) {
            timer.duration = duration;
            timer.callback = callback;
            return timer;
          }),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      final controller = container.read(
        hermesManagementControllerProvider.notifier,
      );
      final scope = controller.captureConfirmationScope();

      expect(scope, isNotNull);
      await controller.refresh();
      expect(controller.isConfirmationScopeCurrent(scope!), isTrue);
      await controller.createChannel('gateway-one', 'General');
      expect(controller.isConfirmationScopeCurrent(scope), isTrue);
      await controller.issueEnrollmentCode();
      timer.fire();

      expect(controller.isConfirmationScopeCurrent(scope), isTrue);
      expect(controller.captureConfirmationScope(), same(scope));
    },
  );

  test(
    'confirmation scope changes after departure, terminal state, and repository',
    () async {
      final access = StateProvider<HermesManagementAccess>(
        (ref) => HermesManagementAccess.ready,
      );
      final original = _RemoteRepository();
      final selected = StateProvider<HermesManagementRemoteRepository?>(
        (ref) => original,
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWith(
            (ref) => ref.watch(access),
          ),
          hermesManagementRemoteRepositoryProvider.overrideWith(
            (ref) => ref.watch(selected),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      final controller = container.read(
        hermesManagementControllerProvider.notifier,
      );
      final first = controller.captureConfirmationScope()!;

      container.read(access.notifier).state =
          HermesManagementAccess.departureFenced;
      await Future<void>.delayed(Duration.zero);
      expect(controller.isConfirmationScopeCurrent(first), isFalse);
      expect(controller.captureConfirmationScope(), isNull);

      container.read(access.notifier).state = HermesManagementAccess.ready;
      await Future<void>.delayed(Duration.zero);
      final afterDeparture = controller.captureConfirmationScope()!;
      expect(identical(afterDeparture, first), isFalse);

      container.read(access.notifier).state =
          HermesManagementAccess.accountDeleting;
      await Future<void>.delayed(Duration.zero);
      expect(controller.isConfirmationScopeCurrent(afterDeparture), isFalse);

      container.read(access.notifier).state = HermesManagementAccess.ready;
      await Future<void>.delayed(Duration.zero);
      final afterTerminal = controller.captureConfirmationScope()!;
      container.read(selected.notifier).state = _RemoteRepository();
      await Future<void>.delayed(Duration.zero);

      expect(controller.isConfirmationScopeCurrent(afterTerminal), isFalse);
      expect(
        identical(controller.captureConfirmationScope(), afterTerminal),
        isFalse,
      );
    },
  );

  test('replacement notifier rejects a disposed notifier scope', () async {
    final container = _container(_RemoteRepository());
    addTearDown(container.dispose);
    final originalSubscription = _listen(container);
    final original = container.read(
      hermesManagementControllerProvider.notifier,
    );
    final oldScope = original.captureConfirmationScope()!;

    originalSubscription.close();
    await Future<void>.delayed(Duration.zero);
    await Future<void>.delayed(Duration.zero);

    final replacementSubscription = _listen(container);
    addTearDown(replacementSubscription.close);
    final replacement = container.read(
      hermesManagementControllerProvider.notifier,
    );
    final newScope = replacement.captureConfirmationScope()!;

    expect(identical(replacement, original), isFalse);
    expect(original.isConfirmationScopeCurrent(oldScope), isFalse);
    expect(replacement.isConfirmationScopeCurrent(oldScope), isFalse);
    expect(identical(newScope, oldScope), isFalse);
  });

  test(
    'uncertain rename is applied only when the exact field is seen',
    () async {
      final operation = _RemoteOperation(
        renameAction:
            ({
              required gatewayId,
              required channelId,
              required displayName,
            }) async => throw const HermesRelayTransportException(
              HermesRelayTransportFailure.timedOut,
            ),
      )..refreshResults.add(_topology(name: 'News'));
      final container = _container(_RemoteRepository(operation));
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);

      final result = await container
          .read(hermesManagementControllerProvider.notifier)
          .renameChannel('gateway-one', 'channel-one', 'News');

      expect(result.outcome, HermesManagementOutcome.applied);
      expect(operation.renameCalls, 1);
      expect(operation.refreshCalls, 1);
      expect(operation.syncCalls, 1);
    },
  );

  test('delete 404 is already absent and still reconciles once', () async {
    final operation = _RemoteOperation(
      deleteAction: ({required gatewayId, required channelId}) async =>
          throw const HermesRelayTransportException(
            HermesRelayTransportFailure.remoteRejected,
            statusCode: 404,
          ),
    )..refreshResults.add(HermesRemoteManagementTopology(const []));
    final container = _container(_RemoteRepository(operation));
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);

    final result = await container
        .read(hermesManagementControllerProvider.notifier)
        .deleteChannel('gateway-one', 'channel-one');

    expect(result.outcome, HermesManagementOutcome.alreadyAbsent);
    expect(operation.deleteCalls, 1);
    expect(operation.refreshCalls, 1);
    expect(operation.syncCalls, 1);
  });

  for (final (label, complete, unreadable, outcome) in [
    (
      'a listed gateway is unreadable',
      true,
      true,
      HermesManagementOutcome.unknown,
    ),
    (
      'the listing is incomplete',
      false,
      false,
      HermesManagementOutcome.unknown,
    ),
    (
      'the complete listing omits the gateway',
      true,
      false,
      HermesManagementOutcome.alreadyAbsent,
    ),
  ]) {
    test('delete timeout reconciliation when $label', () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final operation =
          _RemoteOperation(
              deleteAction: ({required gatewayId, required channelId}) async =>
                  throw const HermesRelayTransportException(
                    HermesRelayTransportFailure.timedOut,
                  ),
            )
            ..refreshResults.add(
              HermesRemoteManagementTopology(
                const [],
                gatewayListIsComplete: complete,
                unreadableGatewayIds: {if (unreadable) 'gateway-one'},
              ),
            );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(
            _RemoteRepository(operation),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _ColdCache(),
          ),
          hermesSettingsDeviceAgentsProvider.overrideWithValue(
            HermesDeviceAgents(
              discovered: const [],
              absent: const {},
              named: (management: null, topology: null),
              governed: const {'gateway-one'},
            ),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);

      await container.read(hermesCachedManagementTopologyProvider.future);
      await container.pump();
      expect(
        container
            .read(hermesManagementControllerProvider)
            .gateways
            .single
            .gatewayId,
        'gateway-one',
      );
      final result = await container
          .read(hermesManagementControllerProvider.notifier)
          .deleteChannel('gateway-one', 'channel-one');

      expect(result.outcome, outcome);
      final gateways = container
          .read(hermesManagementControllerProvider)
          .gateways;
      if (outcome == HermesManagementOutcome.unknown) {
        expect(gateways.single.channels.single.displayName, 'General');
        expect(
          logs.any(
            (line) => line.contains('operation=delete_channel outcome=unknown'),
          ),
          isTrue,
        );
      } else {
        expect(gateways, isEmpty);
      }
      expect(operation.deleteCalls, 1);
      expect(operation.refreshCalls, 1);
      expect(operation.syncCalls, 1);
    });
  }

  test('known mutation reports applied when refresh is pending', () async {
    final operation = _RemoteOperation(
      createAction: ({required gatewayId, required displayName}) async =>
          _channel(name: displayName),
      synchronizeResult: false,
    )..refreshResults.add(_topology(name: 'General'));
    final container = _container(_RemoteRepository(operation));
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);

    final result = await container
        .read(hermesManagementControllerProvider.notifier)
        .createChannel('gateway-one', 'General');

    expect(result.outcome, HermesManagementOutcome.appliedRefreshPending);
    expect(result.problem, HermesManagementProblem.temporarilyUnavailable);
  });

  test('unknown enrollment never invents a pending code', () async {
    final operation = _RemoteOperation(
      enrollmentAction: () async => throw const HermesRelayTransportException(
        HermesRelayTransportFailure.timedOut,
      ),
    )..refreshResults.add(HermesRemoteManagementTopology(const []));
    final container = _container(_RemoteRepository(operation));
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);

    final result = await container
        .read(hermesManagementControllerProvider.notifier)
        .issueEnrollmentCode();

    final enrollment = container
        .read(hermesManagementControllerProvider)
        .enrollment;
    expect(result.outcome, HermesManagementOutcome.unknown);
    expect(result.problem, HermesManagementProblem.timedOut);
    expect(enrollment.status, HermesEnrollmentStatus.issuanceUnknown);
    expect(enrollment.code, isNull);
    expect(operation.enrollmentCalls, 1);
    expect(operation.refreshCalls, 1);
  });

  test('definite enrollment rejection keeps the no-code state', () async {
    const rejections = [
      HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 429,
        code: HermesRelayErrorCode.pendingEnrollmentQuotaExceeded,
      ),
      HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 401,
      ),
      HermesRelayTransportException(
        HermesRelayTransportFailure.remoteRejected,
        statusCode: 403,
      ),
    ];

    for (final rejection in rejections) {
      final operation = _RemoteOperation(
        enrollmentAction: () async => throw rejection,
      )..refreshResults.add(HermesRemoteManagementTopology(const []));
      final container = _container(_RemoteRepository(operation));
      final subscription = _listen(container);

      final result = await container
          .read(hermesManagementControllerProvider.notifier)
          .issueEnrollmentCode();

      expect(result.outcome, HermesManagementOutcome.rejected);
      expect(
        container.read(hermesManagementControllerProvider).enrollment.status,
        HermesEnrollmentStatus.none,
        reason: 'HTTP ${rejection.statusCode}',
      );
      subscription.close();
      container.dispose();
    }
  });

  test('local enrollment admission block keeps the no-code state', () async {
    final operation = _RemoteOperation(
      enrollmentAction: () async =>
          throw const HermesManagementRepositoryException(
            HermesManagementRepositoryFailure.runtimeUnavailable,
          ),
    );
    final container = _container(_RemoteRepository(operation));
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);

    final result = await container
        .read(hermesManagementControllerProvider.notifier)
        .issueEnrollmentCode();

    expect(result.outcome, HermesManagementOutcome.blocked);
    expect(
      container.read(hermesManagementControllerProvider).enrollment.status,
      HermesEnrollmentStatus.none,
    );
    expect(operation.enrollmentCalls, 1);
    expect(operation.refreshCalls, 0);
  });

  test('rejected reissue preserves a valid code and expiry timer', () async {
    var issuance = 0;
    final timer = _ManualTimer();
    final operation =
        _RemoteOperation(
            enrollmentAction: () async {
              issuance++;
              if (issuance == 1) {
                return HermesRemoteEnrollmentCode(
                  code: 'still-valid-code',
                  expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
                );
              }
              throw const HermesRelayTransportException(
                HermesRelayTransportFailure.remoteRejected,
                statusCode: 429,
                code: HermesRelayErrorCode.pendingEnrollmentQuotaExceeded,
              );
            },
          )
          ..refreshResults.addAll([
            HermesRemoteManagementTopology(const []),
            HermesRemoteManagementTopology(const []),
          ]);
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
        hermesManagementNowProvider.overrideWithValue(
          () => DateTime.utc(2026, 9, 7, 12),
        ),
        hermesManagementTimerFactoryProvider.overrideWithValue((
          duration,
          callback,
        ) {
          timer.duration = duration;
          timer.callback = callback;
          return timer;
        }),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );

    await controller.issueEnrollmentCode();
    final beforeReissue = container
        .read(hermesManagementControllerProvider)
        .enrollment;
    final rejected = await controller.issueEnrollmentCode();
    final afterReissue = container
        .read(hermesManagementControllerProvider)
        .enrollment;

    expect(rejected.outcome, HermesManagementOutcome.rejected);
    expect(afterReissue.status, HermesEnrollmentStatus.active);
    expect(afterReissue.code, beforeReissue.code);
    expect(afterReissue.expiresAt, beforeReissue.expiresAt);
    expect(timer.duration, const Duration(minutes: 5));
    expect(timer.isActive, isTrue);
  });

  test('local reissue block preserves a valid code and expiry timer', () async {
    var issuance = 0;
    final timer = _ManualTimer();
    final operation = _RemoteOperation(
      enrollmentAction: () async {
        issuance++;
        if (issuance == 1) {
          return HermesRemoteEnrollmentCode(
            code: 'still-valid-code',
            expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
          );
        }
        throw const HermesManagementRepositoryException(
          HermesManagementRepositoryFailure.runtimeUnavailable,
        );
      },
    )..refreshResults.add(HermesRemoteManagementTopology(const []));
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
        hermesManagementNowProvider.overrideWithValue(
          () => DateTime.utc(2026, 9, 7, 12),
        ),
        hermesManagementTimerFactoryProvider.overrideWithValue((
          duration,
          callback,
        ) {
          timer.duration = duration;
          timer.callback = callback;
          return timer;
        }),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );

    await controller.issueEnrollmentCode();
    final before = container
        .read(hermesManagementControllerProvider)
        .enrollment;
    final blocked = await controller.issueEnrollmentCode();
    final after = container.read(hermesManagementControllerProvider).enrollment;

    expect(blocked.outcome, HermesManagementOutcome.blocked);
    expect(after.status, HermesEnrollmentStatus.active);
    expect(after.code, before.code);
    expect(after.expiresAt, before.expiresAt);
    expect(timer.duration, const Duration(minutes: 5));
    expect(timer.isActive, isTrue);
  });

  test('account deletion clears an active enrollment code', () async {
    final timer = _ManualTimer();
    final access = StateProvider<HermesManagementAccess>(
      (ref) => HermesManagementAccess.ready,
    );
    final operation = _RemoteOperation(
      enrollmentAction: () async => HermesRemoteEnrollmentCode(
        code: 'private-active-code',
        expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
      ),
    )..refreshResults.add(HermesRemoteManagementTopology(const []));
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWith((ref) => ref.watch(access)),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
        hermesManagementNowProvider.overrideWithValue(
          () => DateTime.utc(2026, 9, 7, 12),
        ),
        hermesManagementTimerFactoryProvider.overrideWithValue((
          duration,
          callback,
        ) {
          timer.duration = duration;
          timer.callback = callback;
          return timer;
        }),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);

    await container
        .read(hermesManagementControllerProvider.notifier)
        .issueEnrollmentCode();
    expect(
      container.read(hermesManagementControllerProvider).enrollment.status,
      HermesEnrollmentStatus.active,
    );

    container.read(access.notifier).state =
        HermesManagementAccess.accountDeleting;
    await Future<void>.delayed(Duration.zero);

    expect(
      container.read(hermesManagementControllerProvider).enrollment.status,
      HermesEnrollmentStatus.none,
    );
    expect(timer.isActive, isFalse);
  });

  test('enrollment retries only after another explicit request', () async {
    var issuance = 0;
    final operation =
        _RemoteOperation(
            enrollmentAction: () async {
              issuance++;
              if (issuance == 1) {
                throw const HermesRelayTransportException(
                  HermesRelayTransportFailure.remoteRejected,
                  statusCode: 429,
                  code: HermesRelayErrorCode.pendingEnrollmentQuotaExceeded,
                );
              }
              return HermesRemoteEnrollmentCode(
                code: 'explicit-retry-code',
                expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
              );
            },
          )
          ..refreshResults.addAll([
            HermesRemoteManagementTopology(const []),
            HermesRemoteManagementTopology(const []),
          ]);
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
        hermesManagementNowProvider.overrideWithValue(
          () => DateTime.utc(2026, 9, 7, 12),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );

    final rejected = await controller.issueEnrollmentCode();
    await Future<void>.delayed(Duration.zero);

    expect(rejected.outcome, HermesManagementOutcome.rejected);
    expect(operation.enrollmentCalls, 1);

    final retried = await controller.issueEnrollmentCode();

    expect(retried.outcome, HermesManagementOutcome.applied);
    expect(operation.enrollmentCalls, 2);
    expect(
      container.read(hermesManagementControllerProvider).enrollment.code,
      'explicit-retry-code',
    );
  });

  test(
    'closing setup stops a late issuance result from showing a code',
    () async {
      final started = Completer<void>();
      final held = Completer<HermesRemoteEnrollmentCode>();
      final operation = _RemoteOperation(
        enrollmentAction: () {
          started.complete();
          return held.future;
        },
      )..refreshResults.add(HermesRemoteManagementTopology(const []));
      final container = _container(_RemoteRepository(operation));
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      final controller = container.read(
        hermesManagementControllerProvider.notifier,
      );

      final issuance = controller.issueEnrollmentCode();
      await started.future;
      controller.closeSetup();
      held.complete(
        HermesRemoteEnrollmentCode(
          code: 'must-not-appear',
          expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
        ),
      );
      final result = await issuance;

      expect(result.outcome, HermesManagementOutcome.appliedRefreshPending);
      expect(operation.refreshCalls, 0);
      expect(operation.syncCalls, 0);
      expect(
        container.read(hermesManagementControllerProvider).enrollment.status,
        HermesEnrollmentStatus.none,
      );
    },
  );

  test(
    'account terminal suppresses a held successful enrollment code',
    () async {
      final started = Completer<void>();
      final held = Completer<HermesRemoteEnrollmentCode>();
      final access = StateProvider<HermesManagementAccess>(
        (ref) => HermesManagementAccess.ready,
      );
      final operation = _RemoteOperation(
        enrollmentAction: () {
          started.complete();
          return held.future;
        },
      )..refreshResults.add(HermesRemoteManagementTopology(const []));
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWith(
            (ref) => ref.watch(access),
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(
            _RemoteRepository(operation),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);

      final issuance = container
          .read(hermesManagementControllerProvider.notifier)
          .issueEnrollmentCode();
      await started.future;
      container.read(access.notifier).state =
          HermesManagementAccess.accountDeleting;
      await Future<void>.delayed(Duration.zero);
      held.complete(
        HermesRemoteEnrollmentCode(
          code: 'must-not-cross-terminal',
          expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
        ),
      );

      final result = await issuance;

      expect(result.outcome, HermesManagementOutcome.appliedRefreshPending);
      expect(operation.refreshCalls, 0);
      expect(operation.syncCalls, 0);
      expect(
        container.read(hermesManagementControllerProvider).enrollment.status,
        HermesEnrollmentStatus.none,
      );
    },
  );

  test(
    'navigation away stops a late issuance result from showing a code',
    () async {
      final started = Completer<void>();
      final held = Completer<HermesRemoteEnrollmentCode>();
      final operation = _RemoteOperation(
        enrollmentAction: () {
          started.complete();
          return held.future;
        },
      )..refreshResults.add(HermesRemoteManagementTopology(const []));
      final container = _container(_RemoteRepository(operation));
      addTearDown(container.dispose);
      final subscription = _listen(container);
      final issuance = container
          .read(hermesManagementControllerProvider.notifier)
          .issueEnrollmentCode();
      await started.future;

      subscription.close();
      await Future<void>.delayed(Duration.zero);
      held.complete(
        HermesRemoteEnrollmentCode(
          code: 'must-not-appear',
          expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
        ),
      );
      await issuance;

      final replacement = _listen(container);
      addTearDown(replacement.close);
      expect(
        container.read(hermesManagementControllerProvider).enrollment.status,
        HermesEnrollmentStatus.none,
      );
    },
  );

  test(
    'uncertain archive is applied only when the requested value is seen',
    () async {
      final operation = _RemoteOperation(
        archiveAction:
            ({
              required gatewayId,
              required channelId,
              required archived,
            }) async => throw const HermesRelayTransportException(
              HermesRelayTransportFailure.networkUnavailable,
            ),
      )..refreshResults.add(_topology(name: 'General', archived: true));
      final container = _container(_RemoteRepository(operation));
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);

      final result = await container
          .read(hermesManagementControllerProvider.notifier)
          .setArchived('gateway-one', 'channel-one', true);

      expect(result.outcome, HermesManagementOutcome.applied);
      expect(result.target?.requestedArchived, isTrue);
      expect(operation.archiveCalls, 1);
      expect(operation.refreshCalls, 1);
      expect(operation.syncCalls, 1);
    },
  );

  test(
    'linked topology rejections retain their precise management problem',
    () async {
      final restoreOperation = _RemoteOperation(
        archiveAction:
            ({
              required gatewayId,
              required channelId,
              required archived,
            }) async => throw const HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: 409,
              code: HermesRelayErrorCode.parentArchived,
            ),
      );
      final restoreContainer = _container(_RemoteRepository(restoreOperation));
      final restoreSubscription = _listen(restoreContainer);
      final restore = await restoreContainer
          .read(hermesManagementControllerProvider.notifier)
          .setArchived('gateway-one', 'channel-one', false);
      expect(restore.problem, HermesManagementProblem.parentArchived);
      restoreSubscription.close();
      restoreContainer.dispose();

      final deleteOperation = _RemoteOperation(
        deleteAction: ({required gatewayId, required channelId}) async =>
            throw const HermesRelayTransportException(
              HermesRelayTransportFailure.remoteRejected,
              statusCode: 409,
              code: HermesRelayErrorCode.channelHasChildren,
            ),
      );
      final deleteContainer = _container(_RemoteRepository(deleteOperation));
      final deleteSubscription = _listen(deleteContainer);
      final deletion = await deleteContainer
          .read(hermesManagementControllerProvider.notifier)
          .deleteChannel('gateway-one', 'channel-one');
      expect(deletion.problem, HermesManagementProblem.channelHasChildren);
      deleteSubscription.close();
      deleteContainer.dispose();
    },
  );

  test('stale repository results never replace successor state', () async {
    final held = Completer<HermesRemoteManagementTopology>();
    final oldOperation = _RemoteOperation(refreshAction: () => held.future);
    final oldRemote = _RemoteRepository(oldOperation);
    final successor = _RemoteRepository(_RemoteOperation());
    final selected = StateProvider<HermesManagementRemoteRepository?>(
      (ref) => oldRemote,
    );
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWith(
          (ref) => ref.watch(selected),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final refresh = container
        .read(hermesManagementControllerProvider.notifier)
        .refresh();
    await Future<void>.delayed(Duration.zero);

    container.read(selected.notifier).state = successor;
    held.complete(_topology(name: 'Stale'));
    expect((await refresh).outcome, HermesManagementOutcome.blocked);

    expect(
      container.read(hermesManagementControllerProvider).gateways,
      isEmpty,
    );
  });

  test(
    'successful create keeps its result after repository replacement',
    () async {
      final started = Completer<void>();
      final held = Completer<HermesRemoteManagementChannel>();
      final oldOperation = _RemoteOperation(
        createAction: ({required gatewayId, required displayName}) {
          started.complete();
          return held.future;
        },
      );
      final oldRemote = _RemoteRepository(oldOperation);
      final successor = _RemoteRepository(_RemoteOperation());
      final selected = StateProvider<HermesManagementRemoteRepository?>(
        (ref) => oldRemote,
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWith(
            (ref) => ref.watch(selected),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);

      final mutation = container
          .read(hermesManagementControllerProvider.notifier)
          .createChannel('gateway-one', 'General');
      await started.future;
      container.read(selected.notifier).state = successor;
      await Future<void>.delayed(Duration.zero);
      held.complete(_channel(name: 'General'));

      final result = await mutation;

      expect(result.outcome, HermesManagementOutcome.appliedRefreshPending);
      expect(oldOperation.createCalls, 1);
      expect(oldOperation.refreshCalls, 0);
      expect(oldOperation.syncCalls, 0);
      expect(
        container.read(hermesManagementControllerProvider).gateways,
        isEmpty,
      );
      expect(
        container.read(hermesManagementControllerProvider).lastResult,
        isNull,
      );
    },
  );

  test(
    'successor repository clears an already published account snapshot',
    () async {
      final original = _RemoteRepository(
        _RemoteOperation()..refreshResults.add(_topology(name: 'Private')),
      );
      final successor = _RemoteRepository(_RemoteOperation());
      final selected = StateProvider<HermesManagementRemoteRepository?>(
        (ref) => original,
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWith(
            (ref) => ref.watch(selected),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);

      await container
          .read(hermesManagementControllerProvider.notifier)
          .refresh();
      expect(
        container
            .read(hermesManagementControllerProvider)
            .gateways
            .single
            .channels
            .single
            .displayName,
        'Private',
      );

      container.read(selected.notifier).state = successor;
      await Future<void>.delayed(Duration.zero);

      final state = container.read(hermesManagementControllerProvider);
      expect(state.gateways, isEmpty);
      expect(state.freshness, HermesTopologyFreshness.none);
      expect(state.lastSuccessfulRemoteObservationTime, isNull);
    },
  );

  test(
    'stale enrollment failure cannot publish into a successor account',
    () async {
      final started = Completer<void>();
      final held = Completer<HermesRemoteEnrollmentCode>();
      final original = _RemoteRepository(
        _RemoteOperation(
          enrollmentAction: () {
            started.complete();
            return held.future;
          },
        ),
      );
      final successor = _RemoteRepository(_RemoteOperation());
      final selected = StateProvider<HermesManagementRemoteRepository?>(
        (ref) => original,
      );
      final container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWith(
            (ref) => ref.watch(selected),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            _EmptyCache(),
          ),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      final issuance = container
          .read(hermesManagementControllerProvider.notifier)
          .issueEnrollmentCode();
      await started.future;

      container.read(selected.notifier).state = successor;
      await Future<void>.delayed(Duration.zero);
      held.completeError(
        const HermesRelayTransportException(
          HermesRelayTransportFailure.timedOut,
        ),
      );
      final result = await issuance;

      expect(result.outcome, HermesManagementOutcome.unknown);
      expect(original.operation.refreshCalls, 0);
      expect(original.operation.syncCalls, 0);
      expect(
        container.read(hermesManagementControllerProvider).enrollment.status,
        HermesEnrollmentStatus.none,
      );
    },
  );

  test('enrollment expires once and clears its code', () async {
    final timer = _ManualTimer();
    final operation = _RemoteOperation(
      enrollmentAction: () async => HermesRemoteEnrollmentCode(
        code: 'short-lived-code',
        expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
      ),
    )..refreshResults.add(HermesRemoteManagementTopology(const []));
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
        hermesManagementNowProvider.overrideWithValue(
          () => DateTime.utc(2026, 9, 7, 12),
        ),
        hermesManagementTimerFactoryProvider.overrideWithValue((
          duration,
          callback,
        ) {
          timer.duration = duration;
          timer.callback = callback;
          return timer;
        }),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);

    await container
        .read(hermesManagementControllerProvider.notifier)
        .issueEnrollmentCode();
    expect(timer.duration, const Duration(minutes: 5));
    expect(
      container.read(hermesManagementControllerProvider).enrollment.code,
      'short-lived-code',
    );

    timer.fire();
    timer.fire();
    final enrollment = container
        .read(hermesManagementControllerProvider)
        .enrollment;
    expect(enrollment.status, HermesEnrollmentStatus.expired);
    expect(enrollment.code, isNull);
  });

  group('enrollment follows the new agent', () {
    late _ManualTimer timer;
    late _RemoteOperation operation;
    late ProviderContainer container;
    late HermesManagementController controller;

    HermesEnrollmentState enrollment() =>
        container.read(hermesManagementControllerProvider).enrollment;

    void start({bool coldCache = false}) {
      timer = _ManualTimer();
      operation = _RemoteOperation();
      container = ProviderContainer(
        overrides: [
          hermesManagementAccessProvider.overrideWithValue(
            HermesManagementAccess.ready,
          ),
          hermesManagementRemoteRepositoryProvider.overrideWithValue(
            _RemoteRepository(operation),
          ),
          hermesManagementCacheRepositoryProvider.overrideWithValue(
            coldCache ? _ColdCache() : _EmptyCache(),
          ),
          hermesManagementNowProvider.overrideWithValue(
            () => DateTime.utc(2026, 9, 7, 12),
          ),
          hermesManagementTimerFactoryProvider.overrideWithValue((
            duration,
            callback,
          ) {
            timer.duration = duration;
            timer.callback = callback;
            return timer;
          }),
        ],
      );
      addTearDown(container.dispose);
      final subscription = _listen(container);
      addTearDown(subscription.close);
      controller = container.read(hermesManagementControllerProvider.notifier);
    }

    /// A fresh read of {A}, then a code whose follow-up refresh still lists {A}.
    Future<void> issueWithA() async {
      operation.refreshResults.addAll([
        _gateways({'A': true}),
        _gateways({'A': true}),
      ]);
      await controller.refresh();
      await controller.issueEnrollmentCode();
      expect(enrollment().status, HermesEnrollmentStatus.active);
    }

    test('a new connected agent becomes connected and never expires', () async {
      start();
      await issueWithA();

      operation.refreshResults.add(_gateways({'A': true, 'B': true}));
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.connected);
      expect(enrollment().code, isNull);
      expect(timer.isActive, isFalse);

      timer.fire();
      expect(enrollment().status, HermesEnrollmentStatus.connected);
    });

    test(
      'a new agent not yet connected is enrolled until it connects',
      () async {
        start();
        await issueWithA();

        operation.refreshResults.add(_gateways({'A': true, 'B': false}));
        await controller.refresh();
        expect(enrollment().status, HermesEnrollmentStatus.enrolled);
        expect(enrollment().code, isNull);
        expect(timer.isActive, isFalse);

        timer.fire();
        expect(enrollment().status, HermesEnrollmentStatus.enrolled);

        operation.refreshResults.add(_gateways({'A': true, 'B': false}));
        await controller.refresh();
        expect(enrollment().status, HermesEnrollmentStatus.enrolled);

        operation.refreshResults.add(_gateways({'A': true, 'B': true}));
        await controller.refresh();
        expect(enrollment().status, HermesEnrollmentStatus.connected);
      },
    );

    test('an expired code becomes connected when the agent shows up', () async {
      start();
      await issueWithA();
      timer.fire();
      expect(enrollment().status, HermesEnrollmentStatus.expired);

      operation.refreshResults.add(_gateways({'A': true, 'B': true}));
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.connected);
    });

    test('an expired code becomes enrolled until the agent connects', () async {
      start();
      await issueWithA();
      timer.fire();
      expect(enrollment().status, HermesEnrollmentStatus.expired);

      operation.refreshResults.add(_gateways({'A': true, 'B': false}));
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.enrolled);
      expect(enrollment().code, isNull);

      operation.refreshResults.add(_gateways({'A': true, 'B': true}));
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.connected);
    });

    test('an incomplete or failed read changes nothing', () async {
      start();
      await issueWithA();

      operation.refreshResults.addAll([
        _gateways({'A': true, 'B': true}, complete: false),
        const HermesRelayTransportException(
          HermesRelayTransportFailure.networkUnavailable,
        ),
      ]);
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.active);
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.active);
      expect(timer.isActive, isTrue);
    });

    test('a cold-cache issuance takes the next read as its baseline', () async {
      start(coldCache: true);
      // The cache knows gateway-one; the server already lists C as well.
      final server = _gateways({'gateway-one': true, 'C': true});
      operation.refreshResults.addAll([server, server]);

      await controller.issueEnrollmentCode();
      expect(enrollment().status, HermesEnrollmentStatus.active);

      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.active);
      expect(timer.isActive, isTrue);
    });

    test('close setup forgets the baseline with the code', () async {
      start();
      await issueWithA();
      controller.closeSetup();

      operation.refreshResults.add(_gateways({'A': true, 'B': true}));
      await controller.refresh();
      expect(enrollment().status, HermesEnrollmentStatus.none);
    });
  });

  test('names use the 120 UTF-16-unit limit', () async {
    final operation = _RemoteOperation(
      createAction: ({required gatewayId, required displayName}) async =>
          _channel(name: displayName),
    )..refreshResults.add(HermesRemoteManagementTopology(const []));
    final container = _container(_RemoteRepository(operation));
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    final controller = container.read(
      hermesManagementControllerProvider.notifier,
    );

    final accepted = await controller.createChannel(
      'gateway-one',
      List.filled(60, '😀').join(),
    );
    final rejected = await controller.createChannel(
      'gateway-one',
      List.filled(61, '😀').join(),
    );

    expect(accepted.outcome, HermesManagementOutcome.applied);
    expect(rejected.problem, HermesManagementProblem.invalidInput);
    expect(operation.createCalls, 1);
  });

  test('cold rows report a status probe only while one is in flight', () async {
    final held = Completer<HermesRemoteManagementTopology>();
    final operation = _RemoteOperation(refreshAction: () => held.future);
    final container = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(_ColdCache()),
      ],
    );
    addTearDown(container.dispose);
    final subscription = _listen(container);
    addTearDown(subscription.close);
    await container.read(hermesCachedManagementTopologyProvider.future);
    await Future<void>.delayed(Duration.zero);

    final cold = container.read(hermesManagementControllerProvider);
    expect(cold.freshness, HermesTopologyFreshness.coldLocal);
    expect(cold.gateways.single.connected, isNull);
    expect(cold.checkingRemoteStatus, isFalse);

    final pending = container
        .read(hermesManagementControllerProvider.notifier)
        .refresh();
    await Future<void>.delayed(Duration.zero);

    final probing = container.read(hermesManagementControllerProvider);
    expect(probing.checkingRemoteStatus, isTrue);
    expect(probing.gateways.single.connected, isNull);

    held.completeError(
      const HermesRelayTransportException(
        HermesRelayTransportFailure.networkUnavailable,
      ),
    );
    await pending;

    final failed = container.read(hermesManagementControllerProvider);
    expect(failed.checkingRemoteStatus, isFalse);
    expect(failed.freshness, HermesTopologyFreshness.coldLocal);
    expect(failed.gateways.single.connected, isNull);
  });

  test('an automatic refresh is skipped silently when it cannot run', () async {
    final operation = _RemoteOperation();
    final held = Completer<void>();
    final blocked = ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.offline,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(
          _RemoteRepository(operation),
        ),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
      ],
    );
    addTearDown(blocked.dispose);
    final blockedSubscription = _listen(blocked);
    addTearDown(blockedSubscription.close);

    await blocked
        .read(hermesManagementControllerProvider.notifier)
        .refreshIfIdle();

    expect(operation.refreshCalls, 0);
    expect(blocked.read(hermesManagementControllerProvider).lastResult, isNull);

    final busyOperation = _RemoteOperation(
      refreshAction: () async {
        await held.future;
        return HermesRemoteManagementTopology(const []);
      },
    );
    final busy = _container(_RemoteRepository(busyOperation));
    addTearDown(busy.dispose);
    final busySubscription = _listen(busy);
    addTearDown(busySubscription.close);
    final controller = busy.read(hermesManagementControllerProvider.notifier);

    final running = controller.refresh();
    await Future<void>.delayed(Duration.zero);
    await controller.refreshIfIdle();

    expect(busyOperation.refreshCalls, 1);
    expect(busy.read(hermesManagementControllerProvider).lastResult, isNull);

    held.complete();
    await running;
  });
}

final class _ColdCache implements HermesManagementCacheRepository {
  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(
        HermesCachedManagementTopology([
          HermesCachedManagementGateway(
            gatewayId: 'gateway-one',
            availability: HermesManagementGatewayAvailability.available,
            recoveryBlocked: false,
            channels: const [
              HermesCachedManagementChannel(
                gatewayId: 'gateway-one',
                channelId: 'channel-one',
                displayName: 'General',
                availability: HermesManagementChannelAvailability.available,
                localConversationId: null,
              ),
            ],
          ),
        ]),
      );
}

ProviderContainer _container(HermesManagementRemoteRepository remote) =>
    ProviderContainer(
      overrides: [
        hermesManagementAccessProvider.overrideWithValue(
          HermesManagementAccess.ready,
        ),
        hermesManagementRemoteRepositoryProvider.overrideWithValue(remote),
        hermesManagementCacheRepositoryProvider.overrideWithValue(
          _EmptyCache(),
        ),
      ],
    );

ProviderSubscription<HermesManagementState> _listen(
  ProviderContainer container,
) => container.listen(
  hermesManagementControllerProvider,
  (previous, next) {},
  fireImmediately: true,
);

HermesRemoteManagementTopology _topology({
  required String name,
  String gatewayId = 'gateway-one',
  bool archived = false,
}) => HermesRemoteManagementTopology([
  HermesRemoteManagementGateway(
    gatewayId: gatewayId,
    connected: true,
    createdAt: DateTime.utc(2026, 9, 7),
    channels: [_channel(name: name, archived: archived, gatewayId: gatewayId)],
  ),
]);

/// Gateways by id with their `connected` flag and no channels.
HermesRemoteManagementTopology _gateways(
  Map<String, bool> connected, {
  bool complete = true,
}) => HermesRemoteManagementTopology([
  for (final MapEntry(key: id, value: isConnected) in connected.entries)
    HermesRemoteManagementGateway(
      gatewayId: id,
      connected: isConnected,
      createdAt: DateTime.utc(2026, 9, 7),
      channels: const [],
    ),
], gatewayListIsComplete: complete);

HermesRemoteManagementChannel _channel({
  required String name,
  String gatewayId = 'gateway-one',
  bool archived = false,
}) => HermesRemoteManagementChannel(
  gatewayId: gatewayId,
  channelId: 'channel-one',
  displayName: name,
  archived: archived,
  home: true,
  createdAt: DateTime.utc(2026, 9, 7),
);

final class _EmptyCache implements HermesManagementCacheRepository {
  @override
  Stream<HermesCachedManagementTopology> watchManagementTopology() =>
      Stream.value(HermesCachedManagementTopology(const []));
}

final class _RemoteRepository implements HermesManagementRemoteRepository {
  _RemoteRepository([_RemoteOperation? operation])
    : operation = operation ?? _RemoteOperation();

  final _RemoteOperation operation;

  @override
  HermesManagementRemoteOperation beginOperation() => operation;
}

final class _RemoteOperation implements HermesManagementRemoteOperation {
  _RemoteOperation({
    this.revokeAction,
    this.createAction,
    this.renameAction,
    this.archiveAction,
    this.deleteAction,
    this.enrollmentAction,
    this.refreshAction,
    this.synchronizeResult = true,
  });

  final Future<HermesRemoteManagementChannel> Function({
    required String gatewayId,
    required String displayName,
  })?
  createAction;
  final Future<HermesRemoteManagementChannel> Function({
    required String gatewayId,
    required String channelId,
    required String displayName,
  })?
  renameAction;
  final Future<HermesRemoteManagementChannel> Function({
    required String gatewayId,
    required String channelId,
    required bool archived,
  })?
  archiveAction;
  final Future<void> Function({
    required String gatewayId,
    required String channelId,
  })?
  deleteAction;
  final Future<HermesRemoteEnrollmentCode> Function()? enrollmentAction;
  final Future<HermesRemoteManagementTopology> Function()? refreshAction;
  final Future<void> Function(String)? revokeAction;
  final bool synchronizeResult;
  final List<Object> refreshResults = [];
  int createCalls = 0;
  int refreshCalls = 0;
  int renameCalls = 0;
  int archiveCalls = 0;
  int deleteCalls = 0;
  int enrollmentCalls = 0;
  int syncCalls = 0;

  @override
  Future<HermesRemoteManagementChannel> createChannel({
    required String gatewayId,
    required String displayName,
  }) async {
    createCalls++;
    final action = createAction;
    if (action != null) {
      return action(gatewayId: gatewayId, displayName: displayName);
    }
    throw StateError('outcome unknown');
  }

  @override
  Future<HermesRemoteManagementTopology> refresh() async {
    refreshCalls++;
    final action = refreshAction;
    if (action != null) return action();
    if (refreshResults.isNotEmpty) {
      final result = refreshResults.removeAt(0);
      if (result is HermesRemoteManagementTopology) return result;
      throw result;
    }
    return HermesRemoteManagementTopology(const []);
  }

  @override
  Future<void> deleteChannel({
    required String gatewayId,
    required String channelId,
  }) async {
    deleteCalls++;
    final action = deleteAction;
    if (action != null) {
      return action(gatewayId: gatewayId, channelId: channelId);
    }
  }

  @override
  Future<HermesRemoteEnrollmentCode> issueEnrollmentCode() async {
    enrollmentCalls++;
    final action = enrollmentAction;
    if (action != null) return action();
    return HermesRemoteEnrollmentCode(
      code: 'opaque-code',
      expiresAt: DateTime.utc(2026, 9, 7, 12, 5),
    );
  }

  @override
  Future<HermesRemoteManagementChannel> renameChannel({
    required String gatewayId,
    required String channelId,
    required String displayName,
  }) async {
    renameCalls++;
    final action = renameAction;
    if (action != null) {
      return action(
        gatewayId: gatewayId,
        channelId: channelId,
        displayName: displayName,
      );
    }
    return _channel(name: displayName);
  }

  @override
  Future<void> revokeGateway(String gatewayId) async {
    final action = revokeAction;
    if (action != null) await action(gatewayId);
  }

  @override
  Future<HermesRemoteManagementChannel> setArchived({
    required String gatewayId,
    required String channelId,
    required bool archived,
  }) async {
    archiveCalls++;
    final action = archiveAction;
    if (action != null) {
      return action(
        gatewayId: gatewayId,
        channelId: channelId,
        archived: archived,
      );
    }
    return _channel(name: 'General', archived: archived);
  }

  @override
  Future<bool> synchronizeRuntime() async {
    syncCalls++;
    return synchronizeResult;
  }

  @override
  void close() {}
}

final class _ManualTimer implements Timer {
  Duration? duration;
  void Function()? callback;
  bool _active = true;

  void fire() {
    if (!_active) return;
    _active = false;
    callback?.call();
  }

  @override
  void cancel() => _active = false;

  @override
  bool get isActive => _active;

  @override
  int get tick => _active ? 0 : 1;
}

final class _PermissionPlatform implements HermesIosApnsPlatform {
  _PermissionPlatform(this.permission);
  final Completer<Object?> permission;
  int calls = 0;
  @override
  Stream<Object?> get events => const Stream.empty();
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) {
    calls++;
    return permission.future;
  }

  @override
  Future<void> dispose() async {}
}
