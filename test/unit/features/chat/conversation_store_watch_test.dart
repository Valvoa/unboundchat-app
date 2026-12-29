// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/features/chat/data/conversation_store_watch.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

void main() {
  late AppDatabase db;
  setUp(() async {
    db = AppDatabase.forTesting(NativeDatabase.memory());
    await db.customSelect('SELECT 1').get();
  });
  tearDown(() async => db.close());

  test(
    'a hundred writes during a read cause one fresh read, not a backlog',
    () async {
      final release = Completer<void>();
      final entered = Completer<void>();
      final refreshed = Completer<void>();
      var reads = 0;
      var revision = 0;
      final values = <int>[];
      final subscription = watchConversationStore(
        db,
        TableUpdateQuery.onTable(db.messages),
        () async {
          reads++;
          final value = revision;
          if (reads == 1) {
            entered.complete();
            await release.future;
          } else {
            if (!refreshed.isCompleted) refreshed.complete();
          }
          return value;
        },
        coalesce: true,
      ).listen(values.add);
      addTearDown(subscription.cancel);
      await entered.future;
      for (var i = 0; i < 100; i++) {
        revision++;
        db.notifyUpdates({TableUpdate.onTable(db.messages)});
        await Future<void>.delayed(Duration.zero);
      }
      release.complete();
      await refreshed.future;
      await Future<void>.delayed(Duration.zero);
      expect(reads, 2);
      expect(values, [0, 100]);
      subscription.pause();
      for (var i = 0; i < 100; i++) {
        revision++;
        db.notifyUpdates({TableUpdate.onTable(db.messages)});
      }
      await Future<void>.delayed(Duration.zero);
      expect(reads, 2);
      subscription.resume();
      await Future<void>.delayed(Duration.zero);
      expect(reads, 3);
      expect(values.last, 200);
    },
  );

  test(
    'failed reads log a stable code, reach the listener, and recover',
    () async {
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var broken = true;
      final failed = Completer<Object>();
      final recovered = Completer<int>();
      final stream =
          watchConversationStore(
            db,
            TableUpdateQuery.onTable(db.messages),
            () async {
              if (broken) throw StateError('PRIVATE detail');
              return 7;
            },
            coalesce: true,
          ).listen(
            recovered.complete,
            onError: (Object error) => failed.complete(error),
          );
      addTearDown(stream.cancel);
      expect(await failed.future, isA<StateError>());
      expect(
        logs.join('\n'),
        contains('event=chat.conversation_list_load.failed'),
      );
      expect(
        logs.join('\n'),
        contains('errorCode=conversation_list_load_failed'),
      );
      expect(logs.join('\n'), contains('errorType=StateError'));
      expect(logs.join('\n'), isNot(contains('PRIVATE')));
      broken = false;
      db.notifyUpdates({TableUpdate.onTable(db.messages)});
      expect(await recovered.future, 7);
    },
  );
  test('invalidation stream failures are logged and forwarded', () async {
    final updates = StreamController<Set<TableUpdate>>();
    final source = _UpdatesDatabase(updates.stream);
    addTearDown(source.close);
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final ready = Completer<void>();
    final failed = Completer<Object>();
    final subscription =
        watchConversationStore(
          source,
          const TableUpdateQuery.any(),
          () async => 7,
          coalesce: true,
        ).listen(
          (_) => ready.complete(),
          onError: (Object error) => failed.complete(error),
        );
    addTearDown(subscription.cancel);
    await ready.future;
    updates.addError(StateError('PRIVATE invalidation detail'));
    expect(await failed.future, isA<StateError>());
    expect(
      logs.join('\n'),
      contains('event=chat.conversation_list_load.failed'),
    );
    expect(logs.join('\n'), contains('phase=invalidation'));
    expect(
      logs.join('\n'),
      contains('errorCode=conversation_list_load_failed'),
    );
    expect(logs.join('\n'), contains('errorType=StateError'));
    expect(logs.join('\n'), isNot(contains('PRIVATE')));
    await subscription.cancel();
    await updates.close();
  });

  test(
    'closing invalidations closes the snapshot stream after its read',
    () async {
      final updates = StreamController<Set<TableUpdate>>();
      final source = _UpdatesDatabase(updates.stream);
      addTearDown(source.close);
      final entered = Completer<void>();
      final release = Completer<int>();
      final ended = Completer<void>();
      final values = <int>[];
      final subscription = watchConversationStore(
        source,
        const TableUpdateQuery.any(),
        () {
          entered.complete();
          return release.future;
        },
        coalesce: true,
      ).listen(values.add, onDone: ended.complete);
      addTearDown(subscription.cancel);
      await entered.future;
      await updates.close();
      expect(ended.isCompleted, isFalse);
      release.complete(7);
      await ended.future.timeout(const Duration(seconds: 1));
      expect(values, [7]);
    },
  );
}

final class _UpdatesDatabase extends AppDatabase {
  _UpdatesDatabase(this.updates) : super.forTesting(NativeDatabase.memory());
  final Stream<Set<TableUpdate>> updates;

  @override
  Stream<Set<TableUpdate>> tableUpdates([
    TableUpdateQuery query = const TableUpdateQuery.any(),
  ]) => updates;
}
