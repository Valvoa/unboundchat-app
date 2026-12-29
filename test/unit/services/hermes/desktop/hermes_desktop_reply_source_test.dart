// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart'
    show Value, QueryInterceptor, QueryExecutor, ApplyInterceptor;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/hermes/desktop/hermes_desktop_reply_source.dart';

void main() {
  test(
    'bounded watcher suppresses history and emits only delivery changes',
    () async {
      final reads = _ReadBudget();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
      );
      final repository = DriftHermesMessengerRepository(db);
      final chat = await repository.bindChannel(
        gatewayId: 'gw',
        channelId: 'channel',
        displayName: 'Chat',
        localDeviceId: 'device',
      );
      final channel = await db.select(db.hermesChannelBindings).getSingle();
      // Retained live history has bodies large enough that hydrating it is costly.
      await db.batch((batch) {
        for (var n = 1; n <= 1000; n++) {
          batch.insert(
            db.messages,
            MessagesCompanion.insert(
              conversationId: chat.conversationId,
              content: 'private history ' * 100,
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
        }
      });
      final messages = await db.select(db.messages).get();
      await db.batch((batch) {
        for (final message in messages) {
          batch.insert(
            db.hermesMessageBindings,
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channel.id,
              localMessageId: message.id,
              author: HermesMessageAuthor.assistant,
              direction: HermesMessageDirection.inbound,
              eventId: Value('saved-${message.id}'),
              sequence: Value(message.id),
            ),
          );
        }
      });
      reads.enabled = true;
      final snapshots = <HermesDesktopReplyBatch>[];
      final errors = <Object>[];
      final updates = StreamController<void>.broadcast();
      final subscription = watchHermesDesktopReplies(db).listen(
        (batch) {
          snapshots.add(batch);
          updates.add(null);
        },
        onError: (Object error) {
          errors.add(error);
          updates.add(null);
        },
      );
      addTearDown(() async {
        await subscription.cancel().timeout(const Duration(seconds: 3));
        await updates.close();
        await db.close();
      });
      await updates.stream.first.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw StateError('baseline'),
      );
      expect(snapshots.single.baseline, isTrue);
      expect(
        snapshots.single.replies,
        isEmpty,
        reason: 'Startup must not hydrate retained delivery history',
      );
      expect(snapshots.single.liveChats, {chat.conversationId});

      final imported = await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: chat.conversationId,
              content: 'Imported answer',
              role: MessageRole.assistant,
              status: MessageStatus.sent,
            ),
          );
      final historyUpdate = updates.stream.first;
      await db
          .into(db.hermesMessageBindings)
          .insert(
            HermesMessageBindingsCompanion.insert(
              channelBindingId: channel.id,
              localMessageId: imported,
              author: HermesMessageAuthor.assistant,
              direction: HermesMessageDirection.inbound,
              eventId: const Value('history-event'),
            ),
          );
      await historyUpdate.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw StateError('history'),
      );
      expect(snapshots.expand((s) => s.replies), isEmpty);

      Future<HermesDesktopReply> receive(
        int n,
        HermesRemoteEventKind kind,
        String text,
      ) async {
        final next = updates.stream.firstWhere(
          (_) => snapshots.last.replies.any((r) => r.eventId == 'event-$n'),
        );
        await repository.applyRemoteEventBatch(
          gatewayId: 'gw',
          nextCursor: n,
          events: [
            HermesRemoteEvent(
              kind: kind,
              channelId: 'channel',
              eventId: 'event-$n',
              relayMessageId: 'message',
              sequence: n,
              direction: HermesMessageDirection.inbound,
              text: text,
              createdAt: DateTime.utc(2026, 10, 24),
            ),
          ],
        );
        await next.timeout(
          const Duration(seconds: 3),
          onTimeout: () => throw StateError('delivery or read mark'),
        );
        expect(snapshots.last.replies, hasLength(1));
        return snapshots.last.replies.single;
      }

      final first = await receive(
        1001,
        HermesRemoteEventKind.message,
        '💬 Thinking',
      );
      expect(
        (await readHermesDesktopReply(repository, first))?.text,
        '💬 Thinking',
      );
      final second = await receive(
        1002,
        HermesRemoteEventKind.edit,
        'Real answer',
      );
      expect(second.bindingId, first.bindingId);
      expect(
        (await readHermesDesktopReply(repository, second))?.text,
        'Real answer',
      );
      reads.failAfterFullPage = true;
      final pageFailure = updates.stream.firstWhere((_) => errors.isNotEmpty);
      final burst = updates.stream.firstWhere(
        (_) => snapshots.any(
          (batch) =>
              batch.replies.any((reply) => reply.eventId == 'event-1262'),
        ),
      );
      await repository.applyRemoteEventBatch(
        gatewayId: 'gw',
        nextCursor: 1262,
        events: [
          for (var n = 1003; n <= 1262; n++)
            HermesRemoteEvent(
              kind: HermesRemoteEventKind.message,
              channelId: 'channel',
              eventId: 'event-$n',
              relayMessageId: 'message-$n',
              sequence: n,
              direction: HermesMessageDirection.inbound,
              text: 'New answer',
              createdAt: DateTime.utc(2026, 10, 24),
            ),
        ],
      );
      await pageFailure.timeout(const Duration(seconds: 5));
      expect(errors.single, isA<StateError>());
      // A later invalidation retries the failed page, not already emitted IDs.
      await (db.update(db.conversations)
            ..where((c) => c.id.equals(chat.conversationId)))
          .write(ConversationsCompanion(lastReadAt: Value(DateTime.utc(2027))));
      await burst.timeout(const Duration(seconds: 5));
      expect(snapshots.expand((s) => s.replies), hasLength(262));
      final delivered = snapshots.expand((s) => s.replies).length;
      final next = updates.stream.first;
      await (db.update(db.conversations)
            ..where((c) => c.id.equals(chat.conversationId)))
          .write(ConversationsCompanion(lastReadAt: Value(DateTime.utc(2028))));
      await next.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw StateError('delivery or read mark'),
      );
      expect(
        snapshots.last.replies,
        isEmpty,
        reason: 'Read marks must not reload deliveries',
      );
      expect(snapshots.expand((s) => s.replies), hasLength(delivered));

      final deletion = updates.stream.firstWhere(
        (_) => snapshots.last.liveChats.isEmpty,
      );
      await (db.update(db.messages)
            ..where((m) => m.conversationId.equals(chat.conversationId)))
          .write(const MessagesCompanion(isDeleted: Value(true)));
      await deletion.timeout(
        const Duration(seconds: 3),
        onTimeout: () => throw StateError('deletion'),
      );
      expect(snapshots.last.liveChats, isEmpty);
      expect(snapshots.every((s) => s.replies.length <= 128), isTrue);
      expect(reads.largestResult, lessThanOrEqualTo(128));
      expect(
        reads.retainedBodyBytes,
        0,
        reason:
            'No retained history content may cross the watcher query boundary',
      );
    },
  );
}

class _ReadBudget extends QueryInterceptor {
  bool enabled = false;
  int largestResult = 0;
  int retainedBodyBytes = 0;
  bool failAfterFullPage = false, failNextPage = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final deliveryPage = statement.contains('LIMIT 128');
    if (deliveryPage && failNextPage) {
      failNextPage = false;
      throw StateError('private-query-failure');
    }
    final rows = await executor.runSelect(statement, args);
    if (deliveryPage && rows.length == 128 && failAfterFullPage) {
      failAfterFullPage = false;
      failNextPage = true;
    }
    if (enabled) {
      if (rows.length > largestResult) largestResult = rows.length;
      for (final row in rows) {
        for (final value in row.values) {
          if (value is String && value.contains('private history')) {
            retainedBodyBytes += value.length;
          }
        }
      }
    }
    return rows;
  }
}
