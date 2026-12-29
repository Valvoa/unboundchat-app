// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide isNull, isNotNull;
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/data/conversation_list_preview_cache.dart';
import 'package:unboundchat/features/chat/domain/conversation_list_item.dart';
import 'package:unboundchat/features/hermes/drift_hermes_messenger_repository.dart';
import 'package:unboundchat/features/hermes/hermes_messenger.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  testWidgets('injected preview runner settles the real projection', (
    tester,
  ) async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final id = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Saved'));
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            conversationId: id,
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            content: '**Saved reply**',
          ),
        );
    var batches = 0;
    final rows = ConversationListProjection(
      db,
      runPreviews: (inputs) async {
        batches++;
        return renderConversationListPreviews(inputs);
      },
    ).watch();
    await tester.pumpWidget(
      MaterialApp(
        home: StreamBuilder<List<ConversationListItem>>(
          stream: rows,
          builder: (context, snapshot) => snapshot.hasData
              ? Text(snapshot.data!.single.preview!)
              : const CircularProgressIndicator(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('Saved reply'), findsOneWidget);
    expect(batches, 1);
    await tester.pumpWidget(const SizedBox());
  });

  test('unchanged table updates do not re-project saved rows', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final id = await db
        .into(db.conversations)
        .insert(ConversationsCompanion.insert(title: 'Saved'));
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final emissions = <Object>[];
    final subscription = ConversationListProjection(
      db,
    ).watch().listen(emissions.add);
    addTearDown(subscription.cancel);
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(emissions, hasLength(1));
    // Drift invalidates at table granularity, including writes of equal values.
    await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
      const ConversationsCompanion(title: Value('Saved')),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(emissions, hasLength(1));
    await (db.update(db.conversations)..where((t) => t.id.equals(id))).write(
      const ConversationsCompanion(title: Value('Renamed')),
    );
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(emissions, hasLength(2));
    expect(
      logs,
      contains(
        allOf(
          contains('chat.list_projection.observed'),
          contains('triggerKind=table_update'),
          contains('reprojected=false'),
        ),
      ),
    );
  });

  test('one malformed saved row cannot hide healthy conversations', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    await db.customStatement(
      'INSERT INTO conversations (id,title,created_at) VALUES '
      "(1,'Private broken title','invalid private timestamp'),"
      "(2,'Healthy chat',1700000000)",
    );
    final rows = await ConversationListProjection(db).watch().first;
    expect(rows.map((r) => r.localConversationId), [2]);
    expect(
      lines,
      contains(
        allOf(
          contains('event=chat.conversation_list_row.degraded'),
          contains('errorCode=conversation_list_row_invalid'),
          // The failing stage and stored type are what a release log can
          // still say after obfuscation renames the error type.
          contains('stage=activity'),
          contains('activityType=text'),
        ),
      ),
    );
    expect(lines.join('\n'), isNot(contains('Private broken title')));
    expect(lines.join('\n'), isNot(contains('invalid private timestamp')));
    // A repaired row must rejoin the next snapshot; skipping never deletes it.
    await db.customStatement(
      'UPDATE conversations SET created_at=1800000000 WHERE id=1',
    );
    expect(
      (await ConversationListProjection(
        db,
      ).watch().first).map((r) => r.localConversationId),
      [1, 2],
    );
  });

  test('real and ISO-8601 activity values still list and sort', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await db.customStatement(
      'INSERT INTO conversations (id,title,created_at) VALUES '
      "(1,'Seconds',1700000000),"
      "(2,'Real seconds',1700000500.5),"
      "(3,'ISO text','2026-10-21T18:00:00.000Z')",
    );
    final rows = await ConversationListProjection(db).watch().first;
    expect(rows.map((r) => r.localConversationId), [3, 2, 1]);
    expect(rows.first.activityAt.toUtc(), DateTime.utc(2026, 10, 21, 18));
  });

  test(
    'one list orders both engines, archives locally and searches saved content',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final projection = ConversationListProjection(db);
      final native = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'Model chat',
              createdAt: Value(DateTime.utc(2026)),
              updatedAt: Value(DateTime.utc(2026, 1, 5)),
              isBookmarked: const Value(true),
            ),
          );
      final hermes = await DriftHermesMessengerRepository(db).bindChannel(
        gatewayId: 'gateway',
        localDeviceId: 'device',
        channelId: 'legacy',
        displayName: 'Agent chat',
      );
      await (db.update(
        db.conversations,
      )..where((t) => t.id.equals(hermes.conversationId))).write(
        ConversationsCompanion(updatedAt: Value(DateTime.utc(2026, 1, 2))),
      );
      await db
          .into(db.messages)
          .insert(
            MessagesCompanion.insert(
              conversationId: native,
              role: MessageRole.assistant,
              status: MessageStatus.sent,
              content: 'A local needle',
              createdAt: Value(DateTime.utc(2026, 1, 3)),
            ),
          );
      await DriftHermesMessengerRepository(db).queueText(
        conversationId: hermes.conversationId,
        text: 'Saved agent needle',
      );
      final rows = await projection.watch().first;
      expect(rows.map((r) => r.localConversationId), [
        hermes.conversationId,
        native,
      ]);
      expect(rows.map((r) => r.localConversationId).toSet().length, 2);
      await projection.setArchived(hermes.conversationId, archived: true);
      expect(
        (await projection.watch().first).map((r) => r.localConversationId),
        [native],
      );
      final archived = await projection.watch(archived: true).first;
      expect(archived.single.localConversationId, hermes.conversationId);
      expect(archived.single.archived, isTrue);
      final search = await projection.watch(search: 'needle').first;
      expect(search.length, 2);
      expect(search.first.archived, isTrue);
      expect(
        (await projection.watch(favoritesOnly: true).first)
            .single
            .localConversationId,
        native,
      );
      await DriftHermesMessengerRepository(db).applyRemoteEventBatch(
        gatewayId: 'gateway',
        nextCursor: 1,
        events: [
          HermesRemoteEvent(
            kind: HermesRemoteEventKind.message,
            channelId: 'legacy',
            eventId: 'inbound-event',
            relayMessageId: 'inbound-message',
            sequence: 1,
            direction: HermesMessageDirection.inbound,
            text: 'New inbound content',
            createdAt: DateTime.utc(2026, 10, 20),
          ),
        ],
      );
      expect(
        (await projection.watch(archived: true).first).single.archived,
        isTrue,
      );
      final saved = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(hermes.conversationId))).getSingle();
      expect(saved.pendingSync, isFalse);
      expect(saved.syncId, isNull);
      expect(await db.select(db.syncQueue).get(), isEmpty);
      await projection.setArchived(hermes.conversationId, archived: false);
      expect((await projection.watch().first).length, 2);
    },
  );

  test(
    'activity ties use local ID and search treats wildcard characters literally',
    () async {
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final projection = ConversationListProjection(db);
      for (final title in ['100% saved', '1000 saved']) {
        await db
            .into(db.conversations)
            .insert(
              ConversationsCompanion.insert(
                title: title,
                createdAt: Value(DateTime.utc(2026)),
              ),
            );
      }
      expect(
        (await projection.watch().first).map((r) => r.localConversationId),
        [2, 1],
      );
      expect(
        (await projection.watch(search: '100%').first).single.title,
        '100% saved',
      );
    },
  );
}
