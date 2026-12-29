// SPDX-License-Identifier: MIT
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  // Riverpod pauses a stream provider whose last consumer left the tree, and
  // the partition boundary removes the whole app before it closes the
  // database. Drift accepts no done event on a paused listener, so a close
  // that joined that delivery waited for a resume that only the post-close
  // rebuild could cause, and sign-out spun forever.
  test('native close never waits for a paused query-stream listener', () async {
    final database = AppDatabase.forTesting(
      NativeDatabase.memory(),
      localDataIdentity: LocalDataIdentity.authenticated('account-a'),
    );
    var done = false;
    final subscription = database
        .select(database.agentTraceRecords)
        .watch()
        .listen((_) {}, onDone: () => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    subscription.pause();

    await database.close().timeout(const Duration(seconds: 2));

    // The paused consumer still learns the stream ended once it resumes.
    expect(done, isFalse);
    subscription.resume();
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(done, isTrue);
  });

  test(
    'table-update observers paused mid-event do not hold native close',
    () async {
      final database = AppDatabase.forTesting(NativeDatabase.memory());
      final subscription = database.tableUpdates().listen((_) {});
      subscription.pause();
      await database
          .into(database.folders)
          .insert(FoldersCompanion.insert(name: 'Representative folder'));

      await database.close().timeout(const Duration(seconds: 2));
      await subscription.cancel();
    },
  );

  test('a close without paused listeners still settles every stream', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final database = AppDatabase.forTesting(NativeDatabase.memory());
    var done = false;
    database
        .select(database.agentTraceRecords)
        .watch()
        .listen((_) {}, onDone: () => done = true);
    await Future<void>.delayed(const Duration(milliseconds: 20));

    await database.close().timeout(const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 20));

    expect(done, isTrue);
    expect(logs, isNot(contains(contains('event=storage.database_close'))));
  });
}
