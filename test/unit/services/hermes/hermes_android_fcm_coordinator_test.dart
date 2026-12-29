// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_attention_route.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm_coordinator.dart';

void main() {
  test(
    'E2E Guest reply waits for runtime and navigates once before ACK',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final signals = StreamController<HermesAndroidFcmSignal>.broadcast(
        sync: true,
      );
      addTearDown(signals.close);
      final order = <String>[];
      var ready = false;
      var ackAttempts = 0;
      const identity = LocalDataIdentity.guest();
      DesktopAttentionEntrypoint.open = (_) async {
        fail('an ordinary reply must not open desktop help');
      };
      addTearDown(() => DesktopAttentionEntrypoint.open = null);
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [_e2eTap()],
        acknowledgeSignal: (_) async {
          order.add('ack');
          if (++ackAttempts == 1) throw StateError('ACK unavailable');
        },
        resolveE2eNavigation: (_) async {
          expect(identity.isGuest, true);
          if (!ready) return null;
          return (
            conversationId: 42,
            desktopAttention: false,
            failureCode: null,
            isCurrent: () => ready,
          );
        },
        activeSession: () async =>
            throw StateError('E2E must not use legacy auth'),
        identityIsCurrent: (_, _) => false,
        findConversationId: ({required gatewayId, required channelId}) async =>
            throw StateError('e2e sentinel is not a channel'),
        openConversation: (id) => order.add('navigate:$id'),
        retryDelays: const [Duration(hours: 1)],
      );
      addTearDown(coordinator.dispose);
      await coordinator.start();
      await coordinator.waitForIdle();
      expect(order, isEmpty);
      expect(
        lines,
        contains(contains('event=api.agent_notification_route.degraded')),
      );
      expect(lines, contains(contains('reason=runtime_not_ready')));
      ready = true;
      await coordinator.retryPending();
      await coordinator.waitForIdle();
      await coordinator.retryPending();
      await coordinator.waitForIdle();
      signals.add(_e2eTap());
      await coordinator.waitForIdle();
      expect(order.first, 'navigate:42');
      expect(order.where((item) => item.startsWith('navigate:')), [
        'navigate:42',
      ]);
      expect(ackAttempts, greaterThanOrEqualTo(2));
      expect(
        lines,
        contains(contains('event=api.agent_notification_route.started')),
      );
      expect(lines, contains(contains('trigger=cold_start')));
      expect(lines, contains(contains('decision=latest_conversation')));
      expect(lines, contains(contains('elapsedMs=')));
    },
  );

  test('E2E timeout logs unknown outcome and retains the native tap', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var acks = 0;
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_e2eTap()],
      acknowledgeSignal: (_) async => acks++,
      resolveE2eNavigation: (_) async =>
          throw TimeoutException('runtime budget'),
      activeSession: () async => null,
      identityIsCurrent: (_, _) => false,
      findConversationId: ({required gatewayId, required channelId}) async =>
          null,
      openConversation: (_) => fail('timed out target must not navigate'),
      retryDelays: const [Duration(hours: 1)],
    );
    addTearDown(coordinator.dispose);
    await coordinator.start();
    await coordinator.waitForIdle();
    expect(acks, 0);
    expect(lines, contains(contains('code=timeout')));
    expect(lines, contains(contains('retained=true')));
  });

  test(
    'running E2E tap retains a refused desktop target and logs failure',
    () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final signals = StreamController<HermesAndroidFcmSignal>.broadcast(
        sync: true,
      );
      addTearDown(signals.close);
      DesktopAttentionEntrypoint.open = (_) async => false;
      addTearDown(() => DesktopAttentionEntrypoint.open = null);
      var acks = 0;
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async => acks++,
        resolveE2eNavigation: (_) async => (
          conversationId: null,
          desktopAttention: true,
          failureCode: null,
          isCurrent: () => true,
        ),
        activeSession: () async => null,
        identityIsCurrent: (_, _) => false,
        findConversationId: ({required gatewayId, required channelId}) async =>
            null,
        openConversation: (_) => fail('desktop tap must not navigate to chat'),
        retryDelays: const [Duration(hours: 1)],
      );
      addTearDown(coordinator.dispose);
      await coordinator.start();
      signals.add(_e2eTap());
      await coordinator.waitForIdle();
      expect(acks, 0);
      expect(lines, contains(contains('trigger=running')));
      expect(
        lines,
        contains(contains('event=api.agent_notification_route.failed')),
      );
      expect(lines, contains(contains('errorCode=target_unavailable')));
    },
  );

  for (final failure in ['binding_removed', 'target_unavailable']) {
    test('E2E terminal $failure logs and ACKs without navigation', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var acknowledged = false;
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: const Stream.empty(),
        loadPendingSignals: () async => [_e2eTap()],
        acknowledgeSignal: (_) async => acknowledged = true,
        resolveE2eNavigation: (_) async => (
          conversationId: null,
          desktopAttention: false,
          failureCode: failure,
          isCurrent: () => true,
        ),
        activeSession: () async => null,
        identityIsCurrent: (_, _) => false,
        findConversationId: ({required gatewayId, required channelId}) async =>
            null,
        openConversation: (_) => fail('terminal failure must not navigate'),
      );
      addTearDown(coordinator.dispose);
      await coordinator.start();
      await coordinator.waitForIdle();
      expect(acknowledged, true);
      expect(
        lines,
        contains(contains('event=api.agent_notification_route.failed')),
      );
      expect(lines, contains(contains('errorCode=$failure')));
    });
  }

  test(
    'authenticated E2E desktop-attention target still opens desktop help',
    () async {
      final order = <String>[];
      DesktopAttentionEntrypoint.open = (binding) async {
        expect(binding, 'gw-agent');
        order.add('desktop');
        return true;
      };
      addTearDown(() => DesktopAttentionEntrypoint.open = null);
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: const Stream.empty(),
        loadPendingSignals: () async => [_e2eTap()],
        acknowledgeSignal: (_) async => order.add('ack'),
        resolveE2eNavigation: (_) async => (
          conversationId: null,
          desktopAttention: true,
          failureCode: null,
          isCurrent: () => true,
        ),
        activeSession: () async => null,
        identityIsCurrent: (_, _) => false,
        findConversationId: ({required gatewayId, required channelId}) async =>
            null,
        openConversation: (_) =>
            fail('desktop content must use desktop entrypoint'),
      );
      addTearDown(coordinator.dispose);
      await coordinator.start();
      await coordinator.waitForIdle();
      expect(order, ['desktop', 'ack']);
    },
  );

  test('tap lookup failure logs its own event and opens the chat', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    var opened = 0;
    var acknowledged = 0;
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_tap()],
      acknowledgeSignal: (_) async => acknowledged++,
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async =>
            true,
      ),
      identityIsCurrent: (_, _) => true,
      findConversationId: ({required gatewayId, required channelId}) async =>
          42,
      findNotificationMessage:
          ({required gatewayId, required channelId, required eventId}) async {
            throw StateError('private lookup detail');
          },
      openConversation: (id) => opened = id,
      openMessage: (_, _) => fail('failed lookup must open the chat'),
    );
    addTearDown(coordinator.dispose);
    await coordinator.start();
    await coordinator.waitForIdle();
    expect(opened, 42);
    expect(acknowledged, 1);
    expect(
      lines,
      contains(contains('event=api.hermes_notification_lookup.degraded')),
    );
    expect(lines, isNot(contains(contains('private lookup detail'))));
    expect(
      lines,
      isNot(contains(contains('event=api.hermes_preview.degraded'))),
    );
  });

  for (final scenario in [
    'wake',
    'tap',
    'anonymous',
    'missing',
    'tool',
    'outbound',
    'open',
    'failure',
  ]) {
    test('local preview: $scenario', () async {
      var caughtUp = false;
      var posts = 0;
      var acks = 0;
      final signal = scenario == 'tap' ? _tap() : _wake();
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: const Stream.empty(),
        loadPendingSignals: () async => [signal],
        acknowledgeSignal: (_) async {
          acks++;
        },
        activeSession: () async => HermesAndroidFcmActiveSession(
          identity: 'a',
          generation: 1,
          synchronizeNow: () async {},
          synchronizeThrough: ({required gatewayId, required cursor}) async {
            caughtUp = true;
            return true;
          },
        ),
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) async =>
            1,
        openConversation: (_) {},
        previewsEnabled: () async => scenario != 'anonymous',
        isConversationOpen: (_) => scenario == 'open',
        findNotificationMessage:
            ({required gatewayId, required channelId, required eventId}) async {
              expect(caughtUp, true);
              expect(
                (gatewayId, channelId, eventId),
                ('gateway-1', 'channel-1', 'event-1'),
              );
              return scenario == 'missing'
                  ? null
                  : HermesNotificationMessage(
                      title: 'Agent chat',
                      text: scenario == 'tool' ? '💻 terminal()' : 'Hello',
                      inboundAssistant: scenario != 'outbound',
                    );
            },
        showPreview: (wake, preview) async {
          posts++;
          expect(preview.title, 'Agent chat');
          expect(preview.text, 'Hello');
          if (scenario == 'failure') throw StateError('native failure');
        },
      );
      await coordinator.start();
      await coordinator.waitForIdle();
      await Future<void>.delayed(Duration.zero);
      expect(posts, ['wake', 'failure'].contains(scenario) ? 1 : 0);
      expect(acks, 1);
      await coordinator.dispose();
    });
  }

  test('coalesces duplicate wakes into one catch-up and one ACK', () async {
    final signals = StreamController<HermesAndroidFcmSignal>.broadcast();
    final syncStarted = Completer<void>();
    final finishSync = Completer<void>();
    var syncCount = 0;
    final acknowledged = <HermesAndroidFcmSignal>[];
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: signals.stream,
      loadPendingSignals: () async => const [],
      acknowledgeSignal: (signal) async => acknowledged.add(signal),
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 4,
        synchronizeNow: () async {
          syncCount++;
          if (!syncStarted.isCompleted) syncStarted.complete();
          await finishSync.future;
        },
        synchronizeThrough: ({required gatewayId, required cursor}) async {
          syncCount++;
          if (!syncStarted.isCompleted) syncStarted.complete();
          await finishSync.future;
          return true;
        },
      ),
      identityIsCurrent: (identity, generation) =>
          identity == 'account-1' && generation == 4,
      findConversationId: ({required gatewayId, required channelId}) async => 9,
      openConversation: (_) {},
    );
    addTearDown(coordinator.dispose);
    addTearDown(signals.close);
    await coordinator.start();

    signals.add(_wake());
    await syncStarted.future;
    signals.add(_wake());
    finishSync.complete();
    await coordinator.waitForIdle();

    expect(syncCount, 1);
    expect(acknowledged, [_wake()]);
  });

  test('resync catches up but never looks up or routes', () async {
    var lookups = 0;
    var routes = 0;
    final acknowledged = <HermesAndroidFcmSignal>[];
    final coordinator = _coordinator(
      pending: const [HermesAndroidFcmSignal.resync()],
      acknowledged: acknowledged,
      onLookup: () => lookups++,
      onRoute: () => routes++,
    );
    addTearDown(coordinator.dispose);

    await coordinator.start();
    await coordinator.waitForIdle();

    expect(lookups, 0);
    expect(routes, 0);
    expect(acknowledged, const [HermesAndroidFcmSignal.resync()]);
  });

  test('tap waits for auth, then syncs before lookup and navigation', () async {
    HermesAndroidFcmActiveSession? session;
    final order = <String>[];
    final acknowledged = <HermesAndroidFcmSignal>[];
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_tap()],
      acknowledgeSignal: (signal) async {
        order.add('ack');
        acknowledged.add(signal);
      },
      activeSession: () async => session,
      identityIsCurrent: (identity, generation) => true,
      findConversationId: ({required gatewayId, required channelId}) async {
        order.add('lookup');
        return 31;
      },
      openConversation: (conversationId) {
        order.add('navigate:$conversationId');
      },
    );
    addTearDown(coordinator.dispose);

    await coordinator.start();
    await coordinator.waitForIdle();
    expect(order, isEmpty);

    session = HermesAndroidFcmActiveSession(
      identity: 'account-1',
      generation: 1,
      synchronizeNow: () async => order.add('sync'),
      synchronizeThrough: ({required gatewayId, required cursor}) async {
        order.add('sync');
        return true;
      },
    );
    await coordinator.retryPending();
    await coordinator.waitForIdle();

    expect(order, ['sync', 'lookup', 'navigate:31', 'ack']);
    expect(acknowledged, [_tap()]);
  });

  test(
    'failed sync and changed identity retain a tap and never route',
    () async {
      var fail = true;
      var currentGeneration = 8;
      var routes = 0;
      final acknowledged = <HermesAndroidFcmSignal>[];
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: const Stream.empty(),
        loadPendingSignals: () async => [_tap()],
        acknowledgeSignal: (signal) async => acknowledged.add(signal),
        activeSession: () async => HermesAndroidFcmActiveSession(
          identity: 'account-1',
          generation: 7,
          synchronizeNow: () async {
            if (fail) throw StateError('offline');
          },
          synchronizeThrough: ({required gatewayId, required cursor}) async {
            if (fail) throw StateError('offline');
            return true;
          },
        ),
        identityIsCurrent: (identity, generation) =>
            generation == currentGeneration,
        findConversationId: ({required gatewayId, required channelId}) async =>
            2,
        openConversation: (_) => routes++,
      );
      addTearDown(coordinator.dispose);

      await coordinator.start();
      await coordinator.waitForIdle();
      expect(acknowledged, isEmpty);

      fail = false;
      await coordinator.retryPending();
      await coordinator.waitForIdle();
      expect(routes, 0);
      expect(acknowledged, isEmpty);

      currentGeneration = 7;
      await coordinator.retryPending();
      await coordinator.waitForIdle();
      expect(routes, 1);
      expect(acknowledged, [_tap()]);
    },
  );

  test('a late local binding opens the tapped chat', () async {
    var routes = 0;
    var lookups = 0;
    var landings = 0;
    final acknowledged = <HermesAndroidFcmSignal>[];
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_tap()],
      acknowledgeSignal: (signal) async => acknowledged.add(signal),
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async =>
            true,
      ),
      identityIsCurrent: (_, _) => true,
      findConversationId: ({required gatewayId, required channelId}) async {
        lookups++;
        return lookups == 2 ? 42 : null;
      },
      openConversation: (id) {
        expect(id, 42);
        routes++;
      },
      openHermesLanding: () => landings++,
      retryDelays: const [Duration(milliseconds: 1)],
    );
    addTearDown(coordinator.dispose);

    await coordinator.start();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    await coordinator.waitForIdle();

    expect(lookups, 2);
    expect(routes, 1);
    expect(landings, 0);
    expect(acknowledged, [_tap()]);
  });

  test(
    'a tap without a binding lands in Hermes after bounded retries',
    () async {
      var lookups = 0;
      var landings = 0;
      final acknowledged = <HermesAndroidFcmSignal>[];
      final coordinator = HermesAndroidFcmCoordinator(
        signalStream: const Stream.empty(),
        loadPendingSignals: () async => [_tap()],
        acknowledgeSignal: (signal) async => acknowledged.add(signal),
        activeSession: () async => HermesAndroidFcmActiveSession(
          identity: 'account-1',
          generation: 1,
          synchronizeNow: () async {},
          synchronizeThrough: ({required gatewayId, required cursor}) async =>
              true,
        ),
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) async {
          lookups++;
          return null;
        },
        openConversation: (_) => fail('must not open an absent chat'),
        openHermesLanding: () => landings++,
        retryDelays: const [Duration(milliseconds: 1)],
      );
      addTearDown(coordinator.dispose);

      await coordinator.start();
      await Future<void>.delayed(const Duration(milliseconds: 50));
      await coordinator.waitForIdle();

      expect(lookups, 4);
      expect(landings, 1);
      expect(acknowledged, [_tap()]);
    },
  );

  test('disposing during lookup cancels tap navigation', () async {
    final lookupStarted = Completer<void>();
    final finishLookup = Completer<int?>();
    var landings = 0;
    var routes = 0;
    var acknowledgements = 0;
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_tap()],
      acknowledgeSignal: (_) async => acknowledgements++,
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async =>
            true,
      ),
      identityIsCurrent: (_, _) => true,
      findConversationId: ({required gatewayId, required channelId}) {
        lookupStarted.complete();
        return finishLookup.future;
      },
      openConversation: (_) => routes++,
      openHermesLanding: () => landings++,
    );

    final started = coordinator.start();
    await lookupStarted.future;
    final disposed = coordinator.dispose();
    finishLookup.complete(42);
    await started;
    await disposed;

    expect(routes, 0);
    expect(landings, 0);
    expect(acknowledgements, 0);
  });

  test('a transient catch-up miss retries the durable tap by itself', () async {
    var attempts = 0;
    final acknowledged = <HermesAndroidFcmSignal>[];
    final routed = Completer<void>();
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_tap()],
      acknowledgeSignal: (signal) async => acknowledged.add(signal),
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async {
          attempts++;
          return attempts > 1;
        },
      ),
      identityIsCurrent: (identity, generation) => true,
      findConversationId: ({required gatewayId, required channelId}) async =>
          41,
      openConversation: (_) {
        if (!routed.isCompleted) routed.complete();
      },
      retryDelays: const [Duration(milliseconds: 1)],
    );
    addTearDown(coordinator.dispose);

    await coordinator.start();
    await routed.future.timeout(const Duration(seconds: 1));
    await coordinator.waitForIdle();

    expect(attempts, 2);
    expect(acknowledged, [_tap()]);
  });

  test('a failed native ACK retries only the ACK after routing', () async {
    var synchronizations = 0;
    var lookups = 0;
    var routes = 0;
    var acknowledgementAttempts = 0;
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [_tap()],
      acknowledgeSignal: (signal) async {
        acknowledgementAttempts++;
        if (acknowledgementAttempts == 1) {
          throw StateError('native storage unavailable');
        }
      },
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async {
          synchronizations++;
          return true;
        },
      ),
      identityIsCurrent: (identity, generation) => true,
      findConversationId: ({required gatewayId, required channelId}) async {
        lookups++;
        return 41;
      },
      openConversation: (_) => routes++,
      retryDelays: const [Duration(hours: 1)],
    );
    addTearDown(coordinator.dispose);

    await coordinator.start();
    await coordinator.waitForIdle();
    expect(
      (synchronizations, lookups, routes, acknowledgementAttempts),
      (1, 1, 1, 2),
    );
  });

  test('one stale hint does not block an independent gateway hint', () async {
    final blocked = _tap();
    const independent = HermesAndroidFcmSignal.wake(
      eventType: 'unbound_relay_event',
      gatewayId: 'gateway-2',
      channelId: 'channel-2',
      eventId: 'event-2',
      cursor: 2,
    );
    final attemptedGateways = <String>[];
    final acknowledged = <HermesAndroidFcmSignal>[];
    final coordinator = HermesAndroidFcmCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [blocked, independent],
      acknowledgeSignal: (signal) async => acknowledged.add(signal),
      activeSession: () async => HermesAndroidFcmActiveSession(
        identity: 'account-1',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async {
          attemptedGateways.add(gatewayId);
          return gatewayId == 'gateway-2';
        },
      ),
      identityIsCurrent: (identity, generation) => true,
      findConversationId: ({required gatewayId, required channelId}) async =>
          41,
      openConversation: (_) {},
      retryDelays: const [Duration(hours: 1)],
    );
    addTearDown(coordinator.dispose);

    await coordinator.start();
    await coordinator.waitForIdle();

    expect(attemptedGateways, containsAllInOrder(['gateway-1', 'gateway-2']));
    expect(
      attemptedGateways.where((gateway) => gateway == 'gateway-2'),
      hasLength(1),
    );
    expect(acknowledged, [independent]);
  });
}

HermesAndroidFcmCoordinator _coordinator({
  required List<HermesAndroidFcmSignal> pending,
  required List<HermesAndroidFcmSignal> acknowledged,
  int? conversationId = 1,
  void Function()? onLookup,
  void Function()? onRoute,
}) {
  return HermesAndroidFcmCoordinator(
    signalStream: const Stream.empty(),
    loadPendingSignals: () async => pending,
    acknowledgeSignal: (signal) async => acknowledged.add(signal),
    activeSession: () async => HermesAndroidFcmActiveSession(
      identity: 'account-1',
      generation: 1,
      synchronizeNow: () async {},
      synchronizeThrough: ({required gatewayId, required cursor}) async => true,
    ),
    identityIsCurrent: (identity, generation) => true,
    findConversationId: ({required gatewayId, required channelId}) async {
      onLookup?.call();
      return conversationId;
    },
    openConversation: (_) => onRoute?.call(),
  );
}

HermesAndroidFcmSignal _wake() => const HermesAndroidFcmSignal.wake(
  eventType: 'unbound_relay_event',
  gatewayId: 'gateway-1',
  channelId: 'channel-1',
  eventId: 'event-1',
  cursor: 1,
);

HermesAndroidFcmSignal _tap() => const HermesAndroidFcmSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'gateway-1',
  channelId: 'channel-1',
  eventId: 'event-1',
  cursor: 1,
);

HermesAndroidFcmSignal _e2eTap() => const HermesAndroidFcmSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'gw-agent',
  channelId: 'e2e',
  eventId: 'e2e:abababababababababababababababab:1:42',
  cursor: 42,
);
