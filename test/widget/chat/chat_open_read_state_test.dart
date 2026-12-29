// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_provider_overrides.dart';

Future<void> Function()? _closeDatabaseOwner;

void _readStateWidgets(String name, WidgetTesterCallback body) {
  testWidgets(name, (tester) async {
    try {
      await body(tester);
    } finally {
      _resume(tester);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
      final close = _closeDatabaseOwner;
      _closeDatabaseOwner = null;
      if (close != null) {
        // Drift closes paused query streams on a zero-duration timer owned by
        // this fake clock. Drain that cancellation before awaiting native close.
        final closing = close();
        await tester.pump();
        await closing;
      }
    }
  });
}

void main() {
  setUp(initTestPreferences);
  for (final visibility in ['visible', 'background', 'covered']) {
    _readStateWidgets('open chat update stays read only when $visibility', (
      tester,
    ) async {
      final setup = createTestOverrides();
      _closeDatabaseOwner = setup.db.close;
      final db = setup.db;
      final conversation = await insertTestConversation(
        db,
        title: 'Read state',
      );
      final query = db.select(db.conversations)
        ..where((row) => row.id.equals(conversation.id));
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            conversationRepositoryProvider.overrideWithValue(
              ConversationRepositoryImpl(db),
            ),
            ...streamOverrides(),
            liveConversationProvider(
              conversation.id,
            ).overrideWith((_) => query.watchSingleOrNull()),
          ],
          child: Navigator(
            key: navigator,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('List')),
            ),
          ),
        ),
      );
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => ChatScreen(conversationId: conversation.id),
          ),
        ),
      );
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      if (visibility == 'background') {
        tester.binding.handleAppLifecycleStateChanged(
          AppLifecycleState.inactive,
        );
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      } else if (visibility == 'covered') {
        unawaited(
          navigator.currentState!.push(
            MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('Cover')),
            ),
          ),
        );
        await tester.pumpAndSettle();
      }
      // Simulate a reply with a previous read watermark, then the delayed
      // title/model write. Neither is a legacy streaming terminal event.
      final reply = await insertTestMessage(
        db,
        conversationId: conversation.id,
        content: 'Reply',
        role: MessageRole.assistant,
      );
      for (final title in ['Reply arrived', 'Automatic title']) {
        await (db.update(
          db.conversations,
        )..where((row) => row.id.equals(conversation.id))).write(
          ConversationsCompanion(
            title: Value(title),
            updatedAt: Value(DateTime.now()),
            lastReadAt: Value(DateTime.now().subtract(const Duration(days: 1))),
          ),
        );
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
        // The mark follows the transcript, not the row's `updatedAt` (N23).
        // Exact transcript cursors survive a delayed legacy watermark write.
        // A title update cannot make an already seen reply unread again.
        final caughtUp = await _cursorCovers(db, reply);
        expect(
          caughtUp,
          visibility == 'visible',
          reason: '$visibility: $title',
        );
      }
      final saved = await query.getSingle();
      if (visibility == 'background') {
        navigator.currentState!.pop();
        _resume(tester);
      }
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      // The list sees the saved watermark after the chat route is gone.
      await tester.pumpWidget(
        createTestApp(
          overrides: [...setup.overrides, ..._realUnread(streamOverrides())],
          child: Scaffold(
            body: ConversationRow(
              conversation: saved,
              onTap: () {},
              onContextMenu: (_) {},
              onDelete: () async => false,
            ),
          ),
        ),
      );
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump(const Duration(milliseconds: 1));
      expect(
        find.bySemanticsLabel(RegExp('Unread messages')),
        visibility == 'visible' ? findsNothing : findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pump(const Duration(milliseconds: 1));
    });
  }
  _replyWithoutUpdatedAtTest();
  _replyStreamingWhileOpenTests();
}

/// An agent reply streams into a placeholder that never moves `updatedAt`.
/// The open chat must still read through it, or the list calls the reply
/// the reader just watched unread.
void _replyWithoutUpdatedAtTest() {
  _readStateWidgets('a reply that leaves updatedAt alone is read once seen', (
    tester,
  ) async {
    final setup = createTestOverrides();
    _closeDatabaseOwner = setup.db.close;
    final db = setup.db;
    final conversation = await insertTestConversation(
      db,
      title: 'Agent run',
      updatedAt: DateTime.now().subtract(const Duration(days: 1)),
    );
    final query = db.select(db.conversations)
      ..where((row) => row.id.equals(conversation.id));
    final navigator = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...setup.overrides,
          conversationRepositoryProvider.overrideWithValue(
            ConversationRepositoryImpl(db),
          ),
          ...streamOverrides(),
          liveConversationProvider(
            conversation.id,
          ).overrideWith((_) => query.watchSingleOrNull()),
        ],
        child: Navigator(
          key: navigator,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('List')),
          ),
        ),
      ),
    );
    unawaited(
      navigator.currentState!.push(
        MaterialPageRoute<void>(
          builder: (_) => ChatScreen(conversationId: conversation.id),
        ),
      ),
    );
    for (var i = 0; i < 12; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(
      (await query.getSingle()).lastReadAt,
      isNull,
      reason: 'an empty transcript has nothing to mark',
    );

    final reply = await insertTestMessage(
      db,
      conversationId: conversation.id,
      content: 'Done',
      role: MessageRole.assistant,
    );
    for (var i = 0; i < 8; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    final saved = await query.getSingle();
    expect(saved.updatedAt, conversation.updatedAt);
    expect(await _cursorCovers(db, reply), isTrue);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpWidget(
      createTestApp(
        overrides: [...setup.overrides, ..._realUnread(streamOverrides())],
        child: Scaffold(
          body: ConversationRow(
            conversation: saved,
            onTap: () {},
            onContextMenu: (_) {},
            onDelete: () async => false,
          ),
        ),
      ),
    );
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 50));
    }
    expect(find.bySemanticsLabel(RegExp('Unread messages')), findsNothing);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
  });
}

/// 1.5.157 phone check 4.3: the reader sent a prompt, went back to the list
/// before the answer finished, and the finished answer never showed unread.
/// The open chat had marked read through the streaming placeholder.
void _replyStreamingWhileOpenTests() {
  for (final staysUntilSettled in [false, true]) {
    final name = staysUntilSettled
        ? 'a reply watched until it settles is read'
        : 'a reply that settles after the reader left is unread';
    _readStateWidgets(name, (tester) async {
      final setup = createTestOverrides();
      _closeDatabaseOwner = setup.db.close;
      final db = setup.db;
      final conversation = await insertTestConversation(
        db,
        title: 'Adriatic Coast Essay',
        updatedAt: DateTime.now().subtract(const Duration(days: 1)),
      );
      final query = db.select(db.conversations)
        ..where((row) => row.id.equals(conversation.id));
      final navigator = GlobalKey<NavigatorState>();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...setup.overrides,
            conversationRepositoryProvider.overrideWithValue(
              ConversationRepositoryImpl(db),
            ),
            ...streamOverrides(),
            liveConversationProvider(
              conversation.id,
            ).overrideWith((_) => query.watchSingleOrNull()),
          ],
          child: Navigator(
            key: navigator,
            onGenerateRoute: (_) => MaterialPageRoute<void>(
              builder: (_) => const Scaffold(body: Text('List')),
            ),
          ),
        ),
      );
      unawaited(
        navigator.currentState!.push(
          MaterialPageRoute<void>(
            builder: (_) => ChatScreen(conversationId: conversation.id),
          ),
        ),
      );
      Future<void> settleFrames() async {
        for (var i = 0; i < 8; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await settleFrames();
      // The runtime writes the prompt, then the reply's placeholder; the
      // open chat gets a frame between the two.
      final messages = MessageRepositoryImpl(db);
      await messages.createMessage(
        conversationId: conversation.id,
        content: 'Write a poem',
        role: MessageRole.user,
      );
      await settleFrames();
      final reply = await messages.createMessage(
        conversationId: conversation.id,
        content: '',
        role: MessageRole.assistant,
        status: MessageStatus.streaming,
      );
      await settleFrames();
      if (!staysUntilSettled) {
        navigator.currentState!.pop();
        await settleFrames();
      }
      expect(
        await messages.completeStreamingMessage(reply!.id, 'A poem'),
        isTrue,
      );
      await settleFrames();
      final saved = await query.getSingle();
      expect(
        await _cursorCovers(db, reply),
        staysUntilSettled,
        reason: 'only a reply seen settled is behind the read mark',
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      await tester.pumpWidget(
        createTestApp(
          overrides: [...setup.overrides, ..._realUnread(streamOverrides())],
          child: Scaffold(
            body: ConversationRow(
              conversation: saved,
              onTap: () {},
              onContextMenu: (_) {},
              onDelete: () async => false,
            ),
          ),
        ),
      );
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(
        find.bySemanticsLabel(RegExp('Unread messages')),
        staysUntilSettled ? findsNothing : findsOneWidget,
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
    });
  }
}

/// The list check reads the real unread projection, so any stub a shared
/// helper installs for it is dropped. Each test unmounts before closing.
List<Override> _realUnread(List<Override> overrides) => [
  for (final override in overrides)
    if (override.origin != unseenLocalConversationIdsProvider) override,
];

void _resume(WidgetTester tester) {
  if (tester.binding.lifecycleState == AppLifecycleState.paused) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
  }
  if (tester.binding.lifecycleState == AppLifecycleState.hidden) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
  }
  if (tester.binding.lifecycleState == AppLifecycleState.inactive) {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
  }
}

Future<bool> _cursorCovers(AppDatabase db, Message message) async {
  final cursor =
      await (db.select(db.conversationReadCursors)
            ..where((row) => row.conversationId.equals(message.conversationId)))
          .getSingleOrNull();
  if (cursor == null) return false;
  final createdAt = message.createdAt.millisecondsSinceEpoch ~/ 1000;
  return cursor.messageCreatedAt > createdAt ||
      (cursor.messageCreatedAt == createdAt && cursor.messageId >= message.id);
}
