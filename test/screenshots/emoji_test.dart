// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';

import '../helpers/design_golden_harness.dart';
import '../helpers/screenshot_capture.dart';
import '../helpers/test_app.dart';

const emojiNews =
    '🚨 СРОЧНО · 🇪🇺 ЕВРОПА · 18 октября\n\n'
    '## На вымышленном острове Примерном открыли последний маяк\n\n'
    'Теперь работают все 27 маяков, сообщает Example News.';
const emojiAnswer =
    '⚠️ **Важно:** машину нужно вернуть с полным баком.\n\n'
    '✅ Бронь Casa Ejemplo подтверждена на 13:45.\n\n'
    '📅 Среда, 13:20 — обед в Casa Example.\n\n'
    '📍 Example Park, Example Quay.\n\n'
    '💡 **Совет:** приходите к 10:00, пока нет очередей.\n\n'
    'Сегодня жарко 🔥, возьмите воду.';
const emojiUser = 'Отлично, спасибо! 😂👍🎉 🇪🇸';

HermesConversationMessage emojiHermes(
  String text, {
  HermesTextFormat format = HermesTextFormat.markdown,
  MessageRole role = MessageRole.assistant,
}) => HermesConversationMessage(
  message: Message(
    id: 1,
    conversationId: 1,
    content: text,
    role: role,
    status: MessageStatus.sent,
    createdAt: DateTime(2026, 10, 18),
    webSearchUsed: false,
    localRevision: 0,
    pendingSync: false,
    isDeleted: false,
  ),
  textFormat: format,
  reply: null,
  reactions: const [],
  relayBinding: null,
);

void main() {
  setUpAll(() async {
    await loadDesignGoldenFonts();
    await initTestPreferences();
  });
  for (final brightness in Brightness.values) {
    testWidgets('emoji ${brightness.name} 390 screenshot', (tester) async {
      tester.view.physicalSize = const Size(780, 3200);
      tester.view.devicePixelRatio = 2;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      const key = ValueKey('emoji-capture');
      final theme = brightness == Brightness.dark
          ? AppTheme.dark
          : AppTheme.light;
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          theme: theme,
          child: Scaffold(
            body: SingleChildScrollView(
              child: RepaintBoundary(
                key: key,
                child: ColoredBox(
                  color: theme.colorScheme.surface,
                  child: Padding(
                    padding: const EdgeInsets.all(16),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        const TextBubble.content(
                          content: emojiNews,
                          isUser: false,
                        ),
                        const SizedBox(height: 24),
                        const TextBubble.content(
                          content: emojiAnswer,
                          isUser: false,
                        ),
                        const SizedBox(height: 24),
                        Align(
                          alignment: Alignment.centerRight,
                          child: DecoratedBox(
                            decoration: BoxDecoration(
                              color: theme.colorScheme.primaryContainer,
                              borderRadius: BorderRadius.circular(16),
                            ),
                            child: const Padding(
                              padding: EdgeInsets.all(12),
                              child: TextBubble.content(
                                content: emojiUser,
                                isUser: true,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 24),
                        HermesRichMessageContent(
                          message: emojiHermes('$emojiNews\n\n$emojiAnswer'),
                          promptOwner: 'screenshot',
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final boundary = tester.renderObject<RenderRepaintBoundary>(
        find.byKey(key),
      );
      await tester.runAsync(() async {
        final image = await boundary.toImage(pixelRatio: 2);
        try {
          await writeScreenshotPng(
            image,
            'build/emoji/${brightness.name}-390.png',
          );
        } finally {
          image.dispose();
        }
      });
      expect(tester.takeException(), isNull);
    });
  }
}
