// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter/rendering.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import '../../screenshots/emoji_test.dart' show emojiHermes;
import '../../helpers/design_golden_harness.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/widgets/bubbles/text_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/marker_emoji.dart';
import '../../helpers/test_app.dart';
import '../../helpers/silent_error_log_capture.dart';
import 'package:lucide_icons/lucide_icons.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_blocks/types/tabs/inline_answer.dart';

void main() {
  testWidgets('T7 U24 hand maps to the approved arrow and logs no text', (
    tester,
  ) async {
    await initTestPreferences();
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(
          body: TextBubble.content(
            content: '👉🏽️ private-canary',
            isUser: false,
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final chip = tester.widget<MarkerEmojiChip>(find.byType(MarkerEmojiChip));
    expect(chip.icon, LucideIcons.arrowRight);
    expect(chip.tone, MarkerEmojiTone.accent);
    expect(
      logs.lines,
      contains(
        allOf(
          contains('event=chat.marker_mapping.observed'),
          contains('mappedCount=1'),
        ),
      ),
    );
    expect(logs.lines.join(), isNot(contains('private-canary')));
    expect(logs.lines.join(), isNot(contains('👉')));
  });
  setUp(initTestPreferences);
  setUpAll(loadDesignGoldenFonts);
  Widget subject(String text, {bool user = false}) => createTestApp(
    overrides: const [],
    child: Scaffold(
      body: SizedBox(
        width: 390,
        child: TextBubble.content(content: text, isUser: user),
      ),
    ),
  );
  testWidgets('assistant markers become chips; users and code keep text', (
    tester,
  ) async {
    await tester.pumpWidget(
      subject(
        '🚨 **News** · 📅 Today\n\nHot 🔥 today.\n\n`✅ code`\n\n```text\n⚠️ code\n```',
      ),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widgetList<MarkerEmojiChip>(find.byType(MarkerEmojiChip))
          .map((chip) => chip.emoji),
      ['🚨', '📅'],
    );
    await tester.pumpWidget(subject('🚨 News · 📅 Today', user: true));
    expect(find.byType(MarkerEmojiChip), findsNothing);
  });
  testWidgets(
    'all prose boundaries render but mid-sentence formatting does not',
    (tester) async {
      await tester.pumpWidget(
        subject(
          '# 🚨 News\n\n- ✅ Done\n\n1. 📅 Today\n\n| Place | Tip |\n|---|---|\n| 📍 Here | 💡 Help |\n\nHot **🔥 today**.',
        ),
      );
      await tester.pumpAndSettle();
      expect(
        tester
            .widgetList<MarkerEmojiChip>(find.byType(MarkerEmojiChip))
            .map((chip) => chip.emoji),
        ['🚨', '✅', '📅', '📍', '💡'],
      );
    },
  );
  testWidgets('Hermes plain and markdown opt in only for assistant prose', (
    tester,
  ) async {
    for (final format in HermesTextFormat.values) {
      for (final role in [MessageRole.assistant, MessageRole.user]) {
        await tester.pumpWidget(
          createTestApp(
            overrides: const [],
            child: Scaffold(
              body: HermesRichMessageContent(
                message: emojiHermes('✅ Done', format: format, role: role),
                promptOwner: 'test',
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();
        expect(
          find.byType(MarkerEmojiChip),
          role == MessageRole.assistant ? findsOneWidget : findsNothing,
        );
      }
    }
  });
  testWidgets(
    'native selection copies the original marker and semantics says it once',
    (tester) async {
      const source = '✅ Done · 📅 Today';
      String? copied;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(SystemChannels.platform, (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(SystemChannels.platform, null),
      );
      final semantics = tester.ensureSemantics();

      await tester.pumpWidget(subject(source));
      await tester.pumpAndSettle();
      final region = tester.state<SelectableRegionState>(
        find.byType(SelectableRegion).first,
      );
      region.selectAll();
      await tester.pump();
      region.contextMenuButtonItems
          .singleWhere((item) => item.type == ContextMenuButtonType.copy)
          .onPressed!();
      await tester.pump();
      expect(copied, source);
      expect(find.bySemanticsLabel(RegExp('✅')), findsOneWidget);
      expect(find.bySemanticsLabel(RegExp('📅')), findsOneWidget);
      semantics.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    },
  );
  testWidgets('chips keep the same line height, including text scaling', (
    tester,
  ) async {
    for (final scale in [1.0, 1.6, 2.0]) {
      const source = '✅ Done';
      await tester.pumpWidget(
        createTestApp(
          overrides: const [],
          child: Scaffold(
            body: MediaQuery(
              data: MediaQueryData(textScaler: TextScaler.linear(scale)),
              child: const Column(
                children: [
                  TextBubble.content(content: source, isUser: false),
                  Text(
                    source,
                    key: ValueKey('plain-marker'),
                    style: AppTypography.chatBody,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final chip = find.byType(MarkerEmojiChip);
      final rich = find
          .ancestor(of: chip, matching: find.byType(RichText))
          .first;
      final paragraph = tester.renderObject<RenderParagraph>(rich);
      expect(
        paragraph.size.height,
        closeTo(
          tester.getSize(find.byKey(const ValueKey('plain-marker'))).height,
          1,
        ),
        reason: 'scale=$scale',
      );
    }
  });
  testWidgets('marker paragraphs keep formatting across a soft line break', (
    tester,
  ) async {
    await tester.pumpWidget(subject('## Title\n\n✅ **First\nsecond**'));
    await tester.pumpAndSettle();
    final text = tester
        .widgetList<RichText>(find.byType(RichText))
        .map((widget) => widget.text.toPlainText())
        .join();
    expect(text, isNot(contains('**')));
    expect(text, contains('First\nsecond'));
  });
  testWidgets('block inline code keeps markers even inside a kicker', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: const [],
        child: const Scaffold(body: UiInlineAnswer('`✅ literal · 📅 code`')),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(MarkerEmojiChip), findsNothing);
  });
}
