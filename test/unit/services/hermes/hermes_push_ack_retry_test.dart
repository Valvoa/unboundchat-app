// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

const _tap = HermesPushSignal.tap(
  eventType: 'unbound_relay_event',
  gatewayId: 'gateway',
  channelId: 'channel',
  eventId: 'event',
  cursor: 42,
);

void main() {
  for (final local in [false, true]) {
    testWidgets(
      '${local ? 'local' : 'ordinary'} tap retries only a failed ACK',
      (tester) async {
        final signals = StreamController<HermesPushSignal>.broadcast(
          sync: true,
        );
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        var sessionReady = false;
        var sessions = 0;
        var synchronizations = 0;
        var localLookups = 0;
        var lookups = 0;
        var routes = 0;
        var admissions = 0;
        var acknowledgements = 0;
        final coordinator = HermesPushCoordinator(
          signalStream: signals.stream,
          loadPendingSignals: () async => [],
          acknowledgeSignal: (_) async {
            if (++acknowledgements == 1) throw StateError('ACK unavailable');
          },
          activeSession: () async {
            sessions++;
            return !sessionReady
                ? null
                : HermesPushActiveSession(
                    identity: 'owner',
                    generation: 1,
                    synchronizeNow: () async {},
                    synchronizeThrough:
                        ({required gatewayId, required cursor}) async {
                          synchronizations++;
                          return true;
                        },
                  );
          },
          identityIsCurrent: (_, _) => true,
          findConversationId: ({required gatewayId, required channelId}) async {
            lookups++;
            return 42;
          },
          resolveLocalNavigation: !local
              ? null
              : (_) async {
                  localLookups++;
                  return (
                    conversationId: 42,
                    desktopAttention: false,
                    failureCode: null,
                    isCurrent: () => true,
                  );
                },
          openConversation: (_) => routes++,
          routeNotification: (route) async {
            admissions++;
            await route();
          },
          retryDelays: const [Duration(hours: 1)],
        );
        await coordinator.start();
        signals.add(_tap);
        await tester.pump();
        expect(routes, local ? 1 : 0);
        expect(synchronizations, 0);
        expect(
          acknowledgements,
          0,
          reason: 'Local navigation still needs catch-up',
        );

        sessionReady = true;
        unawaited(coordinator.retryPending());
        await tester.pump();
        expect((synchronizations, routes, acknowledgements), (1, 1, 1));
        expect((localLookups, lookups), local ? (1, 0) : (0, 1));
        expect(logs.join(), contains('sync.hermes_session.degraded'));
        final sessionsBeforeRetry = sessions;
        final admissionsBeforeRetry = admissions;

        sessionReady = false;
        unawaited(coordinator.retryPending());
        await tester.pump();
        expect((synchronizations, routes, acknowledgements), (1, 1, 2));
        expect((localLookups, lookups), local ? (1, 0) : (0, 1));
        expect(sessions, sessionsBeforeRetry);
        expect(admissions, admissionsBeforeRetry);
        unawaited(coordinator.retryPending());
        await tester.pump();
        expect(
          acknowledgements,
          2,
          reason: 'The successful ACK drains the tap',
        );

        await tester.runAsync(() async {
          await coordinator.dispose();
          await signals.close();
        });
      },
    );
  }
}
