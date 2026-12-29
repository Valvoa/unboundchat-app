// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/native.dart';
import 'package:drift/drift.dart' show Value;
import 'package:unboundchat/core/database/tables.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/services/icon_classifier/conversation_icon_classifier.dart';
import 'package:unboundchat/services/icon_classifier/hermes_title_icons.dart';

import '../../../helpers/icon_classifier_asset.dart';
import '../../../helpers/silent_error_log_capture.dart';

void main() {
  for (final boundary in ['icon', 'marker']) {
    test('owner loss during $boundary SQL rolls back that write', () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      var current = true;
      final db = AppDatabase.forTesting(
        NativeDatabase.memory(
          setup: (native) {
            native.createFunction(
              functionName: 'retire_icon_owner',
              argumentCount: const sqlite.AllowedArgumentCount(0),
              directOnly: false,
              function: (_) {
                current = false;
                return null;
              },
            );
          },
        ),
      );
      addTearDown(db.close);
      await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'private-canary',
              kind: const Value(ConversationKind.hermesRelay),
            ),
          );
      final target = boundary == 'icon'
          ? 'UPDATE OF emoji ON conversations'
          : 'INSERT ON sync_state';
      await db.customStatement(
        'CREATE TRIGGER retire_owner BEFORE $target '
        'BEGIN SELECT retire_icon_owner(); END',
      );
      final updater = HermesTitleIcons(
        db,
        ConversationIconClassifier(loadAsset: () async => testIconAsset()),
        Zone.current,
        () => current,
      );
      await updater.backfill();
      if (boundary == 'icon') {
        expect((await db.select(db.conversations).getSingle()).emoji, isNull);
      }
      expect(await db.select(db.syncState).get(), isEmpty);
      expect(
        logs.lines.join('\n'),
        contains('model.icon_classifier_backfill.cancelled'),
      );
      expect(logs.lines.join('\n'), contains('errorRuntimeType=StateError'));
      expect(
        logs.lines.join('\n'),
        contains('errorCode=local_data_work_admission_blocked'),
      );
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    });
  }

  test('a failed Hermes icon write is content-free and reported', () async {
    final logs = SilentErrorLogCapture()..install();
    addTearDown(logs.clear);
    final db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
    await db.close();
    final updater = HermesTitleIcons(
      db,
      ConversationIconClassifier(loadAsset: () async => testIconAsset()),
      Zone.current,
      () => true,
    );
    updater.schedule(1, 'private-canary');
    await updater.settle();
    expect(
      logs.lines.join('\n'),
      contains('model.icon_classifier_persist.failed'),
    );
    expect(logs.lines.join('\n'), contains('errorRuntimeType=StateError'));
    expect(logs.lines.join('\n'), contains('errorCode=async_read_failed'));
    expect(logs.lines.join('\n'), isNot(contains('private-canary')));
  });

  test(
    'a refused icon UPDATE rolls back and reports its failure without content',
    () async {
      final logs = SilentErrorLogCapture()..install();
      addTearDown(logs.clear);
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      addTearDown(db.close);
      final id = await db
          .into(db.conversations)
          .insert(
            ConversationsCompanion.insert(
              title: 'private-canary',
              kind: const Value(ConversationKind.hermesRelay),
            ),
          );
      await db.customStatement(
        "CREATE TRIGGER refuse_icon BEFORE UPDATE OF emoji ON conversations "
        "BEGIN SELECT RAISE(ABORT, 'controlled icon refusal'); END",
      );
      final updater = HermesTitleIcons(
        db,
        ConversationIconClassifier(loadAsset: () async => testIconAsset()),
        Zone.current,
        () => true,
      );
      updater.schedule(id, 'private-canary');
      await updater.settle();
      final row = await (db.select(
        db.conversations,
      )..where((t) => t.id.equals(id))).getSingle();
      expect(row.emoji, isNull);
      expect(
        logs.lines.join('\n'),
        contains('model.icon_classifier_persist.failed'),
      );
      expect(logs.lines.join('\n'), contains('errorRuntimeType='));
      expect(logs.lines.join('\n'), contains('errorCode=async_read_failed'));
      expect(logs.lines.join('\n'), isNot(contains('private-canary')));
    },
  );
}
