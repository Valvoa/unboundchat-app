// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/foundation.dart';
import '../../../helpers/conversation_list_performance_fixture.dart';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/tables.dart';
import 'package:unboundchat/features/chat/data/conversation_list_projection.dart';
import 'package:unboundchat/features/chat/domain/math_preview_text.dart';

void main() {
  test('540 saved chats stay cheap after a single message write', () async {
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    addTearDown(db.close);
    await seedListPerformanceDatabase(db);
    final projection = ConversationListProjection(db);
    final events = StreamIterator(projection.watch());
    addTearDown(events.cancel);
    final cold = Stopwatch()..start();
    expect(await events.moveNext(), isTrue);
    cold.stop();
    expect(events.current, hasLength(540));
    final preview = Stopwatch()..start();
    for (var i = 0; i < 540; i++) {
      chatPreviewText('$listPerformanceBody\nMessage 19');
    }
    preview.stop();
    final update = Stopwatch()..start();
    await db
        .into(db.messages)
        .insert(
          MessagesCompanion.insert(
            // The first five fixture rows are Hermes: their previews are owned
            // by the shared Hermes reader, so this must change a local row.
            conversationId: 6,
            role: MessageRole.assistant,
            status: MessageStatus.sent,
            content: '$listPerformanceBody\nNew reply',
            createdAt: Value(DateTime.utc(2026, 2)),
          ),
        );
    expect(await events.moveNext(), isTrue);
    update.stop();
    final resume = Stopwatch()..start();
    expect(await projection.watch().first, hasLength(540));
    resume.stop();
    // Keep these timings visible in the test receipt, without saved content.
    debugPrint(
      'LIST_PERF cold_us=${cold.elapsedMicroseconds} update_us=${update.elapsedMicroseconds} resume_us=${resume.elapsedMicroseconds} previews_us=${preview.elapsedMicroseconds} rows=540 messages=10800 hermes=5',
    );
    expect(resume.elapsedMilliseconds, lessThan(100));
    expect(cold.elapsedMilliseconds, lessThan(2000));
    expect(update.elapsedMilliseconds, lessThan(100));
  });
}
