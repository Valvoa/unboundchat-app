// SPDX-License-Identifier: MIT
import 'dart:async';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/database/database.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';

/// Keeps post-commit retirement off the deletion receipt while retaining actual
/// work until native database close. Durable ledgers own retries after failure.
class ConversationFileCleanup {
  factory ConversationFileCleanup(AppDatabase db) =>
      db.connectionResource(() => ConversationFileCleanup._(db));

  ConversationFileCleanup._(AppDatabase db) {
    db.addBeforeCloseHook(() async {
      _closing = true;
      await settled;
    });
  }

  Future<void> _settled = Future.value();
  int _pending = 0;

  // An idle connection must not retain a completed future from a retired zone.
  Future<void> get settled => _pending == 0 ? Future.value() : _settled;
  bool _closing = false;

  void schedule({
    required Future<void> Function() attachments,
    required Future<void> Function() workspace,
  }) {
    if (_closing) return;
    final previous = settled;
    final done = Completer<void>();
    _settled = done.future;
    _pending++;
    runDetachedAction(
      event: LogEvents.syncLocalOrphanCleanupDegraded,
      within: InteractionBudgets.longOperation,
      fields: {'entityType': LogValue.token('conversation_cleanup')},
      action: () async {
        try {
          await previous;
          await _attempt('attachment_cleanup', attachments);
          await _attempt('workspace_cleanup', workspace);
        } finally {
          // A deadline reports UNKNOWN; it never releases the actual owner.
          _pending--;
          done.complete();
        }
      },
    );
  }

  Future<void> _attempt(
    String entityType,
    Future<void> Function() action,
  ) async {
    try {
      await action();
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupDegraded,
        fields: {
          'entityType': LogValue.token(entityType),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
    }
  }
}
