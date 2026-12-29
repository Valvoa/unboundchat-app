// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';

import '../../helpers/test_app.dart';
import '../../helpers/real_icon_model.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

/// 1.5.156 phone check N17: many older chats showed "Unread messages".
///
/// The list compared `updatedAt`, the sync last-writer-wins clock, with the
/// read watermark, so any metadata edit on any device marked a chat unread.
/// Unread now means an assistant message the reader has not seen.
void main() {
  setUp(initTestPreferences);

  final t0 = DateTime(2026, 10, 1, 10);
  DateTime at(int seconds) => t0.add(Duration(seconds: seconds));

  // What the open chat wrote as the read mark: before 1.5.157 `updatedAt`,
  // which stopped at the prompt; now the newest message.
  final marks = {'updatedAt mark': t0, 'newest-message mark': at(2)};

  Future<void> insertMessage(
    AppDatabase db,
    int conversationId,
    MessageRole role,
    DateTime createdAt,
  ) => db
      .into(db.messages)
      .insert(
        MessagesCompanion.insert(
          conversationId: conversationId,
          content: role.name,
          role: role,
          status: MessageStatus.sent,
          createdAt: Value(createdAt),
        ),
      );

  Future<int> seedReadChat(AppDatabase db, DateTime readAt) async {
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Planning',
            updatedAt: Value(t0),
            lastReadAt: Value(readAt),
          ),
        );
    await insertMessage(db, id, MessageRole.user, t0);
    await insertMessage(db, id, MessageRole.assistant, at(2));
    return id;
  }

  final metadataEdits = <String, Future<void> Function(AppDatabase, int)>{
    'rename': (db, id) => ConversationRepositoryImpl(db).updateTitle(id, 'Q4'),
    'automatic title after leaving': (db, id) =>
        ConversationRepositoryImpl(db).updateTitleAndEmoji(id, 'Q4', null),
    'model switch': (db, id) => ConversationRepositoryImpl(
      db,
    ).updateLastModel(id, 'gpt-6', 'openRouter'),
    'folder': (db, id) async {
      final folder = await insertTestFolder(db);
      await ConversationRepositoryImpl(db).updateFolder(id, folder.id);
    },
    'project': (db, id) async {
      final project = await insertTestProject(db);
      await ConversationRepositoryImpl(db).updateProject(id, project.id);
    },
    'system prompt': (db, id) async {
      final prompt = await db
          .into(db.systemPrompts)
          .insert(SystemPromptsCompanion.insert(name: 'Terse', content: 'x'));
      await ConversationRepositoryImpl(db).updateSystemPrompt(id, prompt);
    },
    'agent settings': (db, id) =>
        ConversationRepositoryImpl(db).updateAgentSettings(id, '{}'),
    'agent mode': (db, id) =>
        ConversationRepositoryImpl(db).updateAgenticMode(id, true),
    // The pull copies the remote `updated_at` and keeps the newer watermark
    // (`_updateLocalConversation` in pull_pipeline_local_apply.dart).
    'pull with a newer updated_at': (db, id) =>
        (db.update(db.conversations)..where((row) => row.id.equals(id))).write(
          ConversationsCompanion(
            title: const Value('Renamed elsewhere'),
            updatedAt: Value(DateTime.now()),
          ),
        ),
    "the reader's own new message": (db, id) =>
        MessageRepositoryImpl(db).createMessage(
          conversationId: id,
          content: 'Thanks',
          role: MessageRole.user,
        ),
  };

  final contentArrivals = <String, Future<void> Function(AppDatabase, int)>{
    // The agent runtime streams into a placeholder; neither step moves
    // `updatedAt`, so the old rule never saw these replies.
    'an agent reply after the mark': (db, id) async {
      final messages = MessageRepositoryImpl(db);
      final reply = await messages.createMessage(
        conversationId: id,
        content: '',
        role: MessageRole.assistant,
        status: MessageStatus.streaming,
      );
      await messages.completeStreamingMessage(reply!.id, 'Done');
    },
    'a reply to a prompt sent from another device': (db, id) async {
      await insertMessage(db, id, MessageRole.user, at(600));
      await insertMessage(db, id, MessageRole.assistant, at(601));
      await (db.update(db.conversations)..where((row) => row.id.equals(id)))
          .write(ConversationsCompanion(updatedAt: Value(at(600))));
    },
  };

  Future<Conversation> conversationOf(AppDatabase db, int id) => (db.select(
    db.conversations,
  )..where((row) => row.id.equals(id))).getSingle();

  // These tests read the real projection, so drop any stub a shared helper
  // installs for it. Every mount below is torn down before the database.
  List<Override> realUnread(List<Override> overrides) => [
    for (final override in overrides)
      if (override.origin != unseenLocalConversationIdsProvider) override,
  ];

  // Each look mounts a fresh scope, so no provider state carries over.
  Future<void> mount(
    WidgetTester tester,
    List<Override> overrides,
    Widget child,
  ) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpWidget(createTestApp(overrides: overrides, child: child));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  final surfaces =
      <
        String,
        Future<bool> Function(WidgetTester, List<Override>, Conversation)
      >{
        'chat list': (tester, overrides, conversation) async {
          await mount(
            tester,
            [...overrides, ...realUnread(streamOverrides())],
            Scaffold(
              body: ConversationRow(
                conversation: conversation,
                onTap: () {},
                onContextMenu: (_) {},
                onDelete: () async => false,
              ),
            ),
          );
          return find
              .bySemanticsLabel(RegExp('Unread messages'))
              .evaluate()
              .isNotEmpty;
        },
        'desktop sidebar': (tester, overrides, conversation) async {
          await mount(
            tester,
            [
              ...overrides,
              ...realUnread(streamOverrides(conversations: [conversation])),
            ],
            SizedBox(
              width: 280,
              height: 700,
              child: ChatSidebar(
                selectedConversationId: null,
                filter: const SidebarAllChats(),
                onSelectConversation: (_) {},
                onNewChat: () {},
                onOpenSearch: () {},
                onOpenSettings: () {},
                onOpenSyncSettings: () {},
                onFilterChanged: (_) {},
              ),
            ),
          );
          final title = tester.widget<Text>(find.text(conversation.title));
          return title.style?.fontWeight == FontWeight.w700;
        },
      };

  Future<void> withFixture(
    WidgetTester tester,
    Future<void> Function(({List<Override> overrides, AppDatabase db})) body,
  ) async {
    final setup = createTestOverrides();
    try {
      await body(setup);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await setup.db.close();
    }
  }

  void unreadCase(
    String name,
    Future<void> Function(AppDatabase, int) change, {
    required bool unread,
  }) {
    for (final surface in surfaces.entries) {
      for (final mark in marks.entries) {
        testWidgets('${surface.key}, ${mark.key}: $name', (tester) async {
          await withFixture(tester, (setup) async {
            final db = setup.db;
            final id = await seedReadChat(db, mark.value);
            expect(
              await surface.value(
                tester,
                setup.overrides,
                await conversationOf(db, id),
              ),
              isFalse,
              reason: 'a chat read through its reply starts read',
            );
            await change(db, id);
            final saved = await conversationOf(db, id);
            if (!unread) {
              // The edit still moves the sync clock past the watermark,
              // which is exactly what the old rule read as unread.
              expect(saved.updatedAt.isAfter(saved.lastReadAt!), isTrue);
            }
            expect(await surface.value(tester, setup.overrides, saved), unread);
          });
        });
      }
    }
  }

  group('metadata edits keep a read chat read', () {
    for (final edit in metadataEdits.entries) {
      unreadCase(edit.key, edit.value, unread: false);
    }
  });

  group('new assistant content makes a chat unread', () {
    for (final arrival in contentArrivals.entries) {
      unreadCase(arrival.key, arrival.value, unread: true);
    }
  });

  testWidgets('Hermes channels read saved inbound content', (tester) async {
    await warmRealIconModel();
    await withFixture(tester, (setup) async {
      final repository = DriftHermesMessengerRepository(
        setup.db,
        now: () => t0,
      );
      final binding = await repository.bindChannel(
        gatewayId: 'gateway',
        localDeviceId: 'device',
        channelId: 'channel',
        displayName: 'Relay',
      );
      final id = binding.conversationId;
      final list = surfaces['chat list']!;
      expect(
        await list(tester, setup.overrides, await conversationOf(setup.db, id)),
        isFalse,
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gateway',
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'channel',
            eventId: 'event',
            relayMessageId: 'message',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'A real answer',
            createdAt: at(5),
          ),
        ],
      );
      expect(
        await list(tester, setup.overrides, await conversationOf(setup.db, id)),
        isTrue,
      );
      await repository.markConversationRead(id, readThrough: at(5));
      expect(
        await list(tester, setup.overrides, await conversationOf(setup.db, id)),
        isFalse,
      );
    });
  });
}
