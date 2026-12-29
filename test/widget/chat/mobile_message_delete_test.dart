// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/agent/data/providers/agent_runtime_provider.dart';
import 'package:unboundchat/features/agent/data/runtime/agent_runtime_api.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/controllers/chat_scroll_controller.dart';
import 'package:unboundchat/features/chat/presentation/widgets/chat_message_list.dart';
import 'package:unboundchat/features/chat/presentation/widgets/message_bubble.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';

import '../../helpers/fake_agent_runtime_facade.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  late AppDatabase db;
  late List<Override> overrides;
  late FakeAgentRuntimeFacade facade;

  setUp(() async {
    await initTestPreferences();
    final result = createTestOverrides();
    db = result.db;
    facade = FakeAgentRuntimeFacade();
    overrides = [
      ...result.overrides.where(
        (override) => override.origin != syncQueueManagerProvider,
      ),
      syncQueueManagerProvider.overrideWithValue(SyncQueueManager(db)),
      agentRuntimeFacadeProvider.overrideWithValue(facade),
    ];
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() async {
    PlatformUI.debugIsDesktopOverride = null;
    debugDefaultTargetPlatformOverride = null;
    await facade.dispose();
    await db.close();
  });

  Future<void> pumpChat(
    WidgetTester tester,
    int id,
    TargetPlatform platform, {
    Widget? child,
  }) async {
    debugDefaultTargetPlatformOverride = platform;
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(412, 915);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    await tester.pumpWidget(
      createTestApp(
        overrides: overrides,
        theme: platform == TargetPlatform.iOS
            ? AppTheme.buildDark()
            : AppTheme.light,
        child: child ?? ChatScreen(conversationId: id),
      ),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  Future<void> settle(WidgetTester tester) async {
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  for (final platform in [TargetPlatform.android, TargetPlatform.iOS]) {
    for (final role in [MessageRole.user, MessageRole.assistant]) {
      testWidgets(
        '$platform confirms deletion of only the chosen $role message',
        (tester) async {
          final conversation = await insertTestConversation(
            db,
            title: 'Delete one',
          );
          final user = await insertTestMessage(
            db,
            conversationId: conversation.id,
            content: 'Question',
            syncId: 'synced-question',
          );
          final assistant = await insertTestMessage(
            db,
            conversationId: conversation.id,
            role: MessageRole.assistant,
            content: 'Answer',
            syncId: 'synced-answer',
          );
          final chosen = role == MessageRole.user ? user : assistant;
          final kept = role == MessageRole.user ? assistant : user;
          final repo = MessageRepositoryImpl(db);
          final l10n = AppLocalizationsEn();
          try {
            await pumpChat(tester, conversation.id, platform);
            final action = find.descendant(
              of: find.byKey(ValueKey(chosen.id)),
              matching: find.byTooltip(l10n.delete),
            );
            expect(action, findsOneWidget);
            expect(
              tester
                  .getSize(
                    find
                        .ancestor(
                          of: action,
                          matching: find.byType(Interactive),
                        )
                        .first,
                  )
                  .shortestSide,
              greaterThanOrEqualTo(44),
            );
            await tester.tap(action);
            await settle(tester);
            expect(find.text(l10n.deleteMessageConfirm), findsOneWidget);
            expect(await repo.getMessage(chosen.id), isNotNull);
            await tester.tap(find.widgetWithText(TextButton, l10n.cancel));
            await settle(tester);
            expect(await repo.getMessage(chosen.id), isNotNull);
            await tester.tap(action);
            await settle(tester);
            await tester.tap(find.widgetWithText(TextButton, l10n.delete));
            await settle(tester);
            expect((await repo.getMessage(chosen.id))?.isDeleted, isTrue);
            expect((await repo.getMessage(kept.id))?.isDeleted, isFalse);
            expect(find.byKey(ValueKey(chosen.id)), findsNothing);
            expect(find.byKey(ValueKey(kept.id)), findsOneWidget);
            final deletes =
                await (db.select(db.syncQueue)..where(
                      (row) =>
                          row.entityType.equals('message') &
                          row.operation.equalsValue(SyncOperation.delete),
                    ))
                    .get();
            expect(deletes, hasLength(1));
            expect(deletes.single.entityId, chosen.id);
            expect(deletes.single.syncId, chosen.syncId);
          } finally {
            await tester.pumpWidget(const SizedBox.shrink());
            await tester.pump(const Duration(milliseconds: 1));
            debugDefaultTargetPlatformOverride = null;
          }
        },
      );
    }
  }

  testWidgets('an empty cancelled reply has a Delete action', (tester) async {
    final conversation = await insertTestConversation(
      db,
      title: 'Stopped reply',
    );
    final message = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      status: MessageStatus.cancelled,
      content: '',
      syncId: 'stopped-reply',
    );
    try {
      await pumpChat(tester, conversation.id, TargetPlatform.android);
      final row = find.byKey(ValueKey(message.id));
      final delete = find.descendant(
        of: row,
        matching: find.byTooltip('Delete'),
      );
      expect(delete, findsOneWidget);
      expect(
        find.descendant(of: row, matching: find.byTooltip('Copy')),
        findsNothing,
      );
      await tester.tap(delete);
      await settle(tester);
      await tester.tap(find.widgetWithText(TextButton, 'Delete'));
      await settle(tester);
      expect(find.byKey(ValueKey(message.id)), findsNothing);
      expect(
        (await MessageRepositoryImpl(db).getMessage(message.id))?.isDeleted,
        isTrue,
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('Delete is hidden for the exchange still streaming', (
    tester,
  ) async {
    final conversation = await insertTestConversation(
      db,
      title: 'Live exchange',
    );
    final oldUser = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Earlier question',
    );
    final oldAssistant = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      content: 'Earlier answer',
    );
    final user = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Live question',
    );
    final assistant = await insertTestMessage(
      db,
      conversationId: conversation.id,
      role: MessageRole.assistant,
      content: 'Live partial answer',
      status: MessageStatus.streaming,
      requestMetadata: '{"agentRuntimeVersion":2,"agentRunSyncId":"live"}',
    );
    facade.emit(
      RuntimeTurnState(
        conversationId: conversation.id,
        active: true,
        runSyncId: 'live',
      ),
    );
    final scroll = ChatScrollController(
      scrollTargetMessageId: null,
      onScrolledToTarget: () {},
    );
    addTearDown(scroll.dispose);
    try {
      await pumpChat(
        tester,
        conversation.id,
        TargetPlatform.android,
        child: Scaffold(
          body: ChatMessageList(
            messages: [oldUser, oldAssistant, user, assistant],
            conversationId: conversation.id,
            scroll: scroll,
            highlightQuery: null,
            searchNavigationTarget: null,
            onMessagesComputed: (_) {},
            onTapImage: (_) {},
            onRetryFailedAssistant: (_) {},
            onDeleteMessage: (_) async {},
            onRegenerateAssistant: (_) {},
            onEditUserMessage: (_) {},
            historyActionsEnabled: true,
            onRefineResearch: (_, _) {},
            onResumeAgentRun: (_, _) async {},
          ),
        ),
      );
      for (final message in [user, assistant]) {
        expect(
          find.descendant(
            of: find.byWidgetPredicate(
              (widget) =>
                  widget is MessageBubble && widget.message.id == message.id,
            ),
            matching: find.byTooltip('Delete'),
          ),
          findsNothing,
        );
        final bubble = tester.widget<MessageBubble>(
          find.byWidgetPredicate(
            (widget) =>
                widget is MessageBubble && widget.message.id == message.id,
          ),
        );
        expect(bubble.onDelete, isNull);
      }
      expect(
        find.descendant(
          of: find.byWidgetPredicate(
            (widget) =>
                widget is MessageBubble && widget.message.id == oldUser.id,
          ),
          matching: find.byTooltip('Delete'),
        ),
        findsOneWidget,
      );
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
