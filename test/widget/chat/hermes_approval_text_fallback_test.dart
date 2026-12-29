// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_prompt_card.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/services/hermes/hermes_relay_wire.dart';

import '../../helpers/hermes_runtime_fixture.dart';
import '../../helpers/test_app.dart';

void main() {
  const instruction =
      'Your reply may answer another waiting request. To answer, reply /approve or /deny.';
  for (final hasInstruction in [true, false]) {
    testWidgets(
      'stock Relay approval renders plain text (instructions: $hasInstruction)',
      (tester) async {
        const heading = 'Hermes wants to run a command that needs your OK';
        const preview = 'echo sample';
        const deadline = "If you don't answer within 1 minute it will NOT run.";
        // Hermes v0.23.2 sends its button prompt body over Relay. The response
        // choices travel separately, so the body has no slash-command instructions.
        const body =
            '⚠️ $heading\n\n'
            '```\n$preview\n```\n'
            'Why it was flagged: synthetic reason\n\n'
            '$deadline';
        final event = HermesRelayEventDto.fromVersionedJson(
          {
            'eventId': mailboxGeneration,
            'sequence': 1,
            'createdAt': 1788244496789,
            'type': 'message_created',
            'gatewayId': 'gw-vector',
            'channelId': mailboxRoot,
            'conversationId': mailboxRoot,
            'messageId': 'stock-request',
            'direction': 'hermes_to_app',
            'content': hasInstruction ? '$body\n\n$instruction' : body,
            'metadata': {
              'version': 2,
              'contentKind': 'text',
              'textFormat': 'plain',
            },
            'conversation': mailboxDescriptor(mailboxRoot),
          },
          protocolVersion: 3,
          effectiveCapabilities: const {},
        ).toRemoteEvent();

        expect(event.kind, HermesRemoteEventKind.message);
        expect(event.author, HermesMessageAuthor.assistant);
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesRichMessageContent(
                message: HermesConversationMessage(
                  message: Message(
                    id: 1,
                    conversationId: 1,
                    content: event.text,
                    role: MessageRole.assistant,
                    status: MessageStatus.sent,
                    createdAt: event.createdAt,
                    webSearchUsed: false,
                    localRevision: 1,
                    pendingSync: false,
                    isDeleted: false,
                  ),
                  textFormat: event.metadata!.textFormat,
                  reply: null,
                  reactions: const [],
                  relayBinding: HermesRelayMessageBinding(
                    relayMessageId: event.relayMessageId,
                  ),
                  prompt: event.prompt,
                ),
                promptOwner: Object(),
              ),
            ),
          ),
        );

        expect(find.textContaining(heading).hitTestable(), findsOneWidget);
        expect(find.textContaining(preview).hitTestable(), findsOneWidget);
        expect(find.textContaining(deadline).hitTestable(), findsOneWidget);
        if (hasInstruction) {
          expect(
            find.textContaining(instruction).hitTestable(),
            findsOneWidget,
          );
        } else {
          expect(
            find.textContaining(RegExp(r'/(approve|deny)\b')),
            findsNothing,
          );
        }
        expect(find.byType(HermesPromptCard), findsNothing);
        expect(find.bySubtype<ButtonStyleButton>(), findsNothing);
      },
    );
  }
}
