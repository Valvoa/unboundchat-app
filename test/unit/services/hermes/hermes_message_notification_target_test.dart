// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm.dart';
import 'package:unboundchat/services/hermes/hermes_android_fcm_coordinator.dart';

void main() {
  for (final cold in [false, true]) {
    for (final outcome in [
      'found',
      'missing',
      'wrong-chat',
      'signed-out',
      'lookup-failure',
    ]) {
      test(
        'Hermes tap resolves saved message after catch-up: cold=$cold $outcome',
        () async {
          const signal = HermesAndroidFcmSignal.tap(
            eventType: 'unbound_relay_event',
            gatewayId: 'gateway-1',
            channelId: 'channel-1',
            eventId: 'event-1',
            cursor: 5,
          );
          final signals = StreamController<HermesAndroidFcmSignal>();
          final order = <String>[];
          final targets = <(int, int)>[];
          var current = true;
          final coordinator = HermesAndroidFcmCoordinator(
            signalStream: signals.stream,
            loadPendingSignals: () async => cold ? [signal] : [],
            acknowledgeSignal: (_) async => order.add('ack'),
            activeSession: () async => HermesAndroidFcmActiveSession(
              identity: 'account',
              generation: 1,
              synchronizeNow: () async {},
              synchronizeThrough:
                  ({required gatewayId, required cursor}) async {
                    expect(cursor, 5);
                    order.add('sync');
                    return true;
                  },
            ),
            identityIsCurrent: (_, _) => current,
            findConversationId:
                ({required gatewayId, required channelId}) async => 42,
            findNotificationMessage:
                ({
                  required gatewayId,
                  required channelId,
                  required eventId,
                }) async {
                  order.add('lookup');
                  expect(eventId, 'event-1');
                  if (outcome == 'lookup-failure') {
                    throw StateError('lookup failed');
                  }
                  if (outcome == 'signed-out') current = false;
                  return outcome == 'missing'
                      ? null
                      : HermesNotificationMessage(
                          title: 'Synthetic chat',
                          text: 'Synthetic reply',
                          inboundAssistant: true,
                          conversationId: outcome == 'wrong-chat' ? 41 : 42,
                          localMessageId: 7,
                        );
                },
            openConversation: (id) {
              expect(id, 42);
              order.add('chat');
            },
            openMessage: (cid, mid) {
              targets.add((cid, mid));
              order.add('message');
            },
          );
          await coordinator.start();
          if (!cold) {
            signals.add(signal);
            await Future<void>.delayed(Duration.zero);
          }
          await coordinator.waitForIdle();
          if (outcome == 'signed-out') {
            expect(targets, isEmpty);
            expect(order.take(2), ['sync', 'lookup']);
            expect(order, isNot(contains('ack')));
            expect(order, isNot(contains('chat')));
            expect(order, isNot(contains('message')));
          } else if (outcome == 'found') {
            expect(targets, [(42, 7)]);
            expect(order, ['sync', 'lookup', 'message', 'ack']);
          } else {
            expect(targets, isEmpty);
            expect(order, ['sync', 'lookup', 'chat', 'ack']);
          }
          await coordinator.dispose();
          await signals.close();
        },
      );
    }
  }
}
