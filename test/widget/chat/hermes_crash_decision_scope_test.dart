// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger_provider.dart';
import 'package:unboundchat/features/hermes/hermes_outbox.dart';
import 'package:unboundchat/features/hermes/data/hermes_simple_mode_notice_store.dart';
import 'package:unboundchat/shared/widgets/app_canvas.dart';

import '../../helpers/test_app.dart';
import 'helpers/hermes_rich_interaction_fixture.dart';
import 'helpers/hermes_rich_message_fixture.dart';

void main() {
  testWidgets(
    'retained Discard callback cannot act on a replacement chat scope',
    (tester) async {
      FlutterSecureStorage.setMockInitialValues({});
      await initTestPreferences(
        values: {HermesSimpleModeNoticeStore.storageKey: true},
      );
      final fixture = await HermesRichTestFixture.create();
      addTearDown(fixture.dispose);
      final first = ControlledHermesRepository(fixture.repository);
      final second = ControlledHermesRepository(fixture.repository);
      addTearDown(first.dispose);
      addTearDown(second.dispose);
      var decisions = 0;
      Future<void> discard(int id) async {
        expect(id, fixture.failedMessageId);
        decisions++;
      }

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...hermesRichOverrides(fixture, first, first),
            hermesDiscardRecoveryProvider.overrideWithValue(discard),
          ],
          child: withoutMotion(
            AppCanvas(
              child: ChatScreen(conversationId: fixture.conversation.id),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      first.emitRich([
        fixture.richMessages.singleWhere(
          (entry) => entry.message.id == fixture.failedMessageId,
        ),
      ]);
      first.emitDelivery(
        availableDelivery(
          messages: {
            fixture.failedMessageId: HermesMessageDelivery(
              localMessageId: fixture.failedMessageId,
              status: HermesMessageDeliveryStatus.sent,
              canRetry: false,
              canCancel: false,
              recoveryRequestId: 'ab' * 32,
              recoveryState: HermesUnfinishedState.awaitingDecision,
            ),
          },
        ),
      );
      await pumpHermesFrames(tester);
      final button = find.widgetWithText(TextButton, 'Discard');
      await tester.ensureVisible(button);
      await pumpHermesFrames(tester);
      final retained = tester.widget<TextButton>(button).onPressed!;
      await tester.tap(button);
      await pumpHermesFrames(tester);
      expect(decisions, 1);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(ChatScreen)),
        listen: false,
      );
      container.updateOverrides([
        ...hermesRichOverrides(fixture, second, second),
        hermesDiscardRecoveryProvider.overrideWithValue(discard),
      ]);
      await pumpHermesFrames(tester);
      retained();
      await pumpHermesFrames(tester);
      expect(decisions, 1);
      expect(tester.takeException(), isNull);
      await disposeHermesScreen(tester);
    },
  );
}
