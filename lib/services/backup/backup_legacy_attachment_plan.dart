// SPDX-License-Identifier: MIT
import 'package:drift/drift.dart' show QueryRow;
import 'package:path/path.dart' as p;

import '../../core/database/database.dart';
import '../../core/utils/attachment_storage_path.dart';
import 'backup_blob.dart';
import 'backup_models.dart';

/// The row-to-blob assignments for one extracted v1 database and inventory.
final class BackupLegacyAttachmentPlan {
  BackupLegacyAttachmentPlan._(this.blobs, this.preview);

  final Map<int, BackupBlob> blobs;
  final RestorePartialPreview? preview;

  /// Reads the private extracted database, then closes it before consent.
  static Future<BackupLegacyAttachmentPlan> read({
    required BackupBlob database,
    required BackupManifest manifest,
    required Map<String, BackupBlob> archive,
    required void Function() check,
  }) async {
    final rows = await AppDatabase.inspectFileReadOnly(database.file, (
      snapshot,
    ) async {
      if (!await snapshot.tableExists('attachments')) return <QueryRow>[];
      return snapshot
          .customSelect(
            'SELECT a.id, a.file_path, substr(a.file_name, -255) AS file_name, c.id AS chat_id, '
            'substr(c.title, 1, 255) AS chat_title '
            'FROM attachments a LEFT JOIN messages m ON m.id = a.message_id '
            'LEFT JOIN conversations c ON c.id = m.conversation_id ORDER BY a.id',
          )
          .get();
    });
    final sourcePaths = manifest.platform == 'windows' ? p.windows : p.posix;
    final pathByKey = <String, String>{};
    final conflicts = <String>{};
    final keys = <String>[];
    for (final row in rows) {
      check();
      final path = row.read<String>('file_path');
      final key = sourcePaths.basename(path);
      keys.add(key);
      if (pathByKey.putIfAbsent(key, () => path) != path) conflicts.add(key);
    }

    final resolved = <int, BackupBlob>{};
    final omissions = <RestoreAttachmentOmission>[];
    var shared = 0;
    for (final (index, row) in rows.indexed) {
      check();
      final id = row.read<int>('id');
      final key = keys[index];
      final blob = archive[key];
      final isShared = conflicts.contains(key);
      if (!isShared && blob != null) {
        resolved[id] = blob;
        continue;
      }
      if (isShared) shared++;
      final name = row
          .read<String>('file_name')
          .replaceAll(_displayControls, '');
      final title = row
          .readNullable<String>('chat_title')
          ?.replaceAll(_displayControls, ' ')
          .trim();
      omissions.add(
        RestoreAttachmentOmission(
          attachmentId: id,
          fileName: AttachmentStoragePath.safeFileName(
            name.isEmpty ? key.replaceAll(_displayControls, '') : name,
            attachmentId: 'attachment-$id',
          ),
          conversationId: row.readNullable<int>('chat_id'),
          conversationTitle:
              title == null ||
                  title.isEmpty ||
                  _absolutePathInTitle.hasMatch(title)
              ? null
              : title,
          reason: isShared
              ? RestoreAttachmentOmissionReason.sharedBasename
              : RestoreAttachmentOmissionReason.missingPayload,
        ),
      );
    }
    return BackupLegacyAttachmentPlan._(
      Map.unmodifiable(resolved),
      omissions.isEmpty
          ? null
          : RestorePartialPreview(
              summary: RestorePartialSummary(
                restoredAttachmentCount: resolved.length,
                omittedSharedBasenameCount: shared,
                omittedMissingPayloadCount: omissions.length - shared,
              ),
              omissions: omissions,
            ),
    );
  }

  static final _absolutePathInTitle = RegExp(
    r'''(^|[\s("'=])(?:[A-Za-z]:[\\/]|[\\/]|file:)''',
    caseSensitive: false,
  );
  static final _displayControls = RegExp(
    r'[\x00-\x1f\x7f-\x9f\u061c\u200e\u200f\u2028-\u202e\u2066-\u2069]',
  );
}
