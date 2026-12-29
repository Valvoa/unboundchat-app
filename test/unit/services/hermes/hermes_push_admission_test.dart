// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/navigation/notification_route_admission.dart';
import 'package:unboundchat/home_shell_notification_initialization.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _tap = HermesPushSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'gateway',
  channelId: 'channel',
  eventId: 'tap',
  cursor: 2,
);

HermesPushCoordinator _coordinator({
  required Future<List<HermesPushSignal>> Function() load,
  Future<HermesPushActiveSession?> Function()? session,
  void Function() Function()? accept,
}) => HermesPushCoordinator(
  signalStream: const Stream.empty(),
  loadPendingSignals: load,
  acknowledgeSignal: (_) async {},
  activeSession: session ?? () async => null,
  identityIsCurrent: (_, _) => true,
  findConversationId: ({required gatewayId, required channelId}) async => null,
  openConversation: (_) {},
  acceptNotification: accept,
);

void main() {
  test(
    'discovery admits every pending tap before remote drain finishes',
    () async {
      final pending = Completer<List<HermesPushSignal>>();
      final relay = Completer<HermesPushActiveSession?>();
      final admission = NotificationRouteAdmission()..beginStartup();
      final coordinator = _coordinator(
        load: () => pending.future,
        session: () => relay.future,
        accept: admission.accept,
      );
      var admitted = false;
      final startup = coordinator.start();
      unawaited(
        coordinator.admitted.then((_) {
          admitted = true;
          admission.completeStartup();
        }),
      );
      await Future<void>.delayed(Duration.zero);
      expect(admitted, isFalse);
      pending.complete([_tap]);
      await coordinator.admitted;
      expect(admitted, isTrue);
      expect(admission.revision, 1);
      expect(
        admission.pending,
        isTrue,
        reason: 'Tap owns admission after discovery',
      );
      expect(relay.isCompleted, isFalse);
      await expectLater(coordinator.start(), throwsStateError);
      relay.complete(null);
      await startup;
      await coordinator.dispose();
      admission.dispose();
    },
  );

  test(
    'discovery failure settles admission and logs once at startup owner',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final admission = NotificationRouteAdmission()..beginStartup();
      final coordinator = _coordinator(
        load: () async => throw StateError('load'),
      );
      final startup = initializeHomeShellAgentNotifications(
        coordinator.start,
        isCurrent: () => true,
      );
      await coordinator.admitted;
      admission.completeStartup();
      await startup;
      expect(admission.pending, isFalse);
      expect(
        logs.where(
          (line) => line.contains(
            'event=agent.run_notification_initialization.failed',
          ),
        ),
        hasLength(1),
      );
      await expectLater(coordinator.start(), throwsStateError);
      await coordinator.dispose();
      admission.dispose();
    },
  );

  test(
    'dispose settles admission even while discovery is unresolved',
    () async {
      final pending = Completer<List<HermesPushSignal>>();
      var accepts = 0;
      final coordinator = _coordinator(
        load: () => pending.future,
        accept: () {
          accepts++;
          return () {};
        },
      );
      final startup = coordinator.start();
      await coordinator.dispose();
      await coordinator.admitted;
      pending.complete([_tap]);
      await startup;
      expect(accepts, 0);
      await expectLater(coordinator.start(), throwsStateError);
    },
  );
}
