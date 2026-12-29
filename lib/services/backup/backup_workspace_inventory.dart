// SPDX-License-Identifier: MIT
import 'dart:typed_data';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:path/path.dart' as p;

import '../../core/database/database.dart';
import '../../core/utils/app_directories.dart';
import 'backup_models.dart';

/// Files used by portable capture/publication must stay beneath app storage,
/// without links redirecting an identity root or any child to another owner.
final class BackupOwnedPaths {
  /// Unambiguous portable key when legacy and current vault paths collide.
  static String projectSourceKey(String locator) =>
      'by-source/${sha256.convert(utf8.encode(locator))}';

  /// Rebase only proven spellings of the trusted platform app root. Older
  /// releases persisted canonical paths; Android can return an aliased app
  /// root. Never resolve a source's children here: those must still reject links.
  static Future<String> platformPath(String target) async {
    final app = await AppDirectories.getAppDataDirectory();
    final root = p.normalize(app.absolute.path);
    final normalized = p.normalize(p.absolute(target));
    if (p.isWithin(root, normalized)) return normalized;
    final canonicalRoot = await app.resolveSymbolicLinks();
    if (p.isWithin(canonicalRoot, normalized)) {
      return p.join(root, p.relative(normalized, from: canonicalRoot));
    }
    // Android's two system spellings can also be bind mounts, for which
    // canonical strings alone do not establish directory identity. Derive only
    // the exact alternate spelling of this app's root, never a source suffix.
    final aliasRoot = _androidRootAlias(root);
    if (aliasRoot != null &&
        p.isWithin(aliasRoot, normalized) &&
        await Directory(aliasRoot).exists() &&
        await FileSystemEntity.identical(root, aliasRoot)) {
      return p.join(root, p.relative(normalized, from: aliasRoot));
    }
    return normalized;
  }

  static String? _androidRootAlias(String root) {
    for (final (prefix, alternate) in const [
      ('/data/user/0/', '/data/data/'),
      ('/data/data/', '/data/user/0/'),
    ]) {
      if (!root.startsWith(prefix)) continue;
      final appRoot = root.substring(prefix.length);
      if (appRoot.contains('/')) return '$alternate$appRoot';
    }
    return null;
  }

  /// Rejects traversal and links beneath the platform's app storage directory.
  static Future<void> requireUnlinked(String target) async {
    final app = await AppDirectories.getAppDataDirectory();
    final root = p.normalize(p.absolute(app.path));
    final normalized = await platformPath(target);
    if (!p.isWithin(root, normalized)) {
      throw const FormatException('Backup file escaped app storage');
    }
    var current = root;
    for (final segment in p.split(p.relative(normalized, from: root))) {
      current = p.join(current, segment);
      if (await FileSystemEntity.type(current, followLinks: false) ==
          FileSystemEntityType.link) {
        throw const BackupException(
          'Backup file path contains a link',
          BackupErrorType.fileAccessDenied,
        );
      }
    }
  }
}

/// A portable promise for a retained runtime workspace current or revision row.
/// A null digest explicitly means that its bytes were intentionally excluded.
final class BackupWorkspaceEntry {
  /// Records the byte promise, or deliberate exclusion when [digest] is null.
  const BackupWorkspaceEntry({required this.digest, required this.size});

  /// SHA-256 of the portable bytes, absent for deliberately excluded content.
  final String? digest;

  /// Exact retained row byte length, including when content was excluded.
  final int size;

  /// Serializes the version 5 portable promise.
  Map<String, Object?> toJson() => {'sha256': digest, 'size': size};

  /// Parses and rejects malformed row identifiers, digests and lengths.
  static Map<String, BackupWorkspaceEntry> parse(Object? value) {
    if (value is! Map<String, dynamic>) {
      throw const FormatException('Workspace backup inventory is missing');
    }
    return value.map((key, raw) {
      if (!RegExp(r'^(file|revision)-[1-9][0-9]*$').hasMatch(key) ||
          raw is! Map<String, dynamic> ||
          !raw.containsKey('sha256') ||
          raw['size'] is! int ||
          (raw['size'] as int) < 0 ||
          raw['sha256'] != null &&
              (raw['sha256'] is! String ||
                  !RegExp(
                    r'^[0-9a-f]{64}$',
                  ).hasMatch(raw['sha256'] as String))) {
        throw const FormatException('Workspace backup promise is invalid');
      }
      return MapEntry(
        key,
        BackupWorkspaceEntry(
          digest: raw['sha256'] as String?,
          size: raw['size'] as int,
        ),
      );
    });
  }

  /// Validate the whole inventory, including unreferenced and missing blobs.
  static void validate(
    int version,
    Map<String, BackupWorkspaceEntry> entries,
    Map<String, Uint8List> blobs,
  ) {
    final expected = <String>{};
    for (final promised in entries.entries) {
      final entry = promised.value;
      if (!RegExp(r'^(file|revision)-[1-9][0-9]*$').hasMatch(promised.key) ||
          entry.size < 0 ||
          entry.digest != null &&
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(entry.digest!)) {
        throw const BackupException(
          'Workspace backup promise is invalid',
          BackupErrorType.corruptedBackup,
        );
      }
      final digest = entry.digest;
      if (digest == null) continue;
      final bytes = blobs[digest];
      if (bytes == null ||
          bytes.length != entry.size ||
          sha256.convert(bytes).toString() != digest) {
        throw const BackupException(
          'Workspace backup bytes are missing or damaged',
          BackupErrorType.checksumMismatch,
        );
      }
      expected.add(digest);
    }
    if ((version < 5 && (entries.isNotEmpty || blobs.isNotEmpty)) ||
        expected.length != blobs.length ||
        !expected.containsAll(blobs.keys)) {
      throw const BackupException(
        'Workspace backup inventory does not match its bytes',
        BackupErrorType.checksumMismatch,
      );
    }
  }
}

/// Metadata comes exclusively from the filtered snapshot, never the live DB.
final class BackupWorkspaceRow {
  /// Captures one exact current or immutable revision row from the snapshot.
  const BackupWorkspaceRow({
    required this.key,
    required this.table,
    required this.id,
    required this.fileId,
    required this.fileUuid,
    required this.locator,
    required this.size,
    required this.hash,
    required this.oldProject,
    required this.oldAgent,
    required this.legacyAgentId,
    required this.deleted,
    this.repairRequired = false,
  });

  /// Stable archive row identifier with current/revision discriminator.
  final String key;

  /// Owning table, selected only from fixed supported table names.
  final String table;

  /// Row primary key.
  final int id;

  /// Logical workspace file owning the blob's deletion lifetime.
  final int fileId;

  /// Opaque UUID naming the file's owned storage/deletion directory.
  final String fileUuid;

  /// Source-device locator; never used as a destination filesystem path.
  final String locator;

  /// Exact retained byte length.
  final int size;

  /// Recorded SHA-256, if the original row carries one.
  final String? hash;

  /// Whether a legacy project mapping vouches for an old absolute locator.
  final bool oldProject;

  /// Whether a legacy agent mapping vouches for an old absolute locator.
  final bool oldAgent;

  /// Old agent current/revision identifier for pre-v5 archive recovery.
  final int? legacyAgentId;

  /// Whether the owning file is a deletion tombstone.
  final bool deleted;

  /// Confirmed missing current bytes, including its exact matching revision.
  /// Other missing historical bytes still invalidate a full capture.
  final bool repairRequired;

  /// Restore persists a null byte promise in a reserved, row-specific locator.
  /// Match the whole owned shape so an ordinary missing file cannot qualify.
  bool get intentionallyUnavailable {
    if (p.isAbsolute(locator)) return false;
    final parts = p.split(locator);
    return parts.length == 5 &&
        parts[0] == fileUuid &&
        parts[1] == 'restored' &&
        parts[2] != '.' &&
        parts[2] != '..' &&
        parts[3] == 'unavailable' &&
        parts[4] == key &&
        locator == p.joinAll(parts);
  }

  /// Inventories retained rows and joins revisions to their owning files.
  static Future<List<BackupWorkspaceRow>> read(AppDatabase database) async {
    if (!await database.tableExists('workspace_files')) return [];
    final rows = <BackupWorkspaceRow>[];
    final hasRepairDisposition = await database.columnExists(
      'workspace_files',
      'sync_disposition',
    );
    for (final revision in [false, true]) {
      final table = revision ? 'workspace_file_revisions' : 'workspace_files';
      if (!await database.tableExists(table)) continue;
      final projectColumn = revision
          ? 'legacy_project_file_revision_id'
          : 'legacy_project_file_id';
      final agentColumn = revision
          ? 'legacy_artifact_revision_id'
          : 'legacy_agent_workspace_file_id';
      final prefix = revision ? 'r.' : '';
      final project = await database.columnExists(table, projectColumn)
          ? '$prefix$projectColumn'
          : 'NULL';
      final agent = await database.columnExists(table, agentColumn)
          ? '$prefix$agentColumn'
          : 'NULL';
      final repair = !hasRepairDisposition
          ? '0'
          : revision
          ? "f.sync_disposition = 'repairRequired' AND r.storage_path=f.storage_path AND r.revision_number=f.current_revision"
          : "sync_disposition = 'repairRequired'";
      final query = revision
          ? 'SELECT r.id,r.file_id,f.file_uuid,r.storage_path,r.size_bytes,r.content_hash,'
                '$project AS project_legacy,'
                '$agent AS agent_legacy,f.is_deleted,($repair) AS repair_required '
                'FROM workspace_file_revisions r JOIN workspace_files f ON f.id=r.file_id '
                'ORDER BY r.id'
          : 'SELECT id,id AS file_id,file_uuid,storage_path,size_bytes,content_hash,'
                '$project AS project_legacy,'
                '$agent AS agent_legacy,is_deleted,($repair) AS repair_required '
                'FROM workspace_files ORDER BY id';
      for (final row in await database.customSelect(query).get()) {
        final id = row.read<int>('id');
        final legacyAgent = row.read<int?>('agent_legacy');
        rows.add(
          BackupWorkspaceRow(
            key: '${revision ? 'revision' : 'file'}-$id',
            table: table,
            id: id,
            fileId: row.read<int>('file_id'),
            fileUuid: row.read<String>('file_uuid'),
            locator: row.read<String>('storage_path'),
            size: row.read<int>('size_bytes'),
            hash: row.read<String?>('content_hash'),
            oldProject: row.read<int?>('project_legacy') != null,
            oldAgent: legacyAgent != null,
            legacyAgentId: legacyAgent,
            deleted: row.read<int>('is_deleted') != 0,
            repairRequired: row.read<int>('repair_required') != 0,
          ),
        );
      }
    }
    return rows;
  }

  /// Rejects bytes inconsistent with the retained row's length or digest.
  void verifyBytes(Uint8List bytes) {
    if (size != bytes.length ||
        hash != null && hash != sha256.convert(bytes).toString()) {
      throw const BackupException(
        'Workspace file does not match its retained revision',
        BackupErrorType.checksumMismatch,
      );
    }
  }
}
