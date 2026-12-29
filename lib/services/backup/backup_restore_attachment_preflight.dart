// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';

import 'package:drift/drift.dart' show QueryRow;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:path/path.dart' as p;

import '../../core/database/database.dart';
import '../../core/database/database_provider.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../core/local_data/local_data_partition_controller.dart';
import '../logging/app_logger.dart';
import '../logging/log_events.dart';
import '../logging/log_fields.dart';
import 'backup_blob.dart';
import 'backup_file_service.dart' show DiskBackup;
import 'backup_legacy_attachment_plan.dart';
import 'backup_models.dart';

/// Verifies older attachment promises and obtains consent for a partial v1 plan.
///
/// Lease callbacks release the export lease for the decision and reacquire it
/// before checking the source again. The caller retains the restore reservation
/// and owns cleanup of the extracted archive and any reacquired lease.
Future<BackupLegacyAttachmentPlan?> preflightRestoreAttachments({
  required DiskBackup backup,
  required File data,
  required FileStat inputStat,
  required Ref ref,
  required LocalDataIdentity identity,
  required AppDatabase database,
  required void Function() releaseLease,
  required void Function(LocalDataExportOperationBarrier) resumeLease,
  required RestorePartialConfirmation? confirm,
  required RestoreCancellationToken? cancellationToken,
  required void Function() check,
  required int operationId,
  required Stopwatch totalStopwatch,
}) async {
  final manifest = backup.manifest;
  if (manifest.version case 2 || 3 || 4) {
    await _verifyLegacyAttachmentPromises(backup, check);
  }
  if (manifest.version != 1) return null;

  final plan = await BackupLegacyAttachmentPlan.read(
    database: backup.databaseData,
    manifest: manifest,
    archive: backup.attachments,
    check: check,
  );
  if (plan.preview case final preview?) {
    AppLogger.instance.event(
      LogEvents.backupRestoreProgress,
      fields: {
        'phase': LogValue.token('partial_confirmation'),
        'operationId': LogValue.count(operationId),
        'omittedSharedBasenameCount': LogValue.count(
          preview.summary.omittedSharedBasenameCount,
        ),
        'omittedMissingPayloadCount': LogValue.count(
          preview.summary.omittedMissingPayloadCount,
        ),
        'elapsedMs': LogValue.elapsed(totalStopwatch.elapsed),
      },
    );
    await _confirmLegacyAttachmentPlan(
      ref: ref,
      identity: identity,
      database: database,
      releaseLease: releaseLease,
      resumeLease: resumeLease,
      data: data,
      inputStat: inputStat,
      preview: preview,
      confirm: confirm,
      cancellationToken: cancellationToken,
      check: check,
    );
  }
  return plan;
}

Future<void> _confirmLegacyAttachmentPlan({
  required Ref ref,
  required LocalDataIdentity identity,
  required AppDatabase database,
  required void Function() releaseLease,
  required void Function(LocalDataExportOperationBarrier) resumeLease,
  required File data,
  required FileStat inputStat,
  required RestorePartialPreview preview,
  required RestorePartialConfirmation? confirm,
  required RestoreCancellationToken? cancellationToken,
  required void Function() check,
}) async {
  check();
  if (confirm == null) {
    throw const BackupException(
      'Backup restore data could not be prepared safely',
      BackupErrorType.corruptedBackup,
    );
  }
  const inputChanged = BackupException(
    'Backup file changed during restore confirmation',
    BackupErrorType.corruptedBackup,
  );
  bool sameInput(FileStat stat) =>
      stat.type == FileSystemEntityType.file &&
      stat.size == inputStat.size &&
      stat.modified == inputStat.modified &&
      stat.changed == inputStat.changed;
  Future<String> checkedDigest() async {
    if (!sameInput(await data.stat())) throw inputChanged;
    try {
      final blob = await BackupBlob.inspect(data, check: check);
      if (!sameInput(await data.stat())) throw inputChanged;
      return blob.digest;
    } on FileSystemException {
      // The apply boundary reports this content-free input change.
      throw inputChanged;
    }
  }

  final digest = await checkedDigest();
  check();
  final invalidated = Completer<bool?>();
  void invalidate() {
    if (!invalidated.isCompleted) invalidated.complete(null);
  }

  final barrier = ref.read(localDataExportOperationBarrierProvider);
  final access = ref.listen(localDataPartitionAccessProvider, (_, next) {
    if (next != LocalDataPartitionAccess.ready) invalidate();
  });
  final identityListener = ref.listen(localDataIdentityProvider, (_, next) {
    if (next != identity) invalidate();
  });
  final removeDispose = ref.onDispose(invalidate);
  try {
    if (ref.read(localDataPartitionAccessProvider) !=
        LocalDataPartitionAccess.ready) {
      invalidate();
    }
    releaseLease();
    Future<bool?> decide() async {
      try {
        return await confirm(preview);
      } on Object {
        // The apply boundary reports cancellation without callback details.
        throw const BackupException(
          'Backup restore cancelled',
          BackupErrorType.cancelled,
        );
      }
    }

    final accepted = invalidated.isCompleted
        ? null
        : await Future.any<bool?>([
            invalidated.future,
            if (cancellationToken != null)
              cancellationToken.whenCancellationRequested.then((_) => null),
            decide(),
          ]);
    if (accepted != true || invalidated.isCompleted) {
      throw const BackupException(
        'Backup restore cancelled',
        BackupErrorType.cancelled,
      );
    }
    check();
    if (!identical(ref.read(databaseProvider), database)) {
      throw const BackupException(
        'The active local data partition changed during restore confirmation',
        BackupErrorType.databaseError,
      );
    }
    resumeLease(barrier);
    if (await checkedDigest() != digest) throw inputChanged;
    if (invalidated.isCompleted) {
      throw const BackupException(
        'Backup restore cancelled',
        BackupErrorType.cancelled,
      );
    }
    check();
  } finally {
    removeDispose();
    identityListener.close();
    access.close();
  }
}

/// Reads attachment rows in the order used for restore verification and staging.
Future<List<QueryRow>> readRestoreAttachmentRows(AppDatabase database) async =>
    await database.tableExists('attachments')
    ? database
          .customSelect(
            'SELECT id, file_path, file_name FROM attachments ORDER BY id',
          )
          .get()
    : [];

Future<void> _verifyLegacyAttachmentPromises(
  DiskBackup backup,
  void Function() check,
) async {
  final manifest = backup.manifest;
  final hasMissingPromise = manifest.checksums.keys.any(
    (key) =>
        key.startsWith('attachments/by-id-') && !backup.files.containsKey(key),
  );
  if (!hasMissingPromise) return;

  final attachments = backup.attachments;
  await AppDatabase.inspectFileReadOnly(backup.databaseData.file, (
    snapshot,
  ) async {
    final rows = await readRestoreAttachmentRows(snapshot);
    for (final row in rows) {
      check();
      final key = 'attachments/by-id-${row.read<int>('id')}';
      final checksum = manifest.checksums[key];
      // Disk extraction already verified entries present under their keys.
      if (checksum == null || backup.files.containsKey(key)) continue;
      final blob = restoreAttachmentArchiveData(attachments, row);
      if (blob == null || 'sha256:${blob.digest}' != checksum) {
        throw const BackupException(
          'Backup archive promise mismatch',
          BackupErrorType.checksumMismatch,
        );
      }
    }
  });
}

/// Resolves an attachment by row ID, with the older unique-name fallback.
BackupBlob? restoreAttachmentArchiveData(
  Map<String, BackupBlob> archive,
  QueryRow row,
) {
  final id = row.read<int>('id');
  final oldPath = row.read<String>('file_path');
  final fileName = row.read<String>('file_name');
  final byId = archive['by-id-$id'];
  if (byId != null) return byId;

  final expectedNames = {
    portableRestoreBasename(oldPath),
    portableRestoreBasename(fileName),
  }..removeWhere((name) => name.isEmpty);
  final legacyMatches = archive.entries
      .where(
        (entry) =>
            !RegExp(r'^by-id-\d+$').hasMatch(entry.key) &&
            expectedNames.contains(portableRestoreBasename(entry.key)),
      )
      .toList(growable: false);
  return legacyMatches.length == 1 ? legacyMatches.single.value : null;
}

/// Reads an archive basename across Windows and POSIX path separators.
String portableRestoreBasename(String path) {
  return p.posix.basename(path.replaceAll('\\', '/'));
}
