// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/domain/repositories/message_repository.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/search_occurrence.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';

void main() {
  setUp(initTestPreferences);

  for (final format in HermesTextFormat.values) {
    testWidgets('Hermes ${format.name} reveals a hit inside a long message', (
      tester,
    ) async {
      final controller = HermesMessageHistoryController();
      final content =
          '${List.filled(100, 'Earlier line.').join('\n')}\nneedle below fold\n${List.filled(50, 'Later line.').join('\n')}';
      final messages = [
        buildTestMessage(id: 1, role: MessageRole.assistant, content: content),
        for (var i = 2; i < 20; i++)
          buildTestMessage(id: i, content: 'Later reply $i'),
      ];
      final start = content.indexOf('needle');
      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesMessageHistory(
                controller: controller,
                messages: messages,
                highlightQuery: 'needle',
                richMessages: [
                  for (final message in messages)
                    HermesConversationMessage(
                      message: message,
                      textFormat: format,
                      reply: null,
                      reactions: const [],
                      relayBinding: null,
                    ),
                ],
                searchNavigationTarget: SearchNavigationTarget(
                  conversationId: 1,
                  messageId: 1,
                  query: 'needle',
                  contentRange: RenderedSearchTextRange(
                    start: start,
                    end: start + 6,
                  ),
                ),
              ),
            ),
          ),
        );
        for (var i = 0; i < 40; i++) {
          await tester.pump(const Duration(milliseconds: 25));
        }
        final finder = find.byWidgetPredicate(
          (widget) =>
              widget is RichText &&
              widget.text.toPlainText().contains('needle below fold'),
        );
        final paragraph = tester.renderObject<RenderParagraph>(finder);
        final text = paragraph.text.toPlainText();
        final at = text.indexOf('needle');
        final box = paragraph
            .getBoxesForSelection(
              TextSelection(baseOffset: at, extentOffset: at + 6),
            )
            .first;
        final top = paragraph.localToGlobal(Offset(box.left, box.top)).dy;
        expect(top, greaterThanOrEqualTo(0));
        expect(
          top + box.bottom - box.top,
          lessThan(tester.getRect(find.byType(HermesMessageHistory)).bottom),
        );
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(seconds: 2));
        controller.dispose();
      }
    });
  }
}
