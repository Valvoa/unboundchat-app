// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';
import 'package:drift/native.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/features/agent/data/providers/agent_run_workspace_revisions_provider.dart';
import 'package:unboundchat/features/agent/data/repositories/agent_run_repository.dart';

class _HeldRead extends QueryInterceptor {
  final entered = Completer<void>();
  final release = Completer<void>();
  final returned = Completer<void>();

  @override
  Future<List<Map<String, Object?>>> runSelect(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) async {
    final rows = await executor.runSelect(statement, args);
    if (statement.contains('revision_total')) {
      entered.complete();
      await release.future;
      returned.complete();
    }
    return rows;
  }
}

void main() {
  test(
    'disposing while a revision query emits does not send a zone error',
    () async {
      final errors = <Object>[];
      await runZonedGuarded(() async {
        final read = _HeldRead();
        final db = AppDatabase.forTesting(
          NativeDatabase.memory().interceptWith(read),
        );
        final run = await AgentRunRepository(
          db,
        ).createRun(query: 'fixture', title: 'fixture');
        final container = ProviderContainer(
          overrides: [databaseProvider.overrideWithValue(db)],
        );
        container.listen(
          agentRunWorkspaceRevisionsProvider((run.id, run.syncId!, 0)),
          (_, _) {},
        );
        await read.entered.future;
        container.dispose();
        read.release.complete();
        await read.returned.future;
        for (var i = 0; i < 5; i++) {
          await Future<void>.delayed(Duration.zero);
        }
        await db.close();
      }, (error, stack) => errors.add(error));
      expect(errors, isEmpty);
    },
  );
}
