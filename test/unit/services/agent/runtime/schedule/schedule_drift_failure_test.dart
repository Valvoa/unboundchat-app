// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:drift/native.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_schedule_job_repository.dart';
import 'package:unboundchat/services/agent/runtime/schedule/current_schedule_engine.dart';

void main() {
  test(
    'background Drift scan preserves a real competing SQLite lock',
    () async {
      final directory = await Directory('build').createTemp('cron-drift-');
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/private.sqlite');
      final db = AppDatabase.forTesting(
        NativeDatabase.createInBackground(file),
      );
      addTearDown(db.close);
      await db.customSelect('SELECT 1').get();
      final competing = sqlite3.open(file.path);
      addTearDown(competing.close);
      competing.execute('BEGIN EXCLUSIVE');
      addTearDown(() => competing.execute('ROLLBACK'));
      final lines = <String>[];
      final previous = debugPrint;
      debugPrint = (String? message, {int? wrapWidth}) {
        if (message != null) lines.add(message);
      };
      addTearDown(() => debugPrint = previous);
      final adapter = CurrentScheduleEngine(() async {
        await AgentScheduleJobRepository(db).list();
        throw StateError('Competing lock must refuse the scan');
      }, admitOrigin: (_) {});
      addTearDown(adapter.dispose);
      await expectLater(adapter.refresh(), throwsA(anything));
      final line = lines.singleWhere(
        (line) => line.contains('event=agent.runtime_cron_tick.failed'),
      );
      expect(line, contains('errorCode=agent_cron_sqlite_busy'));
      expect(line, isNot(contains('private')));
    },
  );
}
