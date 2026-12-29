// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:math' as math;

import 'package:drift/drift.dart';
import 'package:path/path.dart' as p;

import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../errors/exceptions.dart';
import '../utils/app_directories.dart';
import 'database.dart';

/// Captures debt while the deleting transaction still owns every locator.
/// Only the installed account's attachment root grants native delete authority.
extension LocalFileCleanup on AppDatabase {
  Future<void> retireMessageAttachments(List<int> messageIds) =>
      transaction(() async {
        for (var start = 0; start < messageIds.length; start += 500) {
          await _retireAttachmentChunk(
            this,
            messageIds.sublist(start, math.min(start + 500, messageIds.length)),
          );
        }
      });
}

Future<void> _retireAttachmentChunk(
  AppDatabase db,
  List<int> messageIds,
) async {
  final rows = await (db.select(
    db.attachments,
  )..where((row) => row.messageId.isIn(messageIds))).get();
  final candidates = <String>{
    for (final row in rows) ...[
      row.filePath,
      if (row.thumbnailPath != null) row.thumbnailPath!,
    ],
  };
  // Remote placeholders and external source paths confer no ownership.
  candidates.removeWhere(
    (path) =>
        !p.isAbsolute(path) ||
        !p.split(path).any((segment) => _sameSegment(segment, 'attachments')),
  );
  if (candidates.isNotEmpty) {
    final app = await AppDirectories.getAppDataDirectory();
    final root = _attachmentRoot(db, app);
    for (final path in candidates) {
      final normalized = p.normalize(p.absolute(path));
      if (!_ownedAttachment(db, root, normalized)) continue;
      await db
          .into(db.localFileCleanupIntents)
          .insertOnConflictUpdate(
            LocalFileCleanupIntentsCompanion.insert(
              ownerNamespace: db.localDataIdentity.namespace ?? 'guest',
              rootKind: 'attachments',
              relativePath: p.relative(normalized, from: root),
              nextAttemptAt: Value(DateTime.now()),
            ),
          );
    }
  }
  await (db.delete(
    db.attachments,
  )..where((row) => row.messageId.isIn(messageIds))).go();
}

String _attachmentRoot(AppDatabase db, Directory app) => p.normalize(
  p.joinAll([
    app.absolute.path,
    'attachments',
    if (db.localDataIdentity.isAuthenticated) ...[
      'accounts',
      db.localDataIdentity.namespace!,
    ],
  ]),
);

bool _ownedAttachment(AppDatabase db, String root, String target) =>
    p.isWithin(root, target) &&
    !(db.localDataIdentity.isGuest &&
        _sameSegment(
          p.split(p.relative(target, from: root)).first,
          'accounts',
        ));

bool _sameSegment(String a, String b) =>
    Platform.isWindows ? a.toLowerCase() == b.toLowerCase() : a == b;

/// One bounded page per startup/sync/deletion; failed and retained paths stay
/// durable with capped backoff. Native work is joined, never abandoned on timeout.
/// The transaction rechecks all aliases before unlinking and excludes a SQL
/// writer reviving the path until the intent is consumed.
Future<void> reclaimLocalFileCleanupIntents(
  AppDatabase db, {
  void Function()? requireCurrent,
  DateTime Function()? now,
}) async {
  final current = requireCurrent ?? () {};
  final clock = now ?? DateTime.now;
  current();
  if (db.isInsideTransaction) {
    // A nested repository call has only released a savepoint. Its parent can
    // still roll back; startup/sync will retry committed debt outside that zone.
    AppLogger.instance.event(
      LogEvents.syncPullObserved,
      fields: {
        'entityType': LogValue.token('attachment_cleanup'),
        'reason': LogValue.token('open_transaction'),
      },
    );
    return;
  }
  final owner = db.localDataIdentity.namespace ?? 'guest';
  final rows =
      await (db.select(db.localFileCleanupIntents)
            ..where(
              (r) =>
                  r.ownerNamespace.equals(owner) &
                  r.nextAttemptAt.isSmallerOrEqualValue(clock()),
            )
            ..orderBy([(r) => OrderingTerm.asc(r.nextAttemptAt)])
            ..limit(256))
          .get();
  if (rows.isEmpty) return;
  final timer = Stopwatch()..start();
  AppLogger.instance.event(
    LogEvents.syncPullStarted,
    fields: {
      'entityType': LogValue.token('attachment_cleanup'),
      'fileCount': LogValue.count(rows.length),
    },
  );
  var reclaimed = 0;
  var deferred = 0;
  for (final row in rows) {
    current();
    try {
      final app = await AppDirectories.getAppDataDirectory();
      final root = switch (row.rootKind) {
        'attachments' => _attachmentRoot(db, app),
        'workspace' => p.joinAll([
          app.path,
          'workspace_v2',
          if (db.localDataIdentity.isAuthenticated) 'accounts',
          owner,
        ]),
        'agentWorkspace' => (await AppDirectories.getAgentWorkspacesDirectory(
          identity: db.localDataIdentity,
        )).path,
        _ => throw const FormatException('cleanup_root_invalid'),
      };
      final target = p.normalize(p.join(root, row.relativePath));
      if (p.isAbsolute(row.relativePath) ||
          !_ownedAttachment(db, root, target) ||
          p.relative(target, from: root) != row.relativePath) {
        throw const FormatException('attachment_cleanup_path_invalid');
      }
      final deleted = await db.transaction(() async {
        current();
        // A deferred WAL read transaction alone does not exclude writers.
        // Acquire the write lock before checking aliases or touching bytes.
        await db.customUpdate(
          'UPDATE local_file_cleanup_intents SET attempt_count = attempt_count '
          'WHERE owner_namespace = ? AND root_kind = ? AND relative_path = ?',
          variables: [
            Variable(owner),
            Variable(row.rootKind),
            Variable(row.relativePath),
          ],
          updates: {db.localFileCleanupIntents},
        );
        // Another consumer may have already retired this record.
        final present =
            await (db.select(db.localFileCleanupIntents)..where(
                  (r) =>
                      r.ownerNamespace.equals(owner) &
                      r.rootKind.equals(row.rootKind) &
                      r.relativePath.equals(row.relativePath),
                ))
                .getSingleOrNull();
        if (present == null) return false;
        if (await _hasReference(db, app.absolute.path, root, target)) {
          await _reschedule(db, row, clock(), null);
          return false;
        }
        var ancestor = p.normalize(app.absolute.path);
        // Platform ancestors may be aliases; app-owned descendants may not.
        for (final segment in p.split(p.relative(target, from: ancestor))) {
          ancestor = p.join(ancestor, segment);
          final type = await FileSystemEntity.type(
            ancestor,
            followLinks: false,
          );
          current();
          if (type == FileSystemEntityType.link) {
            throw const FormatException('attachment_cleanup_link_refused');
          }
        }
        final type = await FileSystemEntity.type(target, followLinks: false);
        current();
        if (type == FileSystemEntityType.file) {
          await File(target).delete();
        } else if (type != FileSystemEntityType.notFound) {
          throw const FormatException('attachment_cleanup_type_invalid');
        }
        current();
        await (db.delete(db.localFileCleanupIntents)..where(
              (r) =>
                  r.ownerNamespace.equals(owner) &
                  r.rootKind.equals(row.rootKind) &
                  r.relativePath.equals(row.relativePath),
            ))
            .go();
        return true;
      });
      if (deleted) {
        reclaimed++;
      } else {
        deferred++;
      }
    } catch (error) {
      AppLogger.instance.event(
        LogEvents.syncLocalOrphanCleanupDegraded,
        fields: {
          'entityType': LogValue.token('attachment_cleanup'),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
      );
      current();
      await _reschedule(db, row, clock(), AppErrorCode.asyncReadFailed);
      deferred++;
    }
  }
  AppLogger.instance.event(
    LogEvents.syncPullOk,
    fields: {
      'entityType': LogValue.token('attachment_cleanup'),
      'fileCount': LogValue.count(reclaimed),
      'deferredCount': LogValue.count(deferred),
      'duration': LogValue.elapsed(timer.elapsed),
    },
  );
}

Future<void> _reschedule(
  AppDatabase db,
  LocalFileCleanupIntent row,
  DateTime now,
  String? errorCode,
) async {
  await (db.update(db.localFileCleanupIntents)..where(
        (r) =>
            r.ownerNamespace.equals(row.ownerNamespace) &
            r.rootKind.equals(row.rootKind) &
            r.relativePath.equals(row.relativePath),
      ))
      .write(
        LocalFileCleanupIntentsCompanion(
          attemptCount: Value(row.attemptCount + 1),
          nextAttemptAt: Value(
            now.add(
              Duration(
                minutes: math.min(360, 1 << math.min(row.attemptCount, 9)),
              ),
            ),
          ),
          lastErrorCode: Value(errorCode),
        ),
      );
}

Future<bool> _hasReference(
  AppDatabase db,
  String app,
  String root,
  String target,
) async {
  // Include immutable histories and in-flight publication/legacy ownership,
  // not only current attachments. Literal paths never become LIKE patterns.
  final rows = await db.customSelect('''
    SELECT file_path AS locator FROM attachments
    UNION SELECT thumbnail_path FROM attachments WHERE thumbnail_path IS NOT NULL
    UNION SELECT storage_path FROM workspace_files
    UNION SELECT storage_path FROM workspace_file_revisions
    UNION SELECT file_path FROM agent_workspace_files
    UNION SELECT file_path FROM agent_artifact_revisions
    UNION SELECT file_path FROM project_files
    UNION SELECT file_path FROM project_file_revisions
    UNION SELECT locator FROM workspace_publication_stages
    UNION SELECT temporary_locator FROM workspace_publication_stages
    UNION SELECT legacy_locator FROM private_file_references WHERE legacy_locator IS NOT NULL
    UNION SELECT source_locator FROM private_file_operations WHERE source_locator IS NOT NULL
  ''').get();
  bool same(String a, String b) => Platform.isWindows
      ? p.normalize(a).toLowerCase() == p.normalize(b).toLowerCase()
      : p.equals(p.normalize(a), p.normalize(b));
  return rows.any((r) {
    final locator = r.read<String>('locator');
    if (p.isAbsolute(locator)) return same(locator, target);
    return same(p.join(app, locator), target) ||
        same(p.join(root, locator), target);
  });
}
