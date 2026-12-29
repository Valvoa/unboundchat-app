// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sqlite3/sqlite3.dart' as sqlite;
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_work_isolate.dart';

void main() {
  setUp(resetDatabaseWorkRunnerForTesting);
  tearDown(resetDatabaseWorkRunnerForTesting);

  test('read-only inspection uses the database work runner', () async {
    final directory = await Directory(
      'build/read-only-inspection-test',
    ).create(recursive: true);
    addTearDown(() => directory.delete(recursive: true));
    final file = File('${directory.path}/source.sqlite');
    final source = sqlite.sqlite3.open(file.path);
    source.execute('CREATE TABLE probe (id INTEGER PRIMARY KEY)');
    source.close();

    var runnerCalls = 0;
    databaseWorkRunnerForTesting = <R>(FutureOr<R> Function() work) async {
      runnerCalls++;
      return await work();
    };
    final result = await AppDatabase.inspectFileReadOnly(
      file,
      (database) async =>
          (await database
                  .customSelect('SELECT COUNT(*) AS n FROM probe')
                  .getSingle())
              .read<int>('n'),
    );

    expect(result, 0);
    expect(runnerCalls, 1);
  });
}
