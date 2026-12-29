// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/drift.dart' hide isNull;
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/cascade_delete.dart';
import 'package:unboundchat/core/database/conversation_preferences_store.dart';
import 'package:unboundchat/core/database/database.dart';

import '../../../helpers/test_database.dart';

class _CreationBoundary extends AppDatabase {
  _CreationBoundary(super.executor) : super.forTesting();

  @override
  MigrationStrategy get migration {
    final original = super.migration;
    return MigrationStrategy(
      onCreate: original.onCreate,
      onUpgrade: original.onUpgrade,
      beforeOpen: (_) => throw StateError('stop_before_drift_stamp'),
    );
  }
}

class _InterruptedBackfill extends ConversationPreferencesStore {
  _InterruptedBackfill(super.db, this.edit);
  final Future<void> Function() edit;
  bool interrupted = false;

  @override
  Future<ConversationPreference?> find(String identity) async {
    final row = await super.find(identity);
    if (!interrupted) {
      interrupted = true;
      await edit();
    }
    return row;
  }
}

void main() {
  test('fresh schema version survives the post-create interruption', () async {
    final root = await Directory('build').createTemp('creation-boundary-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/app.sqlite');
    final interrupted = _CreationBoundary(NativeDatabase(file));
    await expectLater(
      interrupted.customSelect('SELECT 1').get(),
      throwsStateError,
    );
    await interrupted.close();
    final raw = sqlite.sqlite3.open(file.path);
    try {
      expect(
        raw.select('PRAGMA user_version').single.values.single,
        AppDatabase.currentSchemaVersion,
      );
      expect(
        raw.select('SELECT count(*) FROM system_prompts').single.values.single,
        greaterThan(0),
      );
    } finally {
      raw.close();
    }
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    expect(await reopened.select(reopened.systemPrompts).get(), isNotEmpty);
  });

  test(
    'legacy favorite backfill cannot overwrite an intervening edit',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final conversation = await db
          .into(db.conversations)
          .insertReturning(
            ConversationsCompanion.insert(
              title: 'favorite',
              syncId: const Value('shared'),
              isBookmarked: const Value(true),
            ),
          );
      final live = ConversationPreferencesStore(db);
      final backfill = _InterruptedBackfill(
        db,
        () => live.setBookmarked(conversation.id, false),
      );
      await backfill.backfill(conversation);
      final preference =
          (await db.select(db.conversationPreferences).get()).single;
      expect(preference.isBookmarked, false);
      expect(preference.editedAtMicros, greaterThan(0));
      await live.apply(conversation.id);
      expect(
        (await db.select(db.conversations).getSingle()).isBookmarked,
        false,
      );
      expect(await db.select(db.syncQueue).get(), hasLength(1));
    },
  );

  for (final cloudOnly in [false, true]) {
    test(
      'bulk cleanup recursively removes sessions and pauses schedules cloudOnly=$cloudOnly',
      () async {
        final db = createTestDatabase();
        addTearDown(db.close);
        await db.customStatement(
          "INSERT INTO conversations(id,title,kind) VALUES(1,'cloud','local'),(2,'retained','hermesRelay')",
        );
        await db.customStatement(
          "INSERT INTO agent_sessions(id,session_uuid,kind,conversation_id,parent_session_id) VALUES(1,'00000000-0000-0000-0000-000000000001','chat',1,NULL),(2,'00000000-0000-0000-0000-000000000002','child',NULL,1),(3,'00000000-0000-0000-0000-000000000003','child',NULL,2),(4,'00000000-0000-0000-0000-000000000004','chat',2,NULL)",
        );
        await db.customStatement(
          "INSERT INTO agent_session_messages(session_id,seq,role,kind,content_json) VALUES(3,1,'user','normal','[]'),(4,1,'user','normal','[]')",
        );
        await db.customStatement(
          "INSERT INTO agent_schedule_jobs(id,job_uuid,prompt,schedule_expr,schedule_kind,time_zone,conversation_id) VALUES(1,'00000000-0000-0000-0000-000000000001','p','every 1h','interval','UTC',1),(2,'00000000-0000-0000-0000-000000000002','p','every 1h','interval','UTC',2),(3,'00000000-0000-0000-0000-000000000003','p','every 1h','interval','UTC',NULL)",
        );
        if (cloudOnly) {
          await db.deleteCloudConversationDataPreservingHermes();
        } else {
          await db.deleteAllConversationDataCascade();
        }
        final sessions = await db.select(db.agentSessions).get();
        expect(sessions.map((s) => s.id), cloudOnly ? [4] : isEmpty);
        expect(
          (await db.select(db.agentSessionMessages).get()).map(
            (m) => m.sessionId,
          ),
          cloudOnly ? [4] : isEmpty,
        );
        final jobs = await (db.select(
          db.agentScheduleJobs,
        )..orderBy([(j) => OrderingTerm.asc(j.id)])).get();
        expect(jobs.first.paused, true);
        expect(jobs.first.pausedReason, 'conversation_deleted');
        expect(jobs[1].paused, !cloudOnly);
        expect(jobs[2].paused, false);
      },
    );
  }
}
