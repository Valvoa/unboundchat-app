// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_list_ports.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/screens/conversations_list_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/hermes_message_history.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/features/chat/presentation/widgets/projected_conversation_row.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/features/hermes/hermes_rich_message.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';
import 'helpers/hermes_rich_message_fixture.dart';

const _reply = '''## Saved answer
Some **bold** text and a [reference](https://example.com).

| Check | Result |
| --- | --- |
| Saved history | Ready |

- Read the notes
- Check the next step
''';

Future<void> _frames(WidgetTester tester, [int count = 10]) async {
  for (var i = 0; i < count; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<Map<String, int>> _profile(
  WidgetTester tester,
  Future<void> Function() action,
) async {
  final builds = <String, int>{};
  final previous = debugOnRebuildDirtyWidget;
  debugOnRebuildDirtyWidget = (element, builtOnce) {
    previous?.call(element, builtOnce);
    final name = element.widget.runtimeType.toString();
    builds.update(name, (count) => count + 1, ifAbsent: () => 1);
  };
  try {
    await action();
    await _frames(tester);
  } finally {
    debugOnRebuildDirtyWidget = previous;
  }
  return builds;
}

void main() {
  testWidgets('600 Hermes events and 30 home chats bound rebuild work', (
    tester,
  ) async {
    PlatformUI.debugIsDesktopOverride = false;
    addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
    tester.view.physicalSize = const Size(412, 892);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetViewInsets);
    await initTestPreferences();
    final fixture = await HermesRichTestFixture.create();
    addTearDown(fixture.dispose);
    final defaults = createTestOverrides();
    addTearDown(defaults.db.close);
    await fixture.repository.applyRemoteEventBatch(
      gatewayId: 'rich-gateway',
      nextCursor: 625,
      events: [
        for (var i = 25; i < 625; i++)
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'rich-channel',
            eventId: 'profile-event-$i',
            relayMessageId: 'profile-message-$i',
            sequence: i + 1,
            direction: i % 3 == 0
                ? HermesMessageDirection.outbound
                : HermesMessageDirection.inbound,
            text: i % 3 == 0 ? 'Representative question $i' : '$_reply\n$i',
            createdAt: DateTime.utc(2026, 2).add(Duration(seconds: i)),
            metadata: const HermesRichEventMetadata(
              version: 2,
              textFormat: HermesTextFormat.markdown,
            ),
          ),
      ],
    );
    await fixture.db.transaction(() async {
      for (var i = 0; i < 29; i++) {
        final id = await fixture.db
            .into(fixture.db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: 'Representative saved conversation with a long title $i',
                createdAt: Value(DateTime.utc(2026)),
              ),
            );
        for (var message = 0; message < 6; message++) {
          await fixture.db
              .into(fixture.db.messages)
              .insert(
                MessagesCompanion.insert(
                  conversationId: id,
                  role: MessageRole.assistant,
                  status: MessageStatus.sent,
                  content: '$_reply\n$i',
                  createdAt: Value(
                    DateTime.utc(
                      2026,
                      3,
                    ).add(Duration(minutes: i, seconds: message)),
                  ),
                ),
              );
        }
      }
    });
    final ticks = StreamController<DateTime>();
    addTearDown(ticks.close);
    final overrides = {
      for (final o in defaults.overrides) o.origin: o,
      for (final o in fixture.overrides) o.origin: o,
      chatClockTickProvider: chatClockTickProvider.overrideWith(
        (ref) => ticks.stream,
      ),
    }.values.toList();
    late NavigatorState navigator;
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        child: Builder(
          builder: (context) {
            navigator = Navigator.of(context);
            return const ConversationsListScreen();
          },
        ),
      ),
    );
    addTearDown(() async {
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 1));
    });
    await _frames(tester, 30);
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ConversationsListScreen)),
    );
    expect(
      container.read(visibleConversationListViewProvider).requireValue,
      hasLength(30),
    );
    final visible = tester
        .widgetList<ProjectedConversationRow>(
          find.byType(ProjectedConversationRow),
        )
        .toList();
    expect(visible.length, inExclusiveRange(1, 30), reason: 'Home is lazy.');
    final homeBusy = await _profile(tester, () async {
      container
          .read(conversationListBusyProvider.notifier)
          .begin(
            visible.first.item.localConversationId,
            ConversationListPendingMutation.rename,
          );
    });
    final homeEdit = await _profile(tester, () async {
      await (fixture.db.update(fixture.db.conversations)..where(
            (row) => row.id.equals(visible.last.item.localConversationId),
          ))
          .write(
            const ConversationsCompanion(title: Value('Renamed saved chat')),
          );
    });
    final homeTick = await _profile(tester, () async {
      ticks.add(DateTime.utc(2026, 4));
    });
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => ChatScreen(conversationId: fixture.conversation.id),
        ),
      ),
    );
    await _frames(tester, 30);
    expect(find.byType(HermesMessageHistory), findsOneWidget);
    final history = tester.widget<HermesMessageHistory>(
      find.byType(HermesMessageHistory),
    );
    expect(history.messages, hasLength(200));
    expect(
      find
          .byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_HermesMessageBubble',
          )
          .evaluate()
          .length,
      inExclusiveRange(0, 30),
      reason: 'Opening a large saved chat must mount only viewport rows.',
    );
    final keyboard = await _profile(tester, () async {
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
    });
    final editId = history.messages.last.id;
    final chatEdit = await _profile(tester, () async {
      await (fixture.db.update(
        fixture.db.messages,
      )..where((row) => row.id.equals(editId))).write(
        const MessagesCompanion(content: Value('$_reply\nEdited answer')),
      );
    });
    tester.view.resetViewInsets();
    navigator.pop();
    await _frames(tester, 20);
    final localId = visible.last.item.localConversationId;
    unawaited(
      navigator.push(
        MaterialPageRoute<void>(
          builder: (_) => ChatScreen(conversationId: localId),
        ),
      ),
    );
    await _frames(tester, 30);
    final localBubbles = tester
        .widgetList<MessageBubble>(find.byType(MessageBubble))
        .toList();
    expect(localBubbles.length, greaterThan(1));
    final localEdit = await _profile(tester, () async {
      await (fixture.db.update(
        fixture.db.messages,
      )..where((row) => row.id.equals(localBubbles.first.message.id))).write(
        const MessagesCompanion(content: Value('$_reply\nEdited local answer')),
      );
    });
    for (final entry in {
      'home_busy': homeBusy,
      'home_edit': homeEdit,
      'home_tick': homeTick,
      'keyboard': keyboard,
      'chat_edit': chatEdit,
      'local_edit': localEdit,
    }.entries) {
      final tracked = {
        for (final name in [
          'ConversationsListScreen',
          'ProjectedConversationRow',
          'HermesMessageHistory',
          '_HermesMessageBubble',
          'MessageBubble',
          'TextBubble',
          'GptMarkdown',
        ])
          if (entry.value.containsKey(name)) name: entry.value[name],
      };
      debugPrint('SCREEN_WORK ${entry.key} $tracked');
    }
    expect(
      localEdit['MessageBubble'] ?? 0,
      1,
      reason: 'A local edit must not rebuild unchanged message bodies.',
    );
    expect(
      homeBusy['ProjectedConversationRow'] ?? 0,
      1,
      reason: 'One pending action must not rebuild other home rows.',
    );
    expect(
      homeEdit['ProjectedConversationRow'] ?? 0,
      1,
      reason: 'One renamed chat must not rebuild unchanged home rows.',
    );
    expect(
      homeTick['ConversationsListScreen'] ?? 0,
      0,
      reason: 'Relative timestamps must not rebuild the home projection.',
    );
    expect(
      keyboard['HermesMessageHistory'] ?? 0,
      0,
      reason: 'Keyboard geometry must not reconstruct the transcript.',
    );
    expect(
      keyboard['_HermesMessageBubble'] ?? 0,
      0,
      reason: 'Keyboard geometry must only relayout saved messages.',
    );
    expect(
      chatEdit['_HermesMessageBubble'] ?? 0,
      1,
      reason: 'A saved edit must rebuild only that message.',
    );
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
