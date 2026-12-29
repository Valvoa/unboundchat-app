// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _tap = HermesPushSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'gw-private-sentinel',
  channelId: 'private-channel-sentinel',
  eventId: 'private-event-sentinel',
  cursor: 42,
);

void main() {
  for (final wait in ['session', 'cursor', 'queue']) {
    testWidgets('warm local tap commits before $wait catch-up or retries', (
      tester,
    ) async {
      final signals = StreamController<HermesPushSignal>.broadcast(sync: true);
      final admission = NotificationRouteAdmission();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final router = GoRouter(
        routes: [
          GoRoute(path: '/', builder: (_, _) => const SizedBox()),
          GoRoute(
            path: '/chat/42',
            builder: (_, _) => const Text('Local chat'),
          ),
        ],
      );
      await tester.pumpWidget(MaterialApp.router(routerConfig: router));
      final catchUp = Completer<bool>();
      var ready = false;
      var acks = 0;
      final coordinator = HermesPushCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async {
          acks++;
        },
        activeSession: () async => wait == 'session' && !ready
            ? null
            : HermesPushActiveSession(
                identity: 'owner',
                generation: 1,
                synchronizeNow: () async {},
                synchronizeThrough:
                    ({required gatewayId, required cursor}) async =>
                        wait == 'queue' ? catchUp.future : ready,
              ),
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) async =>
            42,
        resolveLocalNavigation: (_) async => (
          conversationId: 42,
          desktopAttention: false,
          failureCode: null,
          isCurrent: () => true,
        ),
        openConversation: (id) => admission.go(router, '/chat/$id'),
        acceptNotification: admission.accept,
        routeNotification: admission.run,
      );
      await coordinator.start();
      if (wait == 'queue') {
        signals.add(
          const HermesPushSignal.wake(
            eventType: 'unbound_relay_event',
            gatewayId: 'gw-other',
            channelId: 'other',
            eventId: 'other',
            cursor: 1,
          ),
        );
        await tester.pump();
      }
      signals.add(_tap);
      // pump() flushes microtasks and route commitment without advancing time.
      await tester.pump();
      await tester.pump();
      expect(router.state.uri.path, '/chat/42');
      expect(admission.pending, isFalse);
      expect(acks, 0, reason: 'Catch-up is still required before durable ACK');
      if (wait != 'queue') {
        await tester.pump(const Duration(seconds: 1));
        expect(logs.join(), contains('decision=retry_started'));
        expect(logs.join(), contains('delayMs=1000'));
      }
      ready = true;
      catchUp.complete(true);
      unawaited(coordinator.retryPending());
      await tester.pump();
      expect(acks, wait == 'queue' ? 2 : 1);
      final joined = logs.join('\n');
      for (final stage in [
        'tap_received',
        'admission',
        'local_target_lookup',
        'coordinator_queue',
        'route_committed',
      ]) {
        expect(joined, contains('decision=$stage'));
      }
      final stages = logs.where((line) => line.contains('decision=')).toList();
      expect(
        stages.where((line) => line.contains('operationId=')).length,
        greaterThanOrEqualTo(5),
      );
      expect(joined, contains('durationMs='));
      expect(joined, contains('elapsedMs='));
      for (final secret in [
        'private-sentinel',
        'private-channel-sentinel',
        'private-event-sentinel',
      ]) {
        expect(joined, isNot(contains(secret)));
      }
      await tester.runAsync(() async {
        await coordinator.dispose();
        await signals.close();
      });
      addTearDown(router.dispose);
      addTearDown(admission.dispose);
      addTearDown(AppLogger.instance.clearSessionSink);
    });
  }

  for (final message in [
    'missing',
    'matching',
    'wrong_chat',
    'generation_changed',
  ]) {
    testWidgets('local message $message needs no remote arrival', (
      tester,
    ) async {
      final signals = StreamController<HermesPushSignal>.broadcast(sync: true);
      final opened = <(int, int?)>[];
      var current = true;
      var sessionReady = false;
      var acks = 0;
      final routeFences = <bool>[];
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      final coordinator = HermesPushCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async {
          acks++;
        },
        activeSession: () async => !sessionReady
            ? null
            : HermesPushActiveSession(
                identity: 'owner',
                generation: 1,
                synchronizeNow: () async {},
                synchronizeThrough:
                    ({required gatewayId, required cursor}) async => true,
              ),
        identityIsCurrent: (_, _) => current,
        findConversationId: ({required gatewayId, required channelId}) async =>
            fail('must use the local path'),
        resolveLocalNavigation: (_) async => (
          conversationId: 42,
          desktopAttention: false,
          failureCode: null,
          isCurrent: () => current,
        ),
        findNotificationMessage:
            ({required gatewayId, required channelId, required eventId}) async {
              if (message == 'generation_changed') current = false;
              return message == 'missing'
                  ? null
                  : HermesNotificationMessage(
                      conversationId: message == 'wrong_chat' ? 99 : 42,
                      localMessageId: 7,
                      title: 'private-title-sentinel',
                      text: 'private-message-sentinel',
                      inboundAssistant: true,
                    );
            },
        openLocalConversation: (id, messageId, isCurrent) {
          routeFences.add(isCurrent());
          opened.add((id, messageId));
        },
        openConversation: (_) => fail('must preserve local route fence'),
      );
      await coordinator.start();
      signals.add(_tap);
      await tester.pump();
      expect(
        opened,
        message == 'generation_changed'
            ? isEmpty
            : [(42, message == 'matching' ? 7 : null)],
      );
      expect(acks, 0);
      expect(routeFences, everyElement(isTrue));
      expect(logs.join(), isNot(contains('private-title-sentinel')));
      expect(logs.join(), isNot(contains('private-message-sentinel')));
      sessionReady = true;
      unawaited(coordinator.retryPending());
      await tester.pump();
      await tester.runAsync(() async {
        await coordinator.dispose();
        await signals.close();
      });
      AppLogger.instance.clearSessionSink();
    });
  }

  for (final target in ['missing', 'stale']) {
    testWidgets('$target local binding cannot navigate and retains fallback', (
      tester,
    ) async {
      final signals = StreamController<HermesPushSignal>.broadcast(sync: true);
      final opened = <int>[];
      var landing = 0;
      final coordinator = HermesPushCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async {},
        activeSession: () async => HermesPushActiveSession(
          identity: 'owner',
          generation: 1,
          synchronizeNow: () async {},
          synchronizeThrough: ({required gatewayId, required cursor}) async =>
              true,
        ),
        identityIsCurrent: (_, _) => target != 'stale',
        findConversationId: ({required gatewayId, required channelId}) async =>
            null,
        resolveLocalNavigation: (_) async => target == 'missing'
            ? null
            : (
                conversationId: 42,
                desktopAttention: false,
                failureCode: null,
                isCurrent: () => false,
              ),
        openConversation: opened.add,
        openHermesLanding: () {
          landing++;
        },
      );
      await coordinator.start();
      signals.add(_tap);
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        unawaited(coordinator.retryPending());
        await tester.pump();
      }
      expect(opened, isEmpty);
      expect(landing, target == 'missing' ? 1 : 0);
      await tester.runAsync(() async {
        await coordinator.dispose();
        await signals.close();
      });
    });
  }

  testWidgets(
    'legacy path spends exactly 1+2+4 seconds awaiting session readiness',
    (tester) async {
      final signals = StreamController<HermesPushSignal>.broadcast(sync: true);
      var attempts = 0;
      final opened = <int>[];
      final coordinator = HermesPushCoordinator(
        signalStream: signals.stream,
        loadPendingSignals: () async => [],
        acknowledgeSignal: (_) async {},
        activeSession: () async => ++attempts < 4
            ? null
            : HermesPushActiveSession(
                identity: 'owner',
                generation: 1,
                synchronizeNow: () async {},
                synchronizeThrough:
                    ({required gatewayId, required cursor}) async => true,
              ),
        identityIsCurrent: (_, _) => true,
        findConversationId: ({required gatewayId, required channelId}) async =>
            42,
        openConversation: opened.add,
      );
      await coordinator.start();
      signals.add(_tap);
      await tester.pump();
      expect(attempts, 1);
      for (final delay in [1, 2]) {
        await tester.pump(Duration(seconds: delay));
        expect(opened, isEmpty);
      }
      await tester.pump(const Duration(milliseconds: 3999));
      expect(opened, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(opened, [42]);
      expect(attempts, 4);
      await tester.runAsync(() async {
        await coordinator.dispose();
        await signals.close();
      });
    },
  );
}
