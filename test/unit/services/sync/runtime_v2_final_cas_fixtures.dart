// SPDX-License-Identifier: MIT
part of 'runtime_v2_sync_conflict_test.dart';

/// Holds the result of the exact final identity lookup after native SQLite
/// has read it. A competing repository writer runs in a separate caller Zone.
final class _HeldRuntimeIdentityRead extends QueryInterceptor {
  _HeldRuntimeIdentityRead(this.table);
  final String table;
  final entered = Completer<void>();
  final release = Completer<void>();
  String? identity;
  bool transactional = false;

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final result = await executor.runSelect(statement, args);
    final expected = identity;
    if (expected != null &&
        statement.contains('FROM "$table"') &&
        statement.contains('"sync_id"') &&
        args.contains(expected)) {
      identity = null;
      transactional = executor is TransactionExecutor;
      entered.complete();
      await release.future;
    }
    return result;
  }
}

void _registerFinalRuntimeCasFixtures({
  required _World Function() world,
  required _Device Function() source,
}) {
  for (final item in const [
    _ProjectItem(),
    _SkillItem(),
    _SkillFileItem(),
    _TaskItem(),
  ]) {
    for (final push in [false, true]) {
      test('final identity CAS serializes $item writer push=$push', () async {
        final table = switch (item.type) {
          'project' => 'projects',
          'agent_skill' => 'agent_skills',
          'agent_skill_file' => 'agent_skill_files',
          'task' => 'tasks',
          _ => throw StateError('Unsupported fixture type'),
        };
        final gate = _HeldRuntimeIdentityRead(table);
        final remote = source();
        final receiver = world().device(interceptor: gate);
        await item.create(remote);
        await remote.sync.pushPending();
        await receiver.sync.pull();
        if (push) {
          await item.edit(receiver, 'Older queued edit');
          await item.stamp(receiver, _at(8));
        }
        await item.edit(remote, 'Newer remote edit');
        await item.stamp(remote, _at(10));
        await remote.sync.pushPending();
        gate.identity = await item.syncId(receiver);
        final applying = push
            ? receiver.sync.pushPending()
            : receiver.sync.pull();
        Future<void>? writing;
        var writerDone = false;
        try {
          await gate.entered.future.timeout(const Duration(seconds: 5));
          writing = () async {
            await item.edit(receiver, 'Concurrent local edit');
            await item.stamp(receiver, _at(12));
            writerDone = true;
          }();
          await Future<void>.delayed(Duration.zero);
          expect(gate.transactional, isTrue);
          expect(
            writerDone,
            isFalse,
            reason:
                'The admitted writer must wait for the owning publication transaction',
          );
        } finally {
          if (!gate.release.isCompleted) gate.release.complete();
          await applying;
          await writing;
        }
        expect(await item.read(receiver), 'Concurrent local edit');
        expect(await item.pending(receiver), greaterThan(0));
        await world().settle();
        expect(await item.read(remote), 'Concurrent local edit');
        expect(await item.read(receiver), 'Concurrent local edit');
        expect(await item.pending(receiver), 0);
      });
    }
  }
}
