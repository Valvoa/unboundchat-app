// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets(
    'remote partial answer ends with Interrupted, without a spinner',
    (tester) async {
      await initTestPreferences();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            messageAttachmentsProvider.overrideWith(
              (_, _) => Stream.value(const <Attachment>[]),
            ),
          ],
          child: Scaffold(
            body: MessageBubble(
              message: Message(
                id: 1,
                conversationId: 1,
                content: 'A partial answer',
                role: MessageRole.assistant,
                status: MessageStatus.interrupted,
                createdAt: DateTime(2026, 10, 21),
                webSearchUsed: false,
                requestMetadata: '{"hermesInterrupted":true}',
                localRevision: 0,
                pendingSync: false,
                isDeleted: false,
              ),
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.text('Interrupted'), findsOneWidget);
      expect(find.textContaining('The app closed'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    },
  );
}
