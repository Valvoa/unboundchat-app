// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/backend_build_profile.dart';
import 'package:unboundchat/services/e2e/protocol/protocol.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_push_wake.dart';
import 'package:unboundchat/services/hermes/hermes_e2e_runtime.dart';
import 'package:unboundchat/services/hermes/hermes_ios_apns.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_relay_client.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/deployment_fixtures.dart';
import '../../../helpers/hermes_runtime_fixture.dart';

const _nonce = '11111111-1111-4111-8111-111111111111';
const _record = <String, Object>{
  'type': 'tap',
  'event_type': 'unbound_relay_event',
  'gateway_id': 'gateway',
  'channel_id': 'channel',
  'event_id': 'event',
  'cursor': '42',
  'nonce': _nonce,
};
const _token = <String, Object>{
  'provider': 'apns',
  'value': '0123456789abcdef',
  'environment': 'sandbox',
  'topic': 'com.marko.unboundchat',
};

void main() {
  BackendBuildProfile? previousProfile;
  setUp(() {
    previousProfile = BackendBuildProfile.debugSelectedOverride;
    BackendBuildProfile.debugSelectedOverride = DeploymentFixtures.production;
  });
  tearDown(() => BackendBuildProfile.debugSelectedOverride = previousProfile);
  TestWidgetsFlutterBinding.ensureInitialized();
  test(
    'real method channel carries original context and exact native ACK',
    () async {
      const channel = MethodChannel('$hermesIosApnsChannelName/methods');
      final calls = <MethodCall>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            calls.add(call);
            return switch (call.method) {
              'currentToken' => _token,
              'pendingSignals' => [_record],
              'acknowledge' => true,
              'requestAuthorization' => false,
              _ => null,
            };
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      // Only the event source is synthetic; production MethodChannel invocations
      // still use Flutter's binary messenger and codec.
      final platform = _Platform(
        methods: (method, args) => channel.invokeMethod<Object?>(method, args),
      );
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final token = await bridge.currentToken();
      expect(token?.provider, HermesPushProvider.apns);
      expect(token?.environment, 'sandbox');
      expect(token?.topic, 'com.marko.unboundchat');
      expect(calls.map((call) => call.method), [
        'currentToken',
      ]); // No automatic permission prompt.
      final signals = await bridge.pendingSignals();
      expect(signals.single.nativeRecordNonce, _nonce);
      await bridge.acknowledge(signals.single);
      expect(calls.last.arguments, _record);
      expect(await bridge.requestAuthorization(), isFalse);
    },
  );
  for (final type in ['wake', 'tap']) {
    test(
      'E2E $type survives native dispatch, journal replay and exact ACK',
      () async {
        final record = <String, Object>{
          ..._record,
          'type': type,
          'gateway_id': 'gw-test',
          'channel_id': 'e2e',
          'event_id': 'e2e:${'ab' * 16}:3:42',
          'transport': 'e2e_v1',
        };
        final platform = _Platform(
          methods: (method, args) async => method == 'pendingSignals'
              ? [record]
              : args == null
              ? false
              : true,
        );
        final bridge = HermesIosApnsBridge(platform: platform);
        addTearDown(bridge.dispose);
        final dispatched = bridge.signals.first;
        platform.controller.add({'type': 'signal', 'signal': record});
        final signal = await dispatched;
        expect(signal.e2e, isTrue);
        expect(signal.toPlatformMap(), Map.of(record)..remove('nonce'));
        expect((await bridge.pendingSignals()).single, signal);
        await bridge.acknowledge(signal);
        expect(platform.calls.last.$1, 'acknowledge');
        expect(platform.calls.last.$2, record);
      },
    );
  }
  test(
    'refresh and removal retain Apple context without legacy synthesis',
    () async {
      final platform = _Platform();
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final changes = <HermesPushToken?>[];
      final subscription = bridge.tokenChanges.listen(changes.add);
      addTearDown(subscription.cancel);
      platform.controller.add({'type': 'token', 'token': _token});
      platform.controller.add({
        'type': 'token',
        'token': {..._token, 'environment': 'production'},
      });
      platform.controller.add({
        'type': 'token',
        'token': {'provider': 'apns', 'value': '0123456789abcdef'},
      });
      platform.controller.add({'type': 'unavailable'});
      await Future<void>.delayed(Duration.zero);
      expect(changes.map((token) => token?.environment), [
        'sandbox',
        'production',
        null,
      ]);
    },
  );
  test(
    'malformed context and bounds refuse before returning a registration',
    () async {
      for (final value in [
        {..._token, 'environment': 'development'},
        {..._token, 'topic': 'foreign'},
        {..._token, 'value': '123'},
        {..._token, 'value': '0' * 4098},
        {..._token, 'value': 'g' * 16},
      ]) {
        final platform = _Platform(methods: (_, args) async => value);
        final bridge = HermesIosApnsBridge(platform: platform);
        await expectLater(bridge.currentToken(), throwsStateError);
        await bridge.dispose();
      }
    },
  );
  test(
    'pending journal is bounded and old ACK cannot delete a replacement',
    () async {
      final platform = _Platform(
        methods: (method, args) async =>
            method == 'pendingSignals' ? [_record] : false,
      );
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final signal = (await bridge.pendingSignals()).single;
      await expectLater(bridge.acknowledge(signal), throwsStateError);
      await expectLater(
        bridge.acknowledge(const HermesPushSignal.resync()),
        throwsStateError,
      );
      expect(
        platform.calls.where((call) => call.$1 == 'acknowledge').length,
        1,
      );
      for (final journal in [
        List.filled(65, _record),
        [_record, _record],
        [
          {..._record, 'nonce': 'foreign'},
        ],
      ]) {
        final bad = HermesIosApnsBridge(
          platform: _Platform(methods: (_, args) async => journal),
        );
        await expectLater(bad.pendingSignals(), throwsStateError);
        await bad.dispose();
      }
    },
  );
  test(
    'transient native token failure is not revocation and dispose is joined',
    () async {
      final held = Completer<Object?>();
      var closes = 0;
      final platform = _Platform(
        methods: (_, args) => held.future,
        onClose: () {
          closes++;
        },
      );
      final bridge = HermesIosApnsBridge(platform: platform);
      final read = bridge.currentToken();
      final observed = expectLater(read, throwsStateError);
      var closed = false;
      final close = bridge.dispose().then((_) {
        closed = true;
      });
      await Future<void>.delayed(Duration.zero);
      expect(closed, isFalse);
      held.complete(_token);
      await observed;
      await close;
      await bridge.dispose();
      expect(closes, 1);
      await expectLater(bridge.pendingSignals(), throwsStateError);
    },
  );
  test(
    'event cancellation failure still joins original native work and all cleanup',
    () async {
      final held = Completer<Object?>();
      final cancellationFailure = StateError(
        'Synthetic event cancellation failure',
      );
      var cancels = 0;
      var closes = 0;
      final platform = _Platform(
        methods: (_, args) => held.future,
        onCancel: () async {
          cancels++;
          throw cancellationFailure;
        },
        onClose: () {
          closes++;
        },
      );
      final bridge = HermesIosApnsBridge(platform: platform);
      var signalClosed = false;
      var tokenClosed = false;
      final signals = bridge.signals.listen(
        (_) {},
        onDone: () {
          signalClosed = true;
        },
      );
      final tokens = bridge.tokenChanges.listen(
        (_) {},
        onDone: () {
          tokenClosed = true;
        },
      );
      final readObserved = expectLater(bridge.currentToken(), throwsStateError);
      final disposal = bridge.dispose();
      expect(identical(disposal, bridge.dispose()), isTrue);
      var settled = false;
      final closeObserved =
          expectLater(disposal, throwsA(same(cancellationFailure))).then((_) {
            settled = true;
          });
      await Future<void>.delayed(Duration.zero);
      expect(cancels, 1);
      expect(settled, isFalse);
      expect(closes, 0);
      expect(signalClosed, isFalse);
      await expectLater(bridge.pendingSignals(), throwsStateError);
      expect(platform.calls.length, 1);
      held.complete(_token);
      await readObserved;
      await closeObserved;
      expect(closes, 1);
      expect(signalClosed, isTrue);
      expect(tokenClosed, isTrue);
      await signals.cancel();
      await tokens.cancel();
    },
  );
  test(
    'all original cleanup failures remain observable after held native failure',
    () async {
      final held = Completer<Object?>();
      final cancellationFailure = StateError('Synthetic cancellation failure');
      final nativeFailure = StateError('Synthetic native failure');
      final platformFailure = StateError('Synthetic platform disposal failure');
      var closes = 0;
      final bridge = HermesIosApnsBridge(
        platform: _Platform(
          methods: (_, args) => held.future,
          onCancel: () async {
            throw cancellationFailure;
          },
          onClose: () {
            closes++;
            throw platformFailure;
          },
        ),
      );
      final readObserved = expectLater(
        bridge.currentToken(),
        throwsA(same(nativeFailure)),
      );
      final disposal = bridge.dispose();
      var settled = false;
      final closeObserved =
          expectLater(
            disposal,
            throwsA(
              isA<HermesIosApnsCloseFailure>()
                  .having(
                    (error) => error.failures,
                    'original failures',
                    unorderedEquals([
                      cancellationFailure,
                      nativeFailure,
                      platformFailure,
                    ]),
                  )
                  .having(
                    (error) => error.stackTraces.length,
                    'original stacks',
                    3,
                  )
                  .having(
                    (error) => error.toString(),
                    'sanitized diagnostic',
                    'APNs cleanup failed (3 steps)',
                  ),
            ),
          ).then((_) {
            settled = true;
          });
      await Future<void>.delayed(Duration.zero);
      expect(settled, isFalse);
      expect(closes, 0);
      held.completeError(nativeFailure);
      await readObserved;
      await closeObserved;
      expect(closes, 1);
      expect(identical(disposal, bridge.dispose()), isTrue);
    },
  );
  for (final changed in [false, true]) {
    test(
      'E2E cold tap routes and ACKs only in its current account changed=$changed',
      () async {
        final record = <String, Object>{
          ..._record,
          'gateway_id': 'gw-test',
          'channel_id': 'e2e',
          'event_id': 'e2e:${'ab' * 16}:3:42',
          'transport': 'e2e_v1',
        };
        final resolved = Completer<HermesE2eNavigationTarget?>();
        final actions = <String>[];
        var current = true;
        final platform = _Platform(
          methods: (method, args) async =>
              method == 'pendingSignals' ? [record] : true,
        );
        final bridge = HermesIosApnsBridge(platform: platform);
        final coordinator = HermesPushCoordinator(
          signalStream: bridge.signals,
          loadPendingSignals: bridge.pendingSignals,
          acknowledgeSignal: (signal) async {
            await bridge.acknowledge(signal);
            actions.add('ack');
          },
          activeSession: () async => fail('E2E tap must not use legacy sync'),
          identityIsCurrent: (_, generation) => false,
          findConversationId:
              ({required gatewayId, required channelId}) async =>
                  fail('E2E tap must not use legacy lookup'),
          openConversation: (id) {
            expect(id, 7);
            actions.add('route');
          },
          resolveLocalE2eNavigation: (signal) {
            expect(signal.e2e, isTrue);
            expect(signal.nativeRecordNonce, _nonce);
            actions.add('resolve');
            return resolved.future;
          },
        );
        final work = coordinator.start();
        await Future<void>.delayed(Duration.zero);
        expect(actions, ['resolve']);
        if (changed) current = false;
        resolved.complete((
          conversationId: 7,
          desktopAttention: false,
          failureCode: null,
          isCurrent: () => current,
        ));
        await work;
        expect(
          actions,
          changed
              ? everyElement('resolve')
              : equals(['resolve', 'route', 'ack']),
        );
        if (!changed) expect(platform.calls.last.$2, record);
        await coordinator.dispose();
        await bridge.dispose();
      },
    );
  }
  for (final changed in [false, true]) {
    test(
      'opaque cold tap joins verified catch-up and exact identity before route/ACK changed=$changed',
      () async {
        final caughtUp = Completer<bool>();
        final identity = Object();
        var current = true;
        final actions = <String>[];
        final platform = _Platform(
          methods: (method, args) async =>
              method == 'pendingSignals' ? [_record] : true,
        );
        final bridge = HermesIosApnsBridge(platform: platform);
        final coordinator = HermesPushCoordinator(
          signalStream: bridge.signals,
          loadPendingSignals: bridge.pendingSignals,
          acknowledgeSignal: (signal) async {
            await bridge.acknowledge(signal);
            actions.add('ack');
          },
          activeSession: () async => HermesPushActiveSession(
            identity: identity,
            generation: 1,
            synchronizeNow: () async {},
            synchronizeThrough: ({required gatewayId, required cursor}) {
              expect(gatewayId, 'gateway');
              expect(cursor, 42);
              actions.add('catch-up');
              return caughtUp.future;
            },
          ),
          identityIsCurrent: (owner, generation) =>
              identical(owner, identity) && generation == 1 && current,
          findConversationId: ({required gatewayId, required channelId}) async {
            actions.add('lookup');
            return 7;
          },
          openConversation: (id) {
            expect(id, 7);
            actions.add('route');
          },
        );
        final work = coordinator.start();
        await Future<void>.delayed(Duration.zero);
        expect(actions, ['catch-up']);
        if (changed) current = false;
        caughtUp.complete(true);
        await work;
        expect(
          actions,
          changed ? ['catch-up'] : ['catch-up', 'lookup', 'route', 'ack'],
        );
        await coordinator.dispose();
        await bridge.dispose();
      },
    );
  }
  test(
    'captured E2E wake catches up and acknowledges the exact record',
    () async {
      final record = _wake('gw-test', 'ab' * 16, 3, 42);
      final journal = [record];
      final platform = _journal(journal);
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final actions = <String>[];
      final coordinator = _wakeCoordinator(bridge, (signal, released) async {
        expect(signal.nativeRecordNonce, _nonce);
        actions.add('catch-up');
        return () => true;
      });
      addTearDown(coordinator.dispose);

      await coordinator.start();
      expect(actions, ['catch-up']);
      expect(_acks(platform), [record]);
      expect(journal, isEmpty);
    },
  );
  for (final scenario in [
    'received',
    'later cursor',
    'wrong endpoint',
    'wrong epoch',
    'missing route',
    'retired',
    'owner changed',
    'unavailable owner',
    'protected read failed',
    'deferred history',
    'acknowledgment refused',
  ]) {
    test('journal E2E wake checks committed receipt: $scenario', () async {
      const binding = 'gw-vector';
      var ownerAvailable = true;
      final f = await runtimeTestFixture(
        requireOwner: () {
          if (scenario == 'protected read failed') {
            throw StateError('protected_read_failed');
          }
        },
      );
      addTearDown(() async {
        await f.runtime.close();
        await f.runtime.repository.settleIconAssignments();
        await f.db.close();
      });
      final hasRoute = ![
        'missing route',
        'retired',
        'protected read failed',
      ].contains(scenario);
      if (hasRoute) await f.runtime.start(runtimeTestRoutes);
      final b = await _binding(f.runtime, binding);
      final before = await _through(b);
      if (scenario == 'retired') await b.store.retire();
      if (scenario == 'received' || scenario == 'owner changed') {
        await f.mailbox.reply('device_scope', {
          'endpoint': b.endpoint,
          'scope': mailboxScope,
        });
      }
      final deferred = mailboxTextEvent(1);
      if (scenario == 'deferred history') {
        await f.mailbox.reply('event', deferred);
        f.mailbox.history.clear();
      }
      final cursor = switch (scenario) {
        'received' ||
        'owner changed' ||
        'deferred history' => f.mailbox.envelopes.last['header']['seq'] as int,
        'later cursor' => before + 100,
        _ => before > 0 ? before : 1,
      };
      final record = _wake(
        binding,
        scenario == 'wrong endpoint' ? 'ff' * 16 : b.endpoint,
        scenario == 'wrong epoch' ? b.epoch + 1 : b.epoch,
        cursor,
      );
      final earlier = _wake(binding, b.endpoint, b.epoch, before, _otherNonce);
      final journal = [if (scenario == 'later cursor') earlier, record];
      var refuseAck = scenario == 'acknowledgment refused';
      final platform = _journal(journal, refuse: () => refuseAck);
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final log = _captureLog();
      final coordinator = _wakeCoordinator(
        bridge,
        (signal, released) => catchUpHermesE2eWake(
          signal,
          released: released,
          currentRuntime: () =>
              ownerAvailable && scenario != 'unavailable owner'
              ? f.runtime
              : null,
        ),
      );
      addTearDown(coordinator.dispose);

      final entered = Completer<void>();
      final release = Completer<void>();
      if (scenario == 'owner changed') {
        f.mailbox.fetchEntered = entered;
        f.mailbox.holdFetch = release;
      }
      final started = coordinator.start();
      if (scenario == 'owner changed') {
        try {
          await entered.future.timeout(const Duration(seconds: 2));
          ownerAvailable = false;
        } finally {
          release.complete();
        }
      }
      await started;
      await coordinator.waitForIdle();
      final acknowledged = [
        'received',
        'retired',
        'deferred history',
      ].contains(scenario);
      expect(_acks(platform), switch (scenario) {
        'later cursor' => [earlier],
        'acknowledgment refused' => allOf(isNotEmpty, everyElement(record)),
        _ => acknowledged ? [record] : isEmpty,
      });
      expect(journal, acknowledged ? isEmpty : [record]);
      if (scenario == 'acknowledgment refused') {
        expect(log, contains(contains('event=sync.hermes_session.degraded')));
        final refusedAttempts = _acks(platform).length;
        refuseAck = false;
        await coordinator.retryPending();
        expect(_acks(platform).length, refusedAttempts + 1);
        expect(_acks(platform).last, record);
        expect(journal, isEmpty);
      } else if (!acknowledged) {
        expect(log, contains(contains('event=api.e2e_wake.degraded')));
      } else {
        expect(log, contains(contains('event=api.e2e_native_wake.ok')));
      }
      if (scenario == 'protected read failed') {
        expect(log, contains(contains('event=api.e2e_wake.failed')));
      }
      if (scenario == 'received' || scenario == 'owner changed') {
        expect(cursor, greaterThan(before));
        expect(await _through(b), greaterThanOrEqualTo(cursor));
      }
      if (scenario == 'deferred history') {
        // The ACK never waits for history; join the runtime's own recovery.
        await f.runtime.tick(binding: binding);
        expect((await b.store.readSnapshot())['deferredEvents'], {
          deferred['eventId']: deferred,
        });
        expect(await f.db.select(f.db.messages).get(), isEmpty);
        f.mailbox.history.add(deferred);
        await f.runtime.close();
        final restarted = HermesE2eRuntime(
          identity: f.runtime.identity,
          requireCurrent: () {},
          connect: f.runtime.connect,
          repository: f.runtime.repository,
        );
        addTearDown(restarted.close);
        await restarted.start(runtimeTestRoutes);
        expect(
          (await f.db.select(f.db.messages).get()).single.content,
          deferred['content'],
        );
        expect((await b.store.readSnapshot())['deferredEvents'], isEmpty);
        expect(_acks(platform).length, 1);
      }
    });
  }
  test('journal E2E wake ACKs while its deferred history is pending', () async {
    const binding = 'gw-vector';
    const hangGuard = Duration(seconds: 5);
    final f = await runtimeTestFixture();
    addTearDown(() async {
      await f.runtime.close();
      await f.runtime.repository.settleIconAssignments();
      await f.db.close();
    });
    await f.runtime.start(runtimeTestRoutes);
    final b = await _binding(f.runtime, binding);
    final initial = await _through(b);

    final event = mailboxTextEvent(1);
    await f.mailbox.reply('event', event);
    final cursor = f.mailbox.envelopes.last['header']['seq'] as int;
    expect(cursor, greaterThan(initial));
    final laterCursor = cursor + 100;
    final covered = _wake(binding, b.endpoint, b.epoch, cursor);
    final later = _wake(binding, b.endpoint, b.epoch, laterCursor, _otherNonce);
    final journal = [covered, later];
    final acknowledged = Completer<void>();
    final platform = _journal(
      journal,
      acknowledged: (removed) {
        if (identical(removed, covered)) acknowledged.complete();
      },
    );
    final bridge = HermesIosApnsBridge(platform: platform);
    addTearDown(bridge.dispose);
    final log = _captureLog();
    final coordinator = _wakeCoordinator(
      bridge,
      (signal, released) => catchUpHermesE2eWake(
        signal,
        released: released,
        currentRuntime: () => f.runtime,
      ),
    );
    addTearDown(coordinator.dispose);

    final historyHeld = Completer<void>();
    final releaseHistory = Completer<void>();
    final previousRequests = f.mailbox.requests.length;
    f.mailbox.afterFetchBatchBuilt = () async {
      final requests = f.mailbox.requests.skip(previousRequests);
      if (!requests.any((request) => request['operation'] == 'events')) return;
      historyHeld.complete();
      await releaseHistory.future;
    };
    Future<void> recoverHistory() async {
      await f.runtime.tick(binding: binding);
      // A periodic tick may have already fetched before the event was queued.
      if (!historyHeld.isCompleted) await f.runtime.tick(binding: binding);
    }

    final recovery = recoverHistory();
    Future<void>? started;
    try {
      await historyHeld.future.timeout(hangGuard);
      expect(f.mailbox.readers, 1);
      expect(f.mailbox.fetchAfters.last, cursor);
      expect(f.mailbox.envelopes.last['header']['seq'], greaterThan(cursor));
      final received = await b.store.readSnapshot();
      expect(received['streams'][b.connector]['through'], cursor);
      expect(received['deferredEvents'], {event['eventId']: event});
      expect(await f.db.select(f.db.messages).get(), isEmpty);

      started = coordinator.start();
      await acknowledged.future.timeout(
        hangGuard,
        onTimeout: () => fail('No exact WAKE ACK while its history was held'),
      );
      expect(f.mailbox.readers, 1);
      expect(_acks(platform), [covered]);
      expect(journal, [later]);
    } finally {
      f.mailbox.afterFetchBatchBuilt = null;
      releaseHistory.complete();
      await Future.wait([recovery, ?started]).timeout(hangGuard);
      await coordinator.waitForIdle().timeout(hangGuard);
    }
    expect(_acks(platform), [covered]);
    expect(journal, [later]);
    final settled = await b.store.readSnapshot();
    expect(settled['streams'][b.connector]['through'], lessThan(laterCursor));
    expect(settled['deferredEvents'], isEmpty);
    expect(
      (await f.db.select(f.db.messages).get()).single.content,
      event['content'],
    );
    expect(log, contains(contains('event=api.e2e_wake.degraded')));
  });
  test(
    'journal E2E wake ACKs a committed cursor while another binding polls',
    () async {
      const bindingA = 'gw-vector';
      const bindingB = 'gw-1';
      final a = await runtimeTestFixture();
      addTearDown(() async {
        await a.runtime.close();
        await a.runtime.repository.settleIconAssignments();
        await a.db.close();
      });
      final b = await runtimeTestFixture(binding: bindingB, reset: false);
      addTearDown(() async {
        await b.runtime.close();
        await b.runtime.repository.settleIconAssignments();
        await b.db.close();
      });
      final runtime = HermesE2eRuntime(
        identity: a.runtime.identity,
        repository: a.runtime.repository,
        requireCurrent: a.runtime.requireCurrent,
        connect:
            ({
              required url,
              required binding,
              required endpoint,
              required sign,
              required epoch,
              required routing,
              pairId,
              now,
            }) async => switch (binding) {
              bindingA => a.mailbox,
              bindingB => b.mailbox,
              _ => fail('Unexpected mailbox binding'),
            },
      );
      addTearDown(runtime.close);
      await runtime.start({
        ...runtimeTestRoutes,
        bindingB: runtimeTestRoutes[bindingA],
      });

      final target = await _binding(runtime, bindingA);
      final before = await _through(target);
      await a.mailbox.reply('device_scope', {
        'endpoint': target.endpoint,
        'scope': mailboxScope,
      });
      final cursor = a.mailbox.envelopes.last['header']['seq'] as int;
      await runtime.tick();
      expect(cursor, greaterThan(before));
      expect(await _through(target), greaterThanOrEqualTo(cursor));
      final uncoveredCursor = (await _through(target)) + 100;
      final covered = _wake(bindingA, target.endpoint, target.epoch, cursor);
      final uncovered = _wake(
        bindingA,
        target.endpoint,
        target.epoch,
        uncoveredCursor,
        _otherNonce,
      );
      final journal = [covered, uncovered];
      final acknowledged = Completer<void>();
      final platform = _journal(
        journal,
        acknowledged: (removed) {
          if (identical(removed, covered)) acknowledged.complete();
        },
      );
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final log = _captureLog();
      final coordinator = _wakeCoordinator(
        bridge,
        (signal, released) => catchUpHermesE2eWake(
          signal,
          released: released,
          currentRuntime: () => runtime,
        ),
      );
      addTearDown(coordinator.dispose);

      final entered = b.mailbox.fetchEntered = Completer<void>();
      final release = b.mailbox.holdFetch = Completer<void>();
      final previousFetches = b.mailbox.fetchAfters.length;
      final polling = runtime.tick();
      Future<void>? started;
      const hangGuard = Duration(seconds: 5);
      try {
        await entered.future.timeout(hangGuard);
        expect(b.mailbox.fetchAfters.length, greaterThan(previousFetches));
        expect(b.mailbox.readers, 1);
        expect(await _through(target), greaterThanOrEqualTo(cursor));

        started = coordinator.start();
        await acknowledged.future.timeout(
          hangGuard,
          onTimeout: () => fail('No exact ACK for A while B was polling'),
        );
        expect(release.isCompleted, isFalse);
        expect(b.mailbox.readers, 1);
        expect(_acks(platform), [covered]);
        expect(journal, [uncovered]);
      } finally {
        release.complete();
        await polling;
        await started;
        await coordinator.waitForIdle();
      }
      expect(await _through(target), lessThan(uncoveredCursor));
      expect(_acks(platform), [covered]);
      expect(journal, [uncovered]);
      expect(log, contains(contains('event=api.e2e_wake.degraded')));
    },
  );
  for (final holdWake in [true, false]) {
    test(
      'remote E2E tap on another binding (wake ${holdWake ? 'held' : 'released'})',
      () async {
        const guard = Duration(seconds: 5);
        const bindingA = 'gw-a';
        const bindingB = 'gw-b';
        const conversationB = 7;
        final wake = _wake(bindingA, 'ab' * 16, 3, 42);
        final tap = <String, Object>{
          ..._wake(bindingB, 'cd' * 16, 3, 43, _otherNonce),
          'type': 'tap',
        };
        final journal = [wake];
        final bothAcknowledged = Completer<void>();
        var acknowledgments = 0;
        final platform = _journal(
          journal,
          acknowledged: (_) {
            if (++acknowledgments == 2) bothAcknowledged.complete();
          },
        );
        final bridge = HermesIosApnsBridge(platform: platform);
        addTearDown(bridge.dispose);
        final wakeEntered = Completer<HermesPushSignal>();
        final releaseWake = Completer<void>();
        final localMiss = Completer<void>();
        final remoteEntered = Completer<HermesPushSignal>();
        final remoteTarget = Completer<HermesE2eNavigationTarget>();
        final opened = <int>[];
        final coordinator = HermesPushCoordinator(
          signalStream: bridge.signals,
          loadPendingSignals: bridge.pendingSignals,
          acknowledgeSignal: bridge.acknowledge,
          activeSession: () async => fail('E2E entered legacy sync'),
          identityIsCurrent: (_, _) => false,
          findConversationId:
              ({required gatewayId, required channelId}) async =>
                  fail('E2E entered legacy lookup'),
          openConversation: opened.add,
          catchUpE2eWake: (signal, released) async {
            if (!wakeEntered.isCompleted) wakeEntered.complete(signal);
            if (holdWake) await releaseWake.future;
            return () => true;
          },
          resolveLocalE2eNavigation: (signal) async {
            expect(signal.gatewayId, bindingB);
            if (!localMiss.isCompleted) localMiss.complete();
            return null;
          },
          resolveE2eNavigation: (signal) {
            if (!remoteEntered.isCompleted) remoteEntered.complete(signal);
            return remoteTarget.future;
          },
          retryDelays: const [Duration(hours: 1)],
        );
        addTearDown(coordinator.dispose);

        final started = coordinator.start();
        try {
          final capturedWake = await wakeEntered.future.timeout(guard);
          expect(capturedWake.gatewayId, bindingA);
          expect(capturedWake.nativeRecordNonce, wake['nonce']);
          if (!holdWake) await started.timeout(guard);
          journal.add(tap);
          platform.controller.add({'type': 'signal', 'signal': tap});
          await localMiss.future.timeout(guard);
          final resolving = await remoteEntered.future.timeout(
            guard,
            onTimeout: () => fail('B did not enter remote resolution'),
          );
          expect(resolving.gatewayId, bindingB);
          expect(resolving.nativeRecordNonce, tap['nonce']);
          if (holdWake) {
            expect(releaseWake.isCompleted, isFalse);
            expect(journal, contains(wake));
          }
          expect(opened, isEmpty);
        } finally {
          releaseWake.complete();
          remoteTarget.complete((
            conversationId: conversationB,
            desktopAttention: false,
            failureCode: null,
            isCurrent: () => true,
          ));
          await started.timeout(guard);
          await coordinator.waitForIdle().timeout(guard);
        }
        await bothAcknowledged.future.timeout(guard);
        expect(opened, [conversationB]);
        expect(_acks(platform), unorderedEquals([wake, tap]));
        expect(journal, isEmpty);
      },
    );
  }
  test(
    'replacement tap for a held wake opens once and ACKs only its record',
    () async {
      const guard = Duration(seconds: 5);
      final wake = _wake('gw-test', 'ab' * 16, 3, 42);
      final tap = <String, Object>{
        ...wake,
        'type': 'tap',
        'nonce': _otherNonce,
      };
      final journal = [wake];
      final tapAcknowledged = Completer<void>();
      final platform = _journal(
        journal,
        acknowledged: (removed) {
          if (identical(removed, tap)) tapAcknowledged.complete();
        },
      );
      final bridge = HermesIosApnsBridge(platform: platform);
      addTearDown(bridge.dispose);
      final wakeEntered = Completer<void>();
      final releaseWake = Completer<void>();
      final opened = <int>[];
      final coordinator = HermesPushCoordinator(
        signalStream: bridge.signals,
        loadPendingSignals: bridge.pendingSignals,
        acknowledgeSignal: bridge.acknowledge,
        activeSession: () async => fail('E2E entered legacy sync'),
        identityIsCurrent: (_, _) => false,
        findConversationId: ({required gatewayId, required channelId}) async =>
            fail('E2E entered legacy lookup'),
        openConversation: opened.add,
        catchUpE2eWake: (signal, released) async {
          expect(signal.nativeRecordNonce, _nonce);
          wakeEntered.complete();
          await releaseWake.future;
          return () => true;
        },
        resolveLocalE2eNavigation: (signal) async {
          expect(signal.nativeRecordNonce, _otherNonce);
          return (
            conversationId: 7,
            desktopAttention: false,
            failureCode: null,
            isCurrent: () => true,
          );
        },
        retryDelays: const [Duration(hours: 1)],
      );
      addTearDown(coordinator.dispose);

      final started = coordinator.start();
      try {
        await wakeEntered.future.timeout(guard);
        journal.add(tap);
        platform.controller.add({'type': 'signal', 'signal': tap});
        await tapAcknowledged.future.timeout(
          guard,
          onTimeout: () => fail('Replacement tap waited for the held wake'),
        );
        expect(opened, [7]);
        expect(_acks(platform), [tap]);
      } finally {
        releaseWake.complete();
        await started.timeout(guard);
        await coordinator.waitForIdle().timeout(guard);
      }
      expect(opened, [7]);
      expect(_acks(platform), [tap]);
      expect(journal, [wake]);
    },
  );
  test('same-key wake replacing one in its native ACK is retried', () async {
    const guard = Duration(seconds: 5);
    final wake = _wake('gw-test', 'ab' * 16, 3, 42);
    final replacement = _wake('gw-test', 'ab' * 16, 3, 42, _otherNonce);
    final journal = [wake];
    final replacementAcknowledged = Completer<void>();
    final platform = _journal(
      journal,
      acknowledged: (removed) {
        if (identical(removed, replacement)) replacementAcknowledged.complete();
      },
    );
    final bridge = HermesIosApnsBridge(platform: platform);
    addTearDown(bridge.dispose);
    final ackEntered = Completer<void>();
    final releaseAck = Completer<void>();
    final caughtUp = <String?>[];
    final coordinator = HermesPushCoordinator(
      signalStream: bridge.signals,
      loadPendingSignals: bridge.pendingSignals,
      acknowledgeSignal: (signal) async {
        if (signal.nativeRecordNonce == _nonce) {
          ackEntered.complete();
          await releaseAck.future;
        }
        await bridge.acknowledge(signal);
      },
      activeSession: () async => fail('Wake entered legacy sync'),
      identityIsCurrent: (_, _) => false,
      findConversationId: ({required gatewayId, required channelId}) async =>
          fail('Wake looked up a legacy conversation'),
      openConversation: (_) => fail('Wake navigated'),
      catchUpE2eWake: (signal, released) async {
        caughtUp.add(signal.nativeRecordNonce);
        return () => true;
      },
      retryDelays: const [Duration(milliseconds: 1)],
    );
    addTearDown(coordinator.dispose);

    final started = coordinator.start();
    try {
      await ackEntered.future.timeout(guard);
      journal.add(replacement);
      platform.controller.add({'type': 'signal', 'signal': replacement});
      // The replacement's drain finds its key held and returns first.
      await Future<void>.delayed(Duration.zero);
    } finally {
      releaseAck.complete();
    }
    await started.timeout(guard);
    await replacementAcknowledged.future.timeout(
      guard,
      onTimeout: () => fail('Replacement stayed pending without a retry'),
    );
    await coordinator.waitForIdle().timeout(guard);
    expect(caughtUp, [_nonce, _otherNonce]);
    expect(_acks(platform), [wake, replacement]);
    expect(journal, isEmpty);
  });
}

const _otherNonce = '22222222-2222-4222-8222-222222222222';

Map<String, Object> _wake(
  String binding,
  String endpoint,
  int epoch,
  int cursor, [
  String nonce = _nonce,
]) => {
  ..._record,
  'type': 'wake',
  'gateway_id': binding,
  'channel_id': 'e2e',
  'event_id': 'e2e:$endpoint:$epoch:$cursor',
  'cursor': '$cursor',
  'transport': 'e2e_v1',
  'nonce': nonce,
};

/// Native journal double: an ACK removes only an identical original record.
_Platform _journal(
  List<Map<String, Object>> journal, {
  bool Function()? refuse,
  void Function(Map<String, Object> removed)? acknowledged,
}) => _Platform(
  methods: (method, args) async {
    if (method == 'pendingSignals') return List.of(journal);
    if (method != 'acknowledge' ||
        args is! Map<Object?, Object?> ||
        (refuse?.call() ?? false)) {
      return false;
    }
    final index = journal.indexWhere((row) => mapEquals(row, args));
    if (index < 0) return false;
    final removed = journal.removeAt(index);
    acknowledged?.call(removed);
    return true;
  },
);

List<Object?> _acks(_Platform platform) => [
  for (final call in platform.calls)
    if (call.$1 == 'acknowledge') call.$2,
];

List<String> _captureLog() {
  final log = <String>[];
  AppLogger.instance.installSessionSink(log.add);
  addTearDown(AppLogger.instance.clearSessionSink);
  return log;
}

/// A wake owner that fails on every navigation, preview or legacy sync path.
HermesPushCoordinator _wakeCoordinator(
  HermesIosApnsBridge bridge,
  Future<bool Function()?> Function(HermesPushSignal, Future<void>) catchUp,
) => HermesPushCoordinator(
  signalStream: bridge.signals,
  loadPendingSignals: bridge.pendingSignals,
  acknowledgeSignal: bridge.acknowledge,
  activeSession: () async => fail('Wake entered legacy sync'),
  identityIsCurrent: (_, _) => false,
  findConversationId: ({required gatewayId, required channelId}) async =>
      fail('Wake looked up a legacy conversation'),
  openConversation: (_) => fail('Wake navigated'),
  findNotificationMessage:
      ({required gatewayId, required channelId, required eventId}) async =>
          fail('Wake looked up a preview'),
  resolveE2eNavigation: (_) async => fail('Wake resolved a tap'),
  catchUpE2eWake: catchUp,
  retryDelays: const [Duration(hours: 1)],
);

typedef _Binding = ({
  SecureProtocolStore store,
  String endpoint,
  int epoch,
  String connector,
});

Future<_Binding> _binding(HermesE2eRuntime runtime, String binding) async {
  final store = SecureProtocolStore(
    identity: runtime.identity,
    binding: binding,
    requireCurrent: () {},
  );
  final keys = BindingKeys(
    store.related(ProtocolRecord.authority),
    readOnly: true,
  );
  final list = (await store.readSnapshot())['list']['body'];
  return (
    store: store,
    endpoint: (await keys.publicDevice())['id'] as String,
    epoch: list['epoch'] as int,
    connector: list['connector']['id'] as String,
  );
}

Future<int> _through(_Binding binding) async =>
    (await binding.store
            .readSnapshot())['streams']?[binding.connector]?['through']
        as int? ??
    0;

final class _Platform implements HermesIosApnsPlatform {
  _Platform({this.methods, this.onClose, FutureOr<void> Function()? onCancel})
    : controller = onCancel == null
          ? StreamController<Object?>.broadcast()
          : StreamController<Object?>(onCancel: onCancel);
  final Future<Object?> Function(String, Object?)? methods;
  final void Function()? onClose;
  final StreamController<Object?> controller;
  final calls = <(String, Object?)>[];
  @override
  Stream<Object?> get events => controller.stream;
  @override
  Future<Object?> invokeMethod(String method, [Object? arguments]) {
    calls.add((method, arguments));
    return methods?.call(method, arguments) ?? Future.value(null);
  }

  @override
  Future<void> dispose() async {
    await controller.close();
    onClose?.call();
  }
}
