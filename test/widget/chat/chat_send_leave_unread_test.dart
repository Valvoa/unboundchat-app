// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart' show Value;
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/database/tables.dart'
    show MessageRole, MessageStatus;
import 'package:unboundchat/features/chat/data/repositories/conversation_repository_impl.dart';
import 'package:unboundchat/features/chat/data/repositories/message_repository_impl.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/chat/presentation/providers/conversation_unread_providers.dart';
import 'package:unboundchat/features/chat/presentation/screens/chat_screen.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversation_row.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

/// 1.5.158 phone check N23: leaving the chat 2-4 s after sending left the
/// finished reply read, 4 times out of 4.
///
/// A send stores the chat row before the transcript shows its prompt.
/// `updateLastModel` runs before the runtime writes the prompt, a new chat
/// exists before its first prompt, and the prompt's own row update can reach
/// the open chat before the transcript shows the prompt. The prompt then
/// lands in the stored second of that row, which the open chat had already
/// marked read.
void main() {
  setUp(initTestPreferences);

  for (final leave in _Leave.values) {
    testWidgets('the model write lands first; leave ${leave.label}', (
      tester,
    ) async {
      final chat = await _OpenChat.mount(tester);
      await ConversationRepositoryImpl(
        chat.db,
      ).updateLastModel(chat.id, 'gpt-6', 'openRouter');
      await chat.frames();
      final sent = await chat.storedUpdatedAt();
      if (leave == _Leave.beforePrompt) await chat.leave();
      final prompt = await chat.prompt(sent);
      await chat.frames();
      final reply = await chat.message(
        MessageRole.assistant,
        sent,
        status: MessageStatus.streaming,
      );
      await chat.frames();
      if (leave == _Leave.beforeFirstToken) await chat.leave();
      await chat.settle(reply);

      final saved = await chat.saved();
      expect(saved.lastReadAt!.isBefore(prompt.createdAt), isTrue);
      expect(await chat.listShowsUnread(saved), isTrue);
    });
  }

  for (final stays in [false, true]) {
    testWidgets("the prompt's row update streams in before the prompt; "
        '${stays ? 'stay' : 'leave'}', (tester) async {
      final gate = _WindowGate();
      final chat = await _OpenChat.mount(tester, gate: gate);
      final messages = MessageRepositoryImpl(chat.db);
      gate.hold();
      final prompt = await messages.createMessage(
        conversationId: chat.id,
        content: 'Write a story',
        role: MessageRole.user,
      );
      await chat.frames();
      if (!stays) await chat.leave();
      gate.release();
      await chat.frames();
      final reply = await messages.createMessage(
        conversationId: chat.id,
        content: '',
        role: MessageRole.assistant,
        status: MessageStatus.streaming,
      );
      await chat.frames();
      expect(
        await messages.completeStreamingMessage(reply!.id, 'A story'),
        isTrue,
      );
      await chat.frames();

      final saved = await chat.saved();
      expect(saved.lastReadAt!.isBefore(prompt!.createdAt), !stays);
      expect(await chat.listShowsUnread(saved), !stays);
    });
  }

  testWidgets('a new chat is unread when left before its first token', (
    tester,
  ) async {
    final chat = await _OpenChat.mount(tester, history: false);
    final created = await chat.storedUpdatedAt();
    expect(
      (await chat.saved()).lastReadAt,
      isNull,
      reason: 'an empty transcript has nothing to mark',
    );
    final prompt = await chat.prompt(created);
    await chat.frames();
    final reply = await chat.message(
      MessageRole.assistant,
      created,
      status: MessageStatus.streaming,
    );
    await chat.frames();
    await chat.leave();
    await chat.settle(reply);

    final saved = await chat.saved();
    expect(saved.lastReadAt?.isBefore(prompt.createdAt) ?? true, isTrue);
    expect(await chat.listShowsUnread(saved), isTrue);
  });

  testWidgets('a reply watched until it settles stays read', (tester) async {
    final chat = await _OpenChat.mount(tester);
    await ConversationRepositoryImpl(
      chat.db,
    ).updateLastModel(chat.id, 'gpt-6', 'openRouter');
    await chat.frames();
    final sent = await chat.storedUpdatedAt();
    await chat.prompt(sent);
    await chat.frames();
    final reply = await chat.message(
      MessageRole.assistant,
      sent,
      status: MessageStatus.streaming,
    );
    await chat.frames();
    await chat.settle(reply);

    final saved = await chat.saved();
    expect(saved.lastReadAt, sent);
    expect(await chat.listShowsUnread(saved), isFalse);
  });
}

enum _Leave {
  beforePrompt('before the prompt shows'),
  beforeFirstToken('before the first token');

  const _Leave(this.label);
  final String label;
}

/// A chat screen over a real Drift database, read once through a settled
/// exchange from the day before.
final class _OpenChat {
  _OpenChat._(this.tester, this.db, this.overrides, this.id);

  final WidgetTester tester;
  final AppDatabase db;
  final List<Override> overrides;
  final int id;
  final navigator = GlobalKey<NavigatorState>();
  late final Future<void> Function() close;

  static Future<_OpenChat> mount(
    WidgetTester tester, {
    bool history = true,
    _WindowGate? gate,
  }) async {
    final setup = createTestOverrides();
    final db = setup.db;
    // The real transcript window, behind a gate the race test can hold.
    final windows = ProviderContainer(
      overrides: [databaseProvider.overrideWithValue(db)],
    );
    var closed = false;
    Future<void> close() async {
      if (closed) return;
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump(const Duration(milliseconds: 1));
      windows.dispose();
      closed = true;
      await tester.runAsync(db.close);
    }

    addTearDown(close);
    final yesterday = DateTime.now().subtract(const Duration(days: 1));
    final read = DateTime.fromMillisecondsSinceEpoch(
      yesterday.millisecondsSinceEpoch ~/ 1000 * 1000,
    );
    final id = await db
        .into(db.conversations)
        .insert(
          ConversationsCompanion.insert(
            title: 'Lighthouse',
            updatedAt: Value(history ? read : DateTime.now()),
            lastReadAt: Value(history ? read : null),
          ),
        );
    final chat = _OpenChat._(tester, db, setup.overrides, id)..close = close;
    if (history) {
      await chat.message(
        MessageRole.user,
        read.subtract(const Duration(seconds: 3)),
      );
      await chat.message(MessageRole.assistant, read);
    }
    final watchWindow = windows.read(messageWindowWatchProvider);
    final row = db.select(db.conversations)..where((t) => t.id.equals(id));
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...setup.overrides,
          conversationRepositoryProvider.overrideWithValue(
            ConversationRepositoryImpl(db),
          ),
          ...streamOverrides(),
          liveConversationProvider(
            id,
          ).overrideWith((_) => row.watchSingleOrNull()),
          if (gate != null)
            messageWindowWatchProvider.overrideWithValue(
              (conversationId, oldest) =>
                  gate.wrap(watchWindow(conversationId, oldest)),
            ),
        ],
        child: Navigator(
          key: chat.navigator,
          onGenerateRoute: (_) => MaterialPageRoute<void>(
            builder: (_) => const Scaffold(body: Text('List')),
          ),
        ),
      ),
    );
    unawaited(
      chat.navigator.currentState!.push(
        MaterialPageRoute<void>(builder: (_) => ChatScreen(conversationId: id)),
      ),
    );
    await chat.frames(12);
    return chat;
  }

  Future<void> frames([int count = 8]) async {
    for (var i = 0; i < count; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  Future<void> leave() async {
    navigator.currentState!.pop();
    await frames();
  }

  Future<Conversation> saved() =>
      (db.select(db.conversations)..where((t) => t.id.equals(id))).getSingle();

  Future<DateTime> storedUpdatedAt() async => (await saved()).updatedAt;

  Future<Message> message(
    MessageRole role,
    DateTime createdAt, {
    MessageStatus status = MessageStatus.sent,
  }) async {
    final messageId = await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: id,
            content: role.name,
            role: role,
            status: status,
            createdAt: Value(createdAt),
          ),
        );
    return (db.select(
      db.messages,
    )..where((t) => t.id.equals(messageId))).getSingle();
  }

  /// What `createMessage` stores for a prompt, pinned to the stored second
  /// [at] so the prompt shares the second of the row write before it.
  Future<Message> prompt(DateTime at) => db.transaction(() async {
    final prompt = await message(MessageRole.user, at);
    await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
      ConversationsCompanion(updatedAt: Value(at)),
    );
    return prompt;
  });

  Future<void> settle(Message reply) async {
    expect(
      await MessageRepositoryImpl(
        db,
      ).completeStreamingMessage(reply.id, 'Done'),
      isTrue,
    );
    await frames();
  }

  /// The chat list row for [saved], read from the real unread projection.
  Future<bool> listShowsUnread(Conversation saved) async {
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    await tester.pumpWidget(
      createTestApp(
        overrides: [...overrides, ..._realUnread(streamOverrides())],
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
    expect(tester.takeException(), isNull);
    final unread = find
        .bySemanticsLabel(RegExp('Unread messages'))
        .evaluate()
        .isNotEmpty;
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump(const Duration(milliseconds: 1));
    // Stop the real trace writer before testWidgets checks pending timers.
    await close();
    return unread;
  }
}

/// The list check reads the real unread projection, so any stub a shared
/// helper installs for it is dropped.
List<Override> _realUnread(List<Override> overrides) => [
  for (final override in overrides)
    if (override.origin != unseenLocalConversationIdsProvider) override,
];

/// Holds the transcript window's updates, so a chat row update can reach the
/// open chat before the transcript shows the prompt written with it.
final class _WindowGate {
  bool _held = false;
  final _flushes = <void Function()>{};

  void hold() => _held = true;

  void release() {
    _held = false;
    for (final flush in [..._flushes]) {
      flush();
    }
  }

  Stream<List<Message>> wrap(Stream<List<Message>> source) =>
      Stream<List<Message>>.multi((sink) {
        List<Message>? latest;
        void flush() {
          final held = latest;
          latest = null;
          if (held != null) sink.add(held);
        }

        _flushes.add(flush);
        final subscription = source.listen(
          (messages) => _held ? latest = messages : sink.add(messages),
          onError: sink.addError,
          onDone: sink.close,
        );
        sink.onCancel = () {
          _flushes.remove(flush);
          return subscription.cancel();
        };
      });
}
