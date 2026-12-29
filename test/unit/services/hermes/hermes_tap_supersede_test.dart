// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

HermesPushSignal _tap(int id) => HermesPushSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'private-gateway-sentinel',
  channelId: 'private-channel-sentinel',
  eventId: 'private-event-sentinel-$id',
  cursor: id,
);

HermesE2eNavigationTarget _target(int id) => (
  conversationId: id,
  desktopAttention: false,
  failureCode: null,
  isCurrent: () => true,
);

void main() {
  for (final pause in ['target', 'message', 'navigate']) {
    testWidgets('newer tap wins reverse $pause completion', (tester) async {
      final harness = _Harness(pause);
      await harness.coordinator.start();
      harness.signals.add(_tap(1));
      await tester.pump();
      expect(harness.opened, isEmpty);
      harness.signals.add(_tap(2));
      await tester.pump();
      expect(harness.opened, [2]);
      expect(
        harness.admission.pending,
        isFalse,
        reason: 'Superseded work must release admission before it completes',
      );
      expect(harness.acks, isEmpty, reason: 'Catch-up must precede ACK');
      harness.resume();
      await tester.pump();
      expect(harness.opened, [2], reason: 'The older tap must never navigate');
      expect(
        harness.logs.where((line) => line.contains('decision=tap_superseded')),
        hasLength(1),
      );
      expect(harness.logs.join(), isNot(contains('private-')));
      harness.syncReady = true;
      unawaited(harness.coordinator.retryPending());
      await tester.pump();
      expect(harness.acks, [1, 2]);
      expect(harness.order, ['sync:1', 'ack:1', 'sync:2', 'ack:2']);
      unawaited(harness.coordinator.retryPending());
      await tester.pump();
      expect(harness.opened, [2]);
      expect(harness.acks, [1, 2], reason: 'Neither tap remains pending');
      await harness.close(tester);
    });
  }

  testWidgets('normal completion opens newer tap and drains both', (
    tester,
  ) async {
    final harness = _Harness('target');
    await harness.coordinator.start();
    harness.signals.add(_tap(1));
    await tester.pump();
    harness.resume();
    await tester.pump();
    expect(harness.opened, [1]);
    harness.signals.add(_tap(2));
    await tester.pump();
    expect(harness.opened, [1, 2]);
    expect(harness.admission.pending, isFalse);
    harness.syncReady = true;
    unawaited(harness.coordinator.retryPending());
    await tester.pump();
    expect(harness.acks, [1, 2]);
    expect(harness.order, ['sync:1', 'ack:1', 'sync:2', 'ack:2']);
    unawaited(harness.coordinator.retryPending());
    await tester.pump();
    expect(harness.opened, [1, 2]);
    expect(harness.acks, [1, 2]);
    await harness.close(tester);
  });
}

class _Harness {
  _Harness(this.pause) {
    AppLogger.instance.installSessionSink(logs.add);
    coordinator = HermesPushCoordinator(
      signalStream: signals.stream,
      loadPendingSignals: () async => [],
      acknowledgeSignal: (signal) async {
        acks.add(signal.cursor!);
        order.add('ack:${signal.cursor}');
      },
      activeSession: () async => HermesPushActiveSession(
        identity: 'owner',
        generation: 1,
        synchronizeNow: () async {},
        synchronizeThrough: ({required gatewayId, required cursor}) async {
          if (!syncReady) return false;
          order.add('sync:$cursor');
          return true;
        },
      ),
      identityIsCurrent: (_, _) => true,
      findConversationId: ({required gatewayId, required channelId}) async =>
          fail('Superseded taps must never enter fallback navigation'),
      resolveLocalNavigation: (signal) async {
        if (signal.cursor == 1 && pause == 'target') await gate.future;
        return _target(signal.cursor!);
      },
      findNotificationMessage:
          ({required gatewayId, required channelId, required eventId}) async {
            if (eventId == _tap(1).eventId && pause == 'message') {
              await gate.future;
            }
            return null;
          },
      openLocalConversation: (id, messageId, isCurrent) async {
        if (id == 1 && pause == 'navigate') await gate.future;
        if (isCurrent()) opened.add(id);
      },
      openConversation: (_) => fail('Must use guarded local navigation'),
      acceptNotification: admission.accept,
      routeNotification: admission.run,
      retryDelays: const [Duration(hours: 1)],
    );
  }

  final String pause;
  final gate = Completer<void>();
  final signals = StreamController<HermesPushSignal>.broadcast(sync: true);
  final admission = NotificationRouteAdmission();
  final opened = <int>[];
  final acks = <int>[];
  final order = <String>[];
  final logs = <String>[];
  var syncReady = false;
  late final HermesPushCoordinator coordinator;

  void resume() => gate.complete();

  Future<void> close(WidgetTester tester) async {
    await tester.runAsync(() async {
      await coordinator.dispose();
      await signals.close();
    });
    admission.dispose();
    AppLogger.instance.clearSessionSink();
  }
}
