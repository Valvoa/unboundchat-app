// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:unboundchat/features/desktop_takeover/application/desktop_attention_route.dart';
import 'package:unboundchat/features/desktop_takeover/domain/desktop_viewer.dart';
import 'package:unboundchat/services/hermes/hermes_push_coordinator.dart';
import 'package:unboundchat/services/hermes/hermes_push_signal.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  for (final failed in [false, true]) {
    testWidgets(
      'mailbox attention tap resolves help then routes: failure=$failed',
      (tester) async {
        late BuildContext entry;
        var resolved = false, acked = 0;
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final router = GoRouter(
          routes: [
            GoRoute(
              path: '/',
              builder: (context, _) {
                entry = context;
                return const SizedBox();
              },
            ),
            GoRoute(
              path: '/desktop-help/:binding/:help',
              builder: (_, _) => const Text('Viewer'),
            ),
          ],
        );
        addTearDown(router.dispose);
        await tester.pumpWidget(MaterialApp.router(routerConfig: router));
        DesktopAttentionEntrypoint.open = (binding) async {
          await openDesktopAttention(
            entry,
            resolveCurrentHelp: () async {
              resolved = true;
              if (failed) throw StateError('private-help-content');
              return DesktopHelpTarget(binding, 'opaque');
            },
          );
          return true;
        };
        addTearDown(() => DesktopAttentionEntrypoint.open = null);
        final coordinator = HermesPushCoordinator(
          signalStream: const Stream.empty(),
          loadPendingSignals: () async => [
            const HermesPushSignal.tap(
              eventType: 'unbound_relay_event',
              gatewayId: 'gw-test',
              channelId: 'e2e',
              eventId: 'e2e:device:1:1',
              cursor: 1,
            ),
          ],
          acknowledgeSignal: (_) async {
            acked++;
          },
          activeSession: () async =>
              throw StateError('legacy_session_must_not_open'),
          identityIsCurrent: (_, _) => true,
          findConversationId:
              ({required gatewayId, required channelId}) async => null,
          openConversation: (_) => fail('must use the desktop viewer'),
          // The authenticated E2E owner marks a desktop-attention wake; only
          // that target may open desktop help (ordinary replies open chats).
          resolveE2eNavigation: (_) async => (
            conversationId: null,
            desktopAttention: true,
            failureCode: null,
            isCurrent: () => true,
          ),
        );
        await tester.runAsync(() async {
          await coordinator.start();
          await coordinator.waitForIdle();
        });
        await tester.pumpAndSettle();
        await tester.runAsync(coordinator.dispose);
        expect(resolved, isTrue);
        expect(acked, failed ? 0 : 1);
        expect(find.text('Viewer'), failed ? findsNothing : findsOneWidget);
        expect(
          logs.join(),
          contains(
            failed
                ? 'agent.desktop_operation.failed'
                : 'agent.desktop_operation.ok',
          ),
        );
        if (failed) {
          expect(logs.join(), contains('errorCode=desktop_operation_failed'));
          expect(logs.join(), contains('errorType=StateError'));
        }
        expect(logs.join(), isNot(contains('private-help-content')));
      },
    );
  }

  testWidgets('an ordinary E2E reply tap opens its conversation, not help', (
    tester,
  ) async {
    var helpOpened = false, acked = 0;
    final opened = <int>[];
    DesktopAttentionEntrypoint.open = (_) async {
      helpOpened = true;
      return true;
    };
    addTearDown(() => DesktopAttentionEntrypoint.open = null);
    final coordinator = HermesPushCoordinator(
      signalStream: const Stream.empty(),
      loadPendingSignals: () async => [
        const HermesPushSignal.tap(
          eventType: 'unbound_relay_event',
          gatewayId: 'gw-test',
          channelId: 'e2e',
          eventId: 'e2e:device:1:1',
          cursor: 1,
        ),
      ],
      acknowledgeSignal: (_) async {
        acked++;
      },
      activeSession: () async =>
          throw StateError('legacy_session_must_not_open'),
      identityIsCurrent: (_, _) => true,
      findConversationId: ({required gatewayId, required channelId}) async =>
          null,
      openConversation: opened.add,
      resolveE2eNavigation: (_) async => (
        conversationId: 42,
        desktopAttention: false,
        failureCode: null,
        isCurrent: () => true,
      ),
    );
    await tester.runAsync(() async {
      await coordinator.start();
      await coordinator.waitForIdle();
    });
    await tester.runAsync(coordinator.dispose);
    expect(helpOpened, isFalse);
    expect(opened, [42]);
    expect(acked, 1);
  });
}
