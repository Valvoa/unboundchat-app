// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' hide Column, isNull;
import 'package:drift/native.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';

import '_harness/perf_fixtures.dart';
import '_harness/perf_metrics.dart';

void main() {
  for (final fixture in PerfFixture.values) {
    test('${fixture.name} seed is complete, stable and isolated', () async {
      final a = AppDatabase.forTesting(NativeDatabase.memory());
      final b = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(a.close);
      addTearDown(b.close);
      final seed = await fixture.seed(a);
      await fixture.seed(b);
      final first = await readPerfSeed(a);
      expect(await readPerfSeed(b), first);
      expect(first['conversations'], hasLength(fixture.conversations));
      expect(first['messages'], hasLength(fixture.messageTotal));
      expect(first['attachments'], hasLength(fixture.attachmentTotal));
      final conversations = await a.select(a.conversations).get();
      final messages = await a.select(a.messages).get();
      final attachments = await a.select(a.attachments).get();
      for (final c in conversations) {
        expect(c.kind, ConversationKind.local);
        expect(c.isAgentic, isFalse);
        expect(c.syncId, 'perf-${fixture.name}-c-${c.id}');
        expect(c.createdAt.toUtc(), perfBaseTime);
        expect(c.updatedAt.toUtc(), perfBaseTime);
        expect(c.syncedAt, isNull);
        expect(c.lastReadAt, isNull);
        final history = messages
            .where((m) => m.conversationId == c.id)
            .toList();
        expect(history, hasLength(fixture.messagesPerConversation));
        for (var i = 0; i < history.length; i++) {
          final m = history[i];
          expect(m.id, (c.id - 1) * fixture.messagesPerConversation + i + 1);
          expect(m.syncId, 'perf-${fixture.name}-m-${m.id}');
          expect(m.content, fixture.content(c.id, i));
          expect(m.createdAt.toUtc(), perfBaseTime.add(Duration(seconds: i)));
          expect(m.status, MessageStatus.sent);
          expect(m.syncedAt, isNull);
          expect(m.role, i.isEven ? MessageRole.user : MessageRole.assistant);
          final files = attachments.where((a) => a.messageId == m.id).toList();
          expect(files, hasLength(i.isEven ? fixture.attachmentsPerUser : 0));
          for (final file in files) {
            expect(file.type, AttachmentType.document);
            expect(file.syncId, 'perf-${fixture.name}-a-${file.id}');
            expect(file.filePath, 'perf-metadata/document-${file.id}.txt');
            expect(file.fileName, 'document-${file.id}.txt');
            expect(file.fileSize, 128);
            expect(file.mimeType, 'text/plain');
            expect(file.thumbnailPath, isNull);
          }
        }
      }
      expect(seed.conversationIds, conversations.map((c) => c.id));
      expect(
        seed.messageIds,
        messages
            .where((m) => m.conversationId == seed.conversationId)
            .map((m) => m.id),
      );
      await a.delete(a.attachments).go();
      await a.delete(a.messages).go();
      expect(await readPerfSeed(b), first);
    });
  }

  test('SELECT boundary counts completed queries and returned rows', () async {
    final counter = PerfQueries();
    final db = AppDatabase.forTesting(
      NativeDatabase.memory().interceptWith(counter),
    );
    addTearDown(db.close);
    await PerfFixture.values.last.seed(db);
    counter.reset();
    await db.customSelect('SELECT id FROM messages WHERE id = -1').get();
    await db
        .customSelect(
          'SELECT id FROM messages WHERE id = ?',
          variables: [const Variable(1)],
        )
        .get();
    await db
        .customSelect('SELECT id FROM attachments WHERE message_id = 1')
        .get();
    final snapshot = counter.snapshot();
    expect(snapshot, {
      'selects': 3,
      'rowsRead': 5,
      'messageSelects': 2,
      'messageRowsRead': 1,
      'attachmentSelects': 1,
      'attachmentRowsRead': 4,
    });
    final report = perfReport(
      PerfFixture.values.last,
      'calibration',
      snapshot,
      {},
    );
    expect(report['queries'], snapshot);
    expect(report['rowsReadDefinition'], rowsReadDefinition);
    counter.reset();
    await db.customSelect('SELECT id FROM messages LIMIT 2').get();
    expect(counter.snapshot()['selects'], 1);
    expect(counter.snapshot()['rowsRead'], 2);
    await expectLater(
      db.customSelect('SELECT missing_column FROM messages').get(),
      throwsA(isA<Exception>()),
    );
    expect(counter.snapshot()['selects'], 1);
    expect(snapshot['selects'], 3);
  });

  testWidgets('element counts scope, identity, reset and callback cleanup', (
    tester,
  ) async {
    final old = debugOnRebuildDirtyWidget;
    final key = GlobalKey();
    final ticks = ValueNotifier(0);
    addTearDown(ticks.dispose);
    final counter = PerfBuilds(key, types: {_Probe});
    try {
      counter.install();
      await tester.pumpWidget(
        Directionality(
          textDirection: TextDirection.ltr,
          child: Column(
            children: [
              SizedBox(
                key: key,
                child: ValueListenableBuilder<int>(
                  valueListenable: ticks,
                  builder: (_, n, _) => _Probe(n),
                ),
              ),
              const _Probe(100),
            ],
          ),
        ),
      );
      expect(counter.snapshot()['_Probe'], {'mount': 1, 'update': 0});
      counter.reset();
      ticks.value++;
      await tester.pump();
      expect(counter.snapshot()['_Probe'], {'mount': 0, 'update': 1});
      final captured = counter.snapshot();
      final report = perfReport(
        PerfFixture.small,
        'calibration',
        PerfQueries().snapshot(),
        captured,
      );
      expect(report['builds'], captured);
      counter.reset();
      expect(counter.snapshot()['_Probe'], {'mount': 0, 'update': 0});
      expect(captured['_Probe'], {'mount': 0, 'update': 1});
      throw StateError('exercise finally');
    } on StateError catch (error) {
      expect(error.message, 'exercise finally');
    } finally {
      counter.dispose();
    }
    expect(debugOnRebuildDirtyWidget, same(old));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _Probe extends StatelessWidget {
  const _Probe(this.value);
  final int value;
  @override
  Widget build(BuildContext context) => SizedBox(width: value.toDouble());
}
