// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_attention_route.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/test_database.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  for (final cold in [false, true]) {
    for (final local in [false, true]) {
      test('E2E tap cold=$cold local=$local routes then ACKs', () async {
        final db = createTestDatabase();
        final repository = DriftHermesMessengerRepository(db);
        final conversation = local
            ? await repository.bindChannel(
                gatewayId: 'gw-agent',
                localDeviceId: 'guest-device',
                channelId: 'local-chat',
                displayName: 'private-title-canary',
              )
            : null;
        final signals = StreamController<HermesPushSignal>.broadcast(
          sync: true,
        );
        final logs = <String>[];
        final order = <String>[];
        var fallbackCalls = 0;
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        DesktopAttentionEntrypoint.open = (_) async => fail('ordinary reply');
        addTearDown(() => DesktopAttentionEntrypoint.open = null);
        const tap = HermesPushSignal.tap(
          eventType: 'unbound_relay_event',
          gatewayId: 'gw-agent',
          channelId: 'e2e',
          eventId: 'e2e:device:1:42',
          cursor: 42,
        );
        final coordinator = HermesPushCoordinator(
          signalStream: signals.stream,
          loadPendingSignals: () async => cold ? [tap] : [],
          acknowledgeSignal: (_) async => order.add('ack'),
          activeSession: () async => fail('Guest must not use legacy auth'),
          identityIsCurrent: (_, _) => false,
          findConversationId:
              ({required gatewayId, required channelId}) async =>
                  fail('legacy lookup'),
          openConversation: (id) => order.add('navigate:$id'),
          resolveLocalE2eNavigation: (signal) async {
            final id = await repository.findLatestE2eConversationId(
              signal.gatewayId!,
            );
            if (id == null) return null;
            return (
              conversationId: id,
              desktopAttention: false,
              failureCode: null,
              isCurrent: () => true,
            );
          },
          resolveE2eNavigation: (_) async {
            fallbackCalls++;
            // In the local case the runtime is deliberately unavailable.
            if (local) return null;
            return (
              conversationId: 73,
              desktopAttention: false,
              failureCode: null,
              isCurrent: () => true,
            );
          },
          retryDelays: const [Duration(hours: 1)],
        );
        addTearDown(() async {
          await coordinator.dispose();
          await signals.close();
          await repository.settleIconAssignments();
          await db.close();
        });
        await coordinator.start();
        if (!cold) signals.add(tap);
        await coordinator.waitForIdle();
        expect(order, [
          'navigate:${local ? conversation!.conversationId : 73}',
          'ack',
        ]);
        expect(fallbackCalls, local ? 0 : 1);
        if (!local) {
          expect(
            logs,
            contains(
              allOf(
                contains('reason=local_target_unavailable'),
                contains('errorCode=target_unavailable'),
              ),
            ),
          );
        }
        expect(
          logs,
          contains(
            allOf(
              contains(
                'decision=${local ? 'latest_local' : 'latest_conversation'}',
              ),
              contains('elapsedMs='),
            ),
          ),
        );
        expect(logs.join(), isNot(contains('private-title-canary')));
      });
    }
  }
}
