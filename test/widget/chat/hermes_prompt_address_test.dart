// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/hermes/hermes_conversation_address.dart';
import 'package:unboundchat/features/hermes/hermes_interactive_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_prompt.dart';

import '../../helpers/test_app.dart';
import '../../helpers/hermes_native_controls_fixture.dart' show address;

void main() {
  testWidgets(
    'address change fences late prompt result without changing approval UI',
    (tester) async {
      final pending = Completer<HermesPromptAnswerActionResult>();
      final owner = Object();
      final prompt = HermesPrompt(
        promptId: 'prompt-id',
        body: 'Allow the operation?',
        kind: HermesPromptKind.approval,
        options: const [HermesPromptOption(id: 'once', label: 'Allow once')],
        state: HermesPromptState.open,
        ownerEvidence: HermesPromptOwnerEvidence.matching,
        selectedOptionId: null,
        pendingAnswer: null,
      );
      Widget app(HermesConversationAddress route) => createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesPromptCard(
            conversationAddress: route,
            promptLocalMessageId: 41,
            prompt: prompt,
            promptOwner: owner,
            onAnswer: (_, _) => pending.future,
          ),
        ),
      );
      await tester.pumpWidget(app(address));
      expect(find.text('Allow once'), findsOneWidget);
      await tester.tap(find.text('Allow once'));
      await tester.pump();
      await tester.pumpWidget(
        app(
          const HermesConversationAddress(
            gatewayId: 'gateway',
            rootChannelId: 'root',
            remoteConversationId: 'sibling',
          ),
        ),
      );
      pending.complete(
        const HermesPromptAnswerActionResult(
          state: HermesPromptAnswerActionState.submitted,
        ),
      );
      await tester.pump();
      expect(find.text('Response submitted to relay.'), findsNothing);
      expect(find.text('Allow once'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'a late text-send fallback cannot focus a replacement conversation',
    (tester) async {
      final heldSend = Completer<bool>();
      final owner = Object();
      var sends = 0;
      var focuses = 0;
      final prompt = HermesPrompt(
        promptId: 'abcdef.12345678',
        body: 'Choose an answer',
        kind: HermesPromptKind.clarify,
        options: const [
          HermesPromptOption(id: 'a', label: 'A'),
          HermesPromptOption(id: 'b', label: 'B'),
          HermesPromptOption(id: 'other', label: 'Other'),
        ],
        state: HermesPromptState.open,
        ownerEvidence: HermesPromptOwnerEvidence.matching,
        selectedOptionId: null,
      );
      Widget app(HermesConversationAddress route) => createTestApp(
        overrides: const [],
        child: Scaffold(
          body: HermesPromptCard(
            conversationAddress: route,
            promptLocalMessageId: 41,
            prompt: prompt,
            promptOwner: owner,
            onAnswer: (_, _) async => const HermesPromptAnswerActionResult(
              state: HermesPromptAnswerActionState.submitted,
            ),
            onSendSelectionText: (_) {
              sends++;
              return heldSend.future;
            },
            onOtherSubmitted: (_) => focuses++,
          ),
        ),
      );
      await tester.pumpWidget(app(address));
      await tester.enterText(
        find.byKey(const ValueKey('hermes-prompt-own-answer')),
        'My answer',
      );
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('hermes-prompt-own-send')));
      await tester.pump();
      expect(sends, 1);
      await tester.pumpWidget(
        app(
          const HermesConversationAddress(
            gatewayId: 'gateway',
            rootChannelId: 'root',
            remoteConversationId: 'sibling',
          ),
        ),
      );
      heldSend.complete(false);
      await tester.pump();
      expect(focuses, 0);
      expect(tester.takeException(), isNull);
    },
  );
}
