// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart';

import '../../../core/database/cascade_delete.dart';
import '../../../core/database/database.dart';
import '../sync_identity_guard.dart';
import '../../logging/app_logger.dart';
import '../../logging/log_events.dart';
import '../../logging/log_fields.dart';
import '../sync_log.dart';
import 'pull_pipeline_context.dart';

/// Orphan repair is kept separate from local row apply.
final class OrphanCleanup {
  OrphanCleanup(this._context);

  final PullContext _context;
  AppDatabase get _db => _context.db;

  Future<void> cleanupOrphans() async {
    try {
      // Find messages whose conversation is deleted
      final orphanedMessages = await _db.customSelect('''
        SELECT m.id, m.sync_id, c.sync_id as conv_sync_id
        FROM messages m
        LEFT JOIN conversations c ON m.conversation_id = c.id
        WHERE c.is_deleted = 1 AND m.is_deleted = 0
        ''').get();

      if (orphanedMessages.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'entityType': LogValue.token('message'),
            'phase': LogValue.token('detected'),
            'count': LogValue.count(orphanedMessages.length),
            'reason': LogValue.token('parent_deleted'),
          },
        );

        for (final row in orphanedMessages) {
          final msgId = row.read<int>('id');

          // Queue hints and FK-safe cleanup must commit together. The shared
          // cascade retains agent runs by detaching their message reference.
          await _db.transaction(() async {
            _context.requireOwner();
            final attachments = await (_db.select(
              _db.attachments,
            )..where((t) => t.messageId.equals(msgId))).get();
            await (_db.delete(_db.syncQueue)..where(
                  (t) =>
                      (t.entityType.equals('message') &
                          t.entityId.equals(msgId)) |
                      (t.entityType.equals('attachment') &
                          t.entityId.isIn(attachments.map((a) => a.id))),
                ))
                .go();
            _context.requireOwner();
            await _db.deleteMessageCascade(msgId);
          });
        }

        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'entityType': LogValue.token('message'),
            'phase': LogValue.token('cleaned'),
            'count': LogValue.count(orphanedMessages.length),
          },
        );
      }

      // Find attachments whose message is deleted or doesn't exist
      final orphanedAttachments = await _db.customSelect('''
        SELECT a.id, a.sync_id
        FROM attachments a
        LEFT JOIN messages m ON a.message_id = m.id
        WHERE m.id IS NULL OR m.is_deleted = 1
        ''').get();

      if (orphanedAttachments.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'entityType': LogValue.token('attachment'),
            'phase': LogValue.token('detected'),
            'count': LogValue.count(orphanedAttachments.length),
            'reason': LogValue.token('parent_missing'),
          },
        );

        for (final row in orphanedAttachments) {
          final attId = row.read<int>('id');
          _context.requireOwner();
          await _db.transaction(() async {
            await (_db.delete(_db.syncQueue)..where(
                  (t) =>
                      t.entityType.equals('attachment') &
                      t.entityId.equals(attId),
                ))
                .go();
            await (_db.delete(
              _db.attachments,
            )..where((t) => t.id.equals(attId))).go();
          });
        }

        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'entityType': LogValue.token('attachment'),
            'phase': LogValue.token('cleaned'),
            'count': LogValue.count(orphanedAttachments.length),
          },
        );
      }

      // Find tool data whose conversation is deleted
      final orphanedToolData = await _db.customSelect('''
        SELECT td.id
        FROM tool_data td
        LEFT JOIN conversations c ON td.conversation_id = c.id
        WHERE c.is_deleted = 1 AND td.is_deleted = 0
        ''').get();

      if (orphanedToolData.isNotEmpty) {
        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'entityType': LogValue.token('tool_data'),
            'phase': LogValue.token('detected'),
            'count': LogValue.count(orphanedToolData.length),
            'reason': LogValue.token('parent_deleted'),
          },
        );

        for (final row in orphanedToolData) {
          final tdId = row.read<int>('id');
          _context.requireOwner();
          await _db.transaction(() async {
            await (_db.delete(_db.syncQueue)..where(
                  (t) =>
                      t.entityType.equals('tool_data') &
                      t.entityId.equals(tdId),
                ))
                .go();
            await (_db.delete(
              _db.toolData,
            )..where((t) => t.id.equals(tdId))).go();
          });
        }

        AppLogger.instance.event(
          LogEvents.syncLocalOrphanCleanupDegraded,
          fields: {
            'entityType': LogValue.token('tool_data'),
            'phase': LogValue.token('cleaned'),
            'count': LogValue.count(orphanedToolData.length),
          },
        );
      }
    } catch (e, stackTrace) {
      if (e is SyncOwnershipException) rethrow;
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupFailed,
        error: SyncLog.unwrapCause(e),
        stackTrace: stackTrace,
        localErrorDetail: true,
      );
    }
  }
}
