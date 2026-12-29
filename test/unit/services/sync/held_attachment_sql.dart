// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:drift/drift.dart';

/// Holds the acknowledgement after SQLite has executed one selected write.
final class HeldAttachmentSql extends QueryInterceptor {
  HeldAttachmentSql(
    this.statementPrefix, {
    this.holdSavepoint = false,
    this.trackOnlyTarget = false,
  });

  final String statementPrefix;
  final bool holdSavepoint;
  final bool trackOnlyTarget;
  QueryExecutor? _mutationExecutor;
  final entered = Completer<void>();
  final release = Completer<void>();
  bool armed = false;
  bool dispatchedInsideTransaction = false;
  int commits = 0;
  int rollbacks = 0;

  Future<int> _afterWrite(
    QueryExecutor executor,
    String statement,
    Future<int> write,
  ) async {
    final result = await write;
    if (armed &&
        statement.startsWith(statementPrefix) &&
        !entered.isCompleted) {
      dispatchedInsideTransaction = executor is TransactionExecutor;
      _mutationExecutor = executor;
      if (holdSavepoint) return result;
      entered.complete();
      await release.future;
    }
    return result;
  }

  @override
  Future<int> runInsert(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _afterWrite(executor, statement, executor.runInsert(statement, args));

  @override
  Future<int> runUpdate(
    QueryExecutor executor,
    String statement,
    List<Object?> args,
  ) => _afterWrite(executor, statement, executor.runUpdate(statement, args));

  @override
  Future<void> commitTransaction(TransactionExecutor inner) async {
    await inner.send();
    if (armed && (!trackOnlyTarget || identical(_mutationExecutor, inner))) {
      commits++;
    }
    if (holdSavepoint && identical(_mutationExecutor, inner)) {
      entered.complete();
      await release.future;
    }
  }

  @override
  Future<void> rollbackTransaction(TransactionExecutor inner) async {
    await inner.rollback();
    if (armed && (!trackOnlyTarget || identical(_mutationExecutor, inner))) {
      rollbacks++;
    }
  }
}
