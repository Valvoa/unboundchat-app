// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/widgets.dart' as widgets;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/ui_aware_markdown.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_rich_message_content.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';
import 'ui_blocks_fixtures.dart';

void main() {
  testWidgets(
    'live admission updates cards and retries without rebuilding rows',
    (tester) async {
      await initTestPreferences();
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      final allowed = ValueNotifier(true);
      addTearDown(allowed.dispose);
      final rich = [
        HermesConversationMessage(
          message: buildTestMessage(
            id: 701,
            role: MessageRole.assistant,
            content: '```ui\n${uiBlockSources['choices']}\n```',
          ),
          textFormat: HermesTextFormat.markdown,
          reply: null,
          reactions: const [],
          relayBinding: const HermesRelayMessageBinding(
            relayMessageId: 'answer',
          ),
        ),
        HermesConversationMessage(
          message: buildTestMessage(id: 702, content: 'Saved reply'),
          textFormat: HermesTextFormat.plain,
          reply: null,
          reactions: const [],
          relayBinding: const HermesRelayMessageBinding(
            relayMessageId: 'reply',
          ),
        ),
      ];
      var retries = 0;
      await tester.pumpWidget(
        createTestApp(
          overrides: fixture.overrides,
          child: Scaffold(
            body: HermesMessageHistory(
              controller: controller,
              messages: rich.map((entry) => entry.message).toList(),
              richMessages: rich,
              canReply: true,
              canReplyListenable: allowed,
              onSendButton: (_, _) async => true,
              onRetry: (_) => retries++,
              deliveryByMessageId: const {
                702: HermesMessageDelivery(
                  localMessageId: 702,
                  status: HermesMessageDeliveryStatus.notSent,
                  canRetry: true,
                  canCancel: false,
                ),
              },
            ),
          ),
        ),
      );
      await tester.pump(const Duration(seconds: 1));
      expect(find.byKey(const ValueKey('hermes-retry-702')), findsOneWidget);
      expect(
        tester
            .widget<UiAwareMarkdown>(find.byType(UiAwareMarkdown))
            .onUiBlockSend,
        isNotNull,
      );
      final builds = <String, int>{};
      final old = widgets.debugOnRebuildDirtyWidget;
      widgets.debugOnRebuildDirtyWidget = (element, _) {
        final name = element.widget.runtimeType.toString();
        builds.update(name, (n) => n + 1, ifAbsent: () => 1);
      };
      addTearDown(() => widgets.debugOnRebuildDirtyWidget = old);
      allowed.value = false;
      await tester.pump();
      expect(find.byKey(const ValueKey('hermes-retry-702')), findsNothing);
      expect(
        tester
            .widget<UiAwareMarkdown>(find.byType(UiAwareMarkdown))
            .onUiBlockSend,
        isNull,
      );
      expect(builds['_HermesMessageBubble'] ?? 0, 0);
      expect(builds['HermesMessageHistory'] ?? 0, 0);
      allowed.value = true;
      await tester.pump();
      expect(find.byKey(const ValueKey('hermes-retry-702')), findsOneWidget);
      expect(
        tester
            .widget<UiAwareMarkdown>(find.byType(UiAwareMarkdown))
            .onUiBlockSend,
        isNotNull,
      );
      await tester.tap(find.byKey(const ValueKey('hermes-retry-702')));
      expect(retries, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 2));
    },
  );

  testWidgets('a replacement send callback stays live for unchanged content', (
    tester,
  ) async {
    await initTestPreferences();
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final controller = HermesMessageHistoryController();
    addTearDown(controller.dispose);
    final rich = [
      HermesConversationMessage(
        message: buildTestMessage(
          id: 701,
          role: MessageRole.assistant,
          content: '```ui\n${uiBlockSources['choices']}\n```',
        ),
        textFormat: HermesTextFormat.markdown,
        reply: null,
        reactions: const [],
        relayBinding: null,
      ),
    ];
    var oldCalls = 0;
    var newCalls = 0;
    Future<bool> oldSend(int id, String text) async {
      oldCalls++;
      return true;
    }

    Future<bool> newSend(int id, String text) async {
      newCalls++;
      return true;
    }

    var send = oldSend;
    late StateSetter change;
    final messages = [rich.single.message];
    await tester.pumpWidget(
      createTestApp(
        overrides: fixture.overrides,
        child: StatefulBuilder(
          builder: (_, update) {
            change = update;
            return Scaffold(
              body: HermesMessageHistory(
                messages: messages,
                richMessages: rich,
                controller: controller,
                canReply: true,
                onSendButton: send,
              ),
            );
          },
        ),
      ),
    );
    await tester.pump(const Duration(seconds: 1));
    change(() => send = newSend);
    await tester.pump();
    final markdown = tester.widget<UiAwareMarkdown>(
      find.byType(UiAwareMarkdown),
    );
    expect(await markdown.onUiBlockSend!('Reply from card'), isTrue);
    expect(oldCalls, 0);
    expect(newCalls, 1);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
  });

  for (final card in [false, true]) {
    testWidgets('status preserves text; card=$card still updates admission', (
      tester,
    ) async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      await initTestPreferences();
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final controller = HermesMessageHistoryController();
      addTearDown(controller.dispose);
      final rich = [
        HermesConversationMessage(
          message: buildTestMessage(
            id: 701,
            role: MessageRole.assistant,
            content: card
                ? '```ui\n${uiBlockSources['choices']}\n```'
                : '## Representative answer\nSome **bold** text and a list.\n- First\n- Second',
          ),
          textFormat: HermesTextFormat.markdown,
          reply: null,
          reactions: const [],
          relayBinding: const HermesRelayMessageBinding(
            relayMessageId: 'representative-message',
          ),
        ),
      ];
      final messages = [rich.single.message];
      var owner = Object();
      var available = true;
      late StateSetter change;
      Future<bool> send(int id, String text) async => true;
      final builds = <String, int>{};
      final previous = widgets.debugOnRebuildDirtyWidget;
      widgets.debugOnRebuildDirtyWidget = (element, built) {
        final kind = element.widget.runtimeType.toString();
        builds.update(kind, (n) => n + 1, ifAbsent: () => 1);
      };
      addTearDown(() => widgets.debugOnRebuildDirtyWidget = previous);
      try {
        await tester.pumpWidget(
          createTestApp(
            overrides: fixture.overrides,
            child: StatefulBuilder(
              builder: (context, update) {
                change = update;
                return Scaffold(
                  body: HermesMessageHistory(
                    messages: messages,
                    richMessages: rich,
                    controller: controller,
                    promptOwner: owner,
                    canReply: available,
                    onSendButton: send,
                  ),
                );
              },
            ),
          ),
        );
        for (var frame = 0; frame < 10; frame++) {
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(UiAwareMarkdown), findsOneWidget);
        final before = tester.widget<UiAwareMarkdown>(
          find.byType(UiAwareMarkdown),
        );
        expect(before.onUiBlockSend != null, card);
        builds.clear();
        change(() {
          available = false;
          owner = Object();
        });
        await tester.pump(Duration.zero);
        final after = tester.widget<UiAwareMarkdown>(
          find.byType(UiAwareMarkdown),
        );
        expect(after.onUiBlockSend, isNull);
        expect(
          tester
              .widget<HermesRichMessageContent>(
                find.byType(HermesRichMessageContent),
              )
              .promptOwner,
          same(owner),
        );
        if (!card) {
          expect(builds['UiAwareMarkdown'] ?? 0, 0);
        }
        change(() => available = true);
        await tester.pump(Duration.zero);
        expect(
          tester
                  .widget<UiAwareMarkdown>(find.byType(UiAwareMarkdown))
                  .onUiBlockSend !=
              null,
          card,
        );
      } finally {
        await tester.pumpWidget(const SizedBox());
        await tester.pump(const Duration(seconds: 2));
      }
    });
  }
}
