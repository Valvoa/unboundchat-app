// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/native.dart';
import 'package:drift/drift.dart'
    show QueryInterceptor, QueryExecutor, ApplyInterceptor;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/cascade_delete.dart';
import 'package:unboundchat/services/agent/trace/agent_trace.dart';
import 'package:unboundchat/services/agent/trace/drift_agent_trace_reader.dart';
import 'package:unboundchat/services/agent/trace/drift_agent_trace_store.dart';

import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../../helpers/test_database.dart';

final class _ThrowingDetail {
  @override
  String toString() => throw const FormatException('private fixture content');
}

final class _PausingTraceDatabase extends AppDatabase {
  _PausingTraceDatabase() : super.forTesting(NativeDatabase.memory());

  bool pauseNext = false;
  int _depth = 0;
  final paused = Completer<void>();
  final release = Completer<void>();

  @override
  Future<T> transaction<T>(
    Future<T> Function() action, {
    bool requireNew = false,
  }) async {
    final outer = _depth++ == 0;
    try {
      return await super.transaction(() async {
        final result = await action();
        if (outer && pauseNext) {
          pauseNext = false;
          paused.complete();
          await release.future;
        }
        return result;
      }, requireNew: requireNew);
    } finally {
      _depth--;
    }
  }
}

final class _TraceReads extends QueryInterceptor {
  bool enabled = false;
  final columns = <Set<String>>[];

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (enabled && statement.contains('agent_trace_records')) {
      columns.addAll(rows.map((row) => row.keys.toSet()));
    }
    return rows;
  }
}

void main() {
  test(
    'persistent failures back off, suspend, and recover cumulative losses',
    () async {
      final db = _PausingTraceDatabase();
      addTearDown(() async {
        if (!db.release.isCompleted) db.release.complete();
        await db.close();
      });
      final writer = DriftAgentTraceStore(db);
      await writer.flush();
      await db.customStatement(
        'CREATE TRIGGER fail_trace BEFORE INSERT ON agent_trace_records BEGIN '
        "SELECT RAISE(FAIL, 'fixture write failure'); END",
      );
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final delays = <Duration>[];
      final callbacks = <void Function()>[];
      final timers = <Timer>[];
      addTearDown(() {
        for (final timer in timers) {
          timer.cancel();
        }
      });
      await runZoned(
        () async {
          final run = writer.open(runId: 'persistent');
          run.record(AgentTraceKind.toolCall);
          await writer.close('persistent');
          callbacks.removeAt(0);
          for (var i = 0; i < 4; i++) {
            expect(callbacks, isNotEmpty);
            callbacks.removeLast()();
            await pumpEventQueue(times: 100);
          }
          expect(delays, [
            const Duration(milliseconds: 500),
            const Duration(seconds: 1),
            const Duration(seconds: 2),
            const Duration(seconds: 4),
            const Duration(seconds: 8),
          ]);
          expect(timers.where((timer) => timer.isActive), isEmpty);
          expect(
            logs.where((line) => line.contains('stage=retry_suspended')),
            hasLength(1),
          );
          expect(writer.failedRecordCount, 1);
          writer.open(runId: 'persistent').record(AgentTraceKind.runEnded);
          expect(timers.where((timer) => timer.isActive), isEmpty);
          await writer.close('persistent');
          expect(writer.failedRecordCount, 2);
          await db.customStatement('DROP TRIGGER fail_trace');
          final resumed = writer.open(runId: 'persistent');
          db.pauseNext = true;
          final recovering = writer.flush();
          await db.paused.future;
          resumed.record(AgentTraceKind.runEnded);
          db.release.complete();
          await recovering;
          expect(timers.where((timer) => timer.isActive), hasLength(1));
          expect(delays.last, const Duration(milliseconds: 500));
          await writer.close('persistent');
          final records = await DriftAgentTraceReader(db).forRun('persistent');
          expect(
            records
                .singleWhere((r) => r.kind == AgentTraceKind.gap)
                .data['droppedCount'],
            2,
          );
          expect(
            records.where((r) => r.kind == AgentTraceKind.runEnded),
            hasLength(1),
          );
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            if (duration == Duration.zero) {
              return parent.createTimer(zone, duration, callback);
            }
            delays.add(duration);
            final timer = parent.createTimer(
              zone,
              const Duration(days: 1),
              () {},
            );
            callbacks.add(() {
              timer.cancel();
              callback();
            });
            timers.add(timer);
            return timer;
          },
        ),
      );
    },
  );

  test('capped run replacement preserves unrelated closed history', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final writer = DriftAgentTraceStore(
      db,
      maxRunBytes: 4096,
      maxTotalBytes: 5500,
    );
    writer
        .open(runId: 'older')
        .record(AgentTraceKind.toolResult, data: {'result': 'x' * 1200});
    await writer.close('older');
    final run = writer.open(runId: 'active');
    for (var i = 0; i < 9; i++) {
      run.record(AgentTraceKind.runEnded, data: {'result': 'x' * 200});
    }
    await writer.flush();
    expect(await DriftAgentTraceReader(db).forRun('older'), hasLength(1));
    for (var i = 0; i < 6; i++) {
      run.record(AgentTraceKind.runEnded, data: {'result': 'x' * 200});
      await writer.flush();
      expect(await DriftAgentTraceReader(db).forRun('older'), hasLength(1));
    }
    final rows = await db.select(db.agentTraceRecords).get();
    expect(rows.fold(0, (n, row) => n + row.bytes), lessThanOrEqualTo(5500));
    expect(
      rows
          .where((row) => row.runId == 'active')
          .fold(0, (n, row) => n + row.bytes),
      lessThanOrEqualTo(4096),
    );
  });

  test(
    'active flush eviction reads metadata without historical JSON',
    () async {
      final reads = _TraceReads();
      final db = AppDatabase.forTesting(
        NativeDatabase.memory().interceptWith(reads),
      );
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db, maxRunBytes: 8192);
      final run = writer.open(runId: 'metadata');
      run.record(AgentTraceKind.toolResult, data: {'result': 'x' * 5000});
      await writer.flush();
      reads.enabled = true;
      run.record(AgentTraceKind.runEnded);
      await writer.flush();
      expect(reads.columns, isNotEmpty);
      expect(
        reads.columns.expand((columns) => columns),
        isNot(contains('json')),
      );
    },
  );

  test(
    'maintenance failure reports SQL cause and stage without SQL text',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement('DROP TABLE agent_trace_records');
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await DriftAgentTraceStore(db).flush();
      final failure = logs.singleWhere(
        (line) => line.contains('agent.runtime_session_write.failed'),
      );
      expect(failure, contains('reason=sqlite_error'));
      expect(failure, contains('errorCode=agent_trace_sql_failed'));
      expect(failure, contains('sqliteResultCode=1'));
      expect(failure, contains('stage=age_prune'));
      expect(failure, isNot(contains('no such table')));
    },
  );

  test(
    'a provider flush after native close does not restart maintenance',
    () async {
      final db = createTestDatabase();
      final writer = DriftAgentTraceStore(db);
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      await db.customSelect('SELECT 1').get();
      await db.close();
      await writer.flush();
      expect(
        logs.where(
          (line) => line.contains('agent.runtime_session_write.failed'),
        ),
        isEmpty,
      );
    },
  );

  test('records survive a database close and reopen', () async {
    final root = await Directory('build').createTemp('trace-reopen-');
    addTearDown(() => root.delete(recursive: true));
    final file = File('${root.path}/trace.sqlite');
    final db = AppDatabase.forTesting(NativeDatabase(file));
    final AgentTraceWriter writer = DriftAgentTraceStore(db);
    writer
        .open(runId: 'run', sessionId: 'session')
        .record(
          AgentTraceKind.toolResult,
          name: 'read_file',
          callId: 'call',
          data: {'result': 'a small result'},
        );
    // Native close must settle the trace even without an explicit flush.
    await db.close();
    final reopened = AppDatabase.forTesting(NativeDatabase(file));
    addTearDown(reopened.close);
    final records = await DriftAgentTraceReader(reopened).forRun('run');
    expect(records, hasLength(1));
    expect(records.single.seq, 1);
    expect(records.single.sessionId, 'session');
    expect(records.single.name, 'read_file');
    expect(records.single.callId, 'call');
    expect(records.single.data['result'], 'a small result');
    expect(records.single.at.isUtc, isTrue);
    final resumedWriter = DriftAgentTraceStore(reopened);
    resumedWriter.open(runId: 'run').record(AgentTraceKind.runEnded);
    await resumedWriter.close('run');
    expect(
      (await DriftAgentTraceReader(
        reopened,
      ).forRun('run')).map((record) => record.seq),
      [1, 2],
    );
  });

  test(
    'concurrent callers share one writer and strictly increasing seq',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db);
      expect(identical(writer, DriftAgentTraceStore(db)), isTrue);
      final run = writer.open(runId: 'parallel');
      expect(identical(run, writer.lookup('parallel')), isTrue);
      await Future.wait(
        List.generate(
          120,
          (i) => Future.microtask(() {
            run.record(AgentTraceKind.modelRequest, data: {'attempt': i});
          }),
        ),
      );
      await writer.close('parallel');
      final records = await DriftAgentTraceReader(db).forRun('parallel');
      expect(records, hasLength(120));
      expect(records.map((r) => r.seq), List.generate(120, (i) => i + 1));
      expect(
        records.map((r) => r.elapsedMs).toList(),
        orderedEquals(records.map((r) => r.elapsedMs).toList()..sort()),
      );
      expect(writer.lookup('parallel').enabled, isFalse);
      run.record(AgentTraceKind.toolCall);
      await writer.flush();
      expect(
        await DriftAgentTraceReader(db).forRun('parallel'),
        hasLength(120),
      );
    },
  );

  test(
    'a reopened run continues its sequence without overwriting history',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db);
      writer.open(runId: 'same').record(AgentTraceKind.runStarted);
      final closing = writer.close('same');
      writer.open(runId: 'same').record(AgentTraceKind.runEnded);
      await closing;
      await writer.close('same');
      final records = await DriftAgentTraceReader(db).forRun('same');
      expect(records.map((r) => r.seq), [1, 2]);
      expect(records.map((r) => r.kind), [
        AgentTraceKind.runStarted,
        AgentTraceKind.runEnded,
      ]);
    },
  );

  test(
    'reader groups child runs by start then seq and keeps them separate',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      var now = DateTime.utc(2026, 10, 19);
      final writer = DriftAgentTraceStore(db, clock: () => now);
      final parent = writer.open(runId: 'parent', conversationId: '1');
      parent.record(AgentTraceKind.runStarted);
      now = now.add(const Duration(milliseconds: 1));
      final child = writer.open(runId: 'child', parentRunId: 'parent');
      child.record(AgentTraceKind.runStarted);
      parent.record(AgentTraceKind.childRun);
      await writer.close('parent');
      await writer.close('child');
      await db.customStatement(
        "UPDATE agent_trace_records SET conversation_id = NULL WHERE run_id = 'child'",
      );
      final reader = DriftAgentTraceReader(db);
      final records = await reader.forConversation('1');
      expect(records.map((r) => r.runId), ['parent', 'parent', 'child']);
      expect((await reader.forRun('child')).single.parentRunId, 'parent');
      expect(await db.select(db.syncQueue).get(), isEmpty);
      expect(
        db.agentTraceRecords.$columns.map((c) => c.name),
        isNot(contains('pending_sync')),
      );
    },
  );

  test(
    'run cap drops detail, keeps errors and terminal events, and counts a gap',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db, maxRunBytes: 8192);
      final run = writer.open(runId: 'capped');
      run.record(AgentTraceKind.runStarted);
      for (var i = 0; i < 20; i++) {
        run.record(
          AgentTraceKind.toolResult,
          data: {'result': 'large text ' * 1000},
        );
      }
      run.record(
        AgentTraceKind.toolResult,
        status: AgentTraceStatus.error,
        errorMessage: 'a real failure',
        data: {'result': 'large text ' * 1000},
      );
      run.record(AgentTraceKind.budget);
      run.record(AgentTraceKind.delivery);
      run.record(AgentTraceKind.runEnded);
      await writer.close('capped');
      final records = await DriftAgentTraceReader(db).forRun('capped');
      expect(
        records.where((r) => r.status == AgentTraceStatus.error),
        hasLength(1),
      );
      expect(
        records.map((r) => r.kind),
        containsAll([
          AgentTraceKind.budget,
          AgentTraceKind.delivery,
          AgentTraceKind.runEnded,
        ]),
      );
      final gaps = records.where((r) => r.kind == AgentTraceKind.gap);
      expect(gaps, hasLength(1));
      expect(gaps.single.data['droppedCount'], 20);
      final rows = await db.select(db.agentTraceRecords).get();
      expect(rows.fold(0, (n, row) => n + row.bytes), lessThanOrEqualTo(8192));
    },
  );

  test('size retention evicts oldest closed runs and pins open runs', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    var now = DateTime.utc(2026, 10, 19);
    final writer = DriftAgentTraceStore(
      db,
      maxRunBytes: 8192,
      maxTotalBytes: 7000,
      clock: () => now,
    );
    writer
        .open(runId: 'pinned')
        .record(
          AgentTraceKind.toolResult,
          data: {'result': 'some text ' * 150},
        );
    await writer.flush();
    now = now.add(const Duration(seconds: 1));
    writer
        .open(runId: 'oldest')
        .record(
          AgentTraceKind.toolResult,
          data: {'result': 'some text ' * 300},
        );
    await writer.close('oldest');
    now = now.add(const Duration(seconds: 1));
    writer
        .open(runId: 'newest')
        .record(
          AgentTraceKind.toolResult,
          data: {'result': 'some text ' * 300},
        );
    await writer.close('newest');
    final reader = DriftAgentTraceReader(db);
    expect(await reader.forRun('oldest'), isEmpty);
    expect(await reader.forRun('pinned'), hasLength(1));
    expect(await reader.forRun('newest'), hasLength(1));
  });

  test(
    'age retention runs at startup and daily, never pruning open runs',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      var now = DateTime.utc(2026, 10, 1);
      final writer = DriftAgentTraceStore(db, clock: () => now);
      writer.open(runId: 'old').record(AgentTraceKind.runStarted);
      writer.open(runId: 'pinned').record(AgentTraceKind.runStarted);
      await writer.close('old');
      now = now.add(const Duration(days: 15));
      await writer.flush();
      final reader = DriftAgentTraceReader(db);
      expect(await reader.forRun('old'), isEmpty);
      expect(await reader.forRun('pinned'), hasLength(1));
      // A second call on the same day must not repeat the age sweep.
      now = DateTime.utc(2026, 10, 1);
      writer.open(runId: 'backdated').record(AgentTraceKind.runStarted);
      await writer.close('backdated');
      now = DateTime.utc(2026, 10, 16, 1);
      await writer.flush();
      expect(await reader.forRun('backdated'), hasLength(1));
      now = DateTime.utc(2026, 10, 17, 1);
      await writer.flush();
      expect(await reader.forRun('backdated'), isEmpty);
    },
  );

  test(
    'chat deletion clears stored and queued child traces without resurrection',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      final writer = DriftAgentTraceStore(db);
      final parent = writer.open(runId: 'parent', conversationId: '1');
      parent.record(AgentTraceKind.runStarted);
      await writer.flush();
      final child = writer.open(runId: 'child', parentRunId: 'parent');
      child.record(AgentTraceKind.runStarted);
      await db.deleteConversationChildrenCascade(1);
      parent.record(AgentTraceKind.runEnded);
      child.record(AgentTraceKind.runEnded);
      await writer.flush();
      final reader = DriftAgentTraceReader(db);
      expect(await reader.forConversation('1'), isEmpty);
      expect(await reader.forRun('child'), isEmpty);
      expect(parent.enabled, isFalse);
      expect(child.enabled, isFalse);
    },
  );

  test(
    'local wipe forgets all stored and queued traces, including chatless runs',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db);
      final run = writer.open(runId: 'orphan');
      run.record(AgentTraceKind.runStarted);
      await writer.flush();
      run.record(AgentTraceKind.toolCall);
      await db.deleteAllConversationDataCascade();
      run.record(AgentTraceKind.runEnded);
      await writer.flush();
      expect(await DriftAgentTraceReader(db).forRun('orphan'), isEmpty);
      expect(run.enabled, isFalse);
    },
  );

  test(
    'failed SQL never escapes record and the next flush stores a gap',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db);
      await writer.flush();
      await db.customStatement(
        'CREATE TRIGGER fail_trace BEFORE INSERT ON agent_trace_records BEGIN '
        "SELECT RAISE(FAIL, 'fixture write failure'); END",
      );
      final run = writer.open(runId: 'failure');
      expect(() => run.record(AgentTraceKind.toolCall), returnsNormally);
      await writer.flush();
      expect(writer.failedRecordCount, 1);
      await db.customStatement('DROP TRIGGER fail_trace');
      run.record(AgentTraceKind.runEnded);
      await writer.close('failure');
      final records = await DriftAgentTraceReader(db).forRun('failure');
      expect(records.map((r) => r.kind), contains(AgentTraceKind.runEnded));
      expect(
        records
            .singleWhere((r) => r.kind == AgentTraceKind.gap)
            .data['droppedCount'],
        1,
      );
    },
  );

  test(
    'clearing a partition drops chatless buffers before the switch closes it',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db);
      final run = writer.open(runId: 'partition');
      run.record(AgentTraceKind.runStarted);
      await writer.flush();
      run.record(AgentTraceKind.toolCall);
      await db.clearPrivateAgentTraces();
      await writer.flush();
      expect(await DriftAgentTraceReader(db).forRun('partition'), isEmpty);
      expect(run.enabled, isFalse);
      final other = createTestDatabase();
      addTearDown(other.close);
      expect(identical(DriftAgentTraceStore(other), writer), isFalse);
      expect(await DriftAgentTraceReader(other).forRun('partition'), isEmpty);
    },
  );

  test(
    'startup age sweep removes old traces left by a previous process',
    () async {
      final root = await Directory('build').createTemp('trace-retention-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/trace.sqlite');
      final old = AppDatabase.forTesting(NativeDatabase(file));
      DriftAgentTraceStore(
        old,
        clock: () => DateTime.utc(2026, 10, 1),
      ).open(runId: 'old').record(AgentTraceKind.runStarted);
      await old.close();
      final reopened = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(reopened.close);
      final writer = DriftAgentTraceStore(
        reopened,
        clock: () => DateTime.utc(2026, 10, 19),
      );
      await writer.flush();
      expect(await DriftAgentTraceReader(reopened).forRun('old'), isEmpty);
    },
  );

  test(
    'deleting a chat also invalidates queued children of a persisted parent',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      // Model a parent left by an earlier process, before this writer existed.
      await db.customStatement(
        'INSERT INTO agent_trace_records '
        '(run_id,seq,at,elapsed_ms,kind,conversation_id,bytes,json) '
        "VALUES ('persisted-parent',1,1,0,'runStarted','1',2,'{}')",
      );
      final writer = DriftAgentTraceStore(
        db,
        clock: () => DateTime.fromMillisecondsSinceEpoch(1000, isUtc: true),
      );
      final child = writer.open(
        runId: 'queued-child',
        parentRunId: 'persisted-parent',
      );
      child.record(AgentTraceKind.toolCall);
      await db.deleteConversationChildrenCascade(1);
      await writer.flush();
      expect(await DriftAgentTraceReader(db).forRun('queued-child'), isEmpty);
      expect(child.enabled, isFalse);
    },
  );

  test(
    'a throwing detail conversion never escapes synchronous record',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      final writer = DriftAgentTraceStore(db);
      final run = writer.open(runId: 'bad-detail');
      expect(
        () => run.record(
          AgentTraceKind.toolResult,
          data: {'result': _ThrowingDetail()},
        ),
        returnsNormally,
      );
      await writer.flush();
      expect(writer.failedRecordCount, 1);
      final records = await DriftAgentTraceReader(db).forRun('bad-detail');
      expect(records.single.kind, AgentTraceKind.gap);
      expect(records.single.data['droppedCount'], 1);
    },
  );

  test(
    'conversation ordering uses run start even when later wall time goes back',
    () async {
      final db = createTestDatabase();
      addTearDown(db.close);
      await db.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      var now = DateTime.utc(2026, 10, 19, 12);
      final writer = DriftAgentTraceStore(db, clock: () => now);
      writer
          .open(runId: 'first', conversationId: '1')
          .record(AgentTraceKind.runStarted);
      now = now.add(const Duration(seconds: 1));
      final second = writer.open(runId: 'second', conversationId: '1');
      second.record(AgentTraceKind.runStarted);
      now = now.subtract(const Duration(hours: 1));
      second.record(AgentTraceKind.runEnded);
      await writer.flush();
      final records = await DriftAgentTraceReader(db).forConversation('1');
      expect(records.map((r) => r.runId), ['first', 'second', 'second']);
    },
  );

  test('large terminal detail keeps the stop reason and small facts', () async {
    final db = createTestDatabase();
    addTearDown(db.close);
    final writer = DriftAgentTraceStore(db, maxRunBytes: 8192);
    writer
        .open(runId: 'terminal')
        .record(
          AgentTraceKind.runEnded,
          data: {
            'largeResult': 'some text ' * 1000,
            'largeOther': 'more text ' * 1000,
            'stopReason': 'budget_exhausted',
            'steps': 7,
          },
        );
    await writer.close('terminal');
    final record = (await DriftAgentTraceReader(db).forRun(
      'terminal',
    )).singleWhere((record) => record.kind == AgentTraceKind.runEnded);
    expect(record.data['stopReason'], 'budget_exhausted');
    expect(record.data['steps'], 7);
    expect(record.data['largeResult'], contains('original length 10000 chars'));
  });

  test(
    'a child inherits its persisted chat before quota prunes the parent',
    () async {
      final root = await Directory('build').createTemp('trace-child-reopen-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/trace.sqlite');
      final old = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(old.close);
      await old.customStatement(
        "INSERT INTO conversations (title) VALUES ('chat')",
      );
      final before = DriftAgentTraceStore(
        old,
        maxRunBytes: 8192,
        maxTotalBytes: 8192,
      );
      before
          .open(runId: 'parent', conversationId: '1')
          .record(
            AgentTraceKind.toolResult,
            data: {'result': 'parent text ' * 500},
          );
      await before.close('parent');
      await old.close();

      final reopened = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(reopened.close);
      final writer = DriftAgentTraceStore(
        reopened,
        maxRunBytes: 8192,
        maxTotalBytes: 8192,
      );
      writer
          .open(runId: 'child', parentRunId: 'parent')
          .record(
            AgentTraceKind.toolResult,
            data: {'result': 'child text ' * 350},
          );
      await writer.flush();
      final reader = DriftAgentTraceReader(reopened);
      expect(await reader.forRun('parent'), isEmpty);
      final child = (await reader.forRun('child')).single;
      expect(child.conversationId, '1');
      expect(child.parentRunId, 'parent');
      expect(
        (await reader.forConversation('1')).map((record) => record.runId),
        ['child'],
      );
    },
  );

  test(
    'drops arriving during a flush remain pending for the next gap update',
    () async {
      final db = _PausingTraceDatabase();
      addTearDown(() async {
        if (!db.release.isCompleted) db.release.complete();
        await db.close();
      });
      final writer = DriftAgentTraceStore(db, maxRunBytes: 8192);
      final run = writer.open(runId: 'during-flush');
      run.record(AgentTraceKind.runStarted);
      await writer.flush();
      void dropPair() {
        run.record(
          AgentTraceKind.toolResult,
          data: {'result': 'some text ' * 1000},
        );
        run.record(
          AgentTraceKind.toolResult,
          data: {'result': _ThrowingDetail()},
        );
      }

      dropPair();
      db.pauseNext = true;
      final flushing = writer.flush();
      await db.paused.future;
      dropPair();
      db.release.complete();
      await flushing;
      await writer.flush();
      final gaps = (await DriftAgentTraceReader(db).forRun(
        'during-flush',
      )).where((record) => record.kind == AgentTraceKind.gap);
      expect(gaps, hasLength(2));
      for (final gap in gaps) {
        expect(
          gap.data['droppedCount'],
          2,
          reason: gap.data['reason'].toString(),
        );
      }
      expect(writer.failedRecordCount, 2);
    },
  );

  test(
    'rolled-back cap eviction is not counted as a lost stored record',
    () async {
      final root = await Directory('build').createTemp('trace-cap-rollback-');
      addTearDown(() => root.delete(recursive: true));
      final file = File('${root.path}/trace.sqlite');
      final old = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(old.close);
      final before = DriftAgentTraceStore(old, maxRunBytes: 16384);
      before
          .open(runId: 'rollback')
          .record(AgentTraceKind.toolResult, data: {'result': 'p ' * 3900});
      await old.close();

      final db = AppDatabase.forTesting(NativeDatabase(file));
      addTearDown(db.close);
      await db.customStatement(
        'CREATE TRIGGER reject_gap BEFORE INSERT ON agent_trace_records '
        "WHEN NEW.kind = 'gap' BEGIN SELECT RAISE(FAIL, 'fixture gap failure'); END",
      );
      final writer = DriftAgentTraceStore(db, maxRunBytes: 8192);
      writer.open(runId: 'rollback').record(AgentTraceKind.runEnded);
      await writer.flush();
      expect(writer.failedRecordCount, 1);
      await db.customStatement('DROP TRIGGER reject_gap');
      await writer.flush();
      final records = await DriftAgentTraceReader(db).forRun('rollback');
      final cap = records.singleWhere(
        (r) => r.kind == AgentTraceKind.gap && r.data['reason'] == 'size_cap',
      );
      expect(cap.data['droppedCount'], 1);
    },
  );
}
