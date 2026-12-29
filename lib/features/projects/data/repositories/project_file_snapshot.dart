// SPDX-License-Identifier: MIT
part of 'project_repository.dart';

/// Repository-owned observation of one scoped legacy revision. No cache or
/// caller-supplied path constitutes authority, and no native handle escapes.
extension _ProjectFileSnapshot on ProjectRepository {
  Future<WorkspaceStoredPreview?> _readLegacyStoredPreview(
    AppDatabase database,
    int projectId,
    WorkspaceByteSnapshot snapshot,
    int? mappedFileId,
    void Function()? guard,
  ) async {
    if (!identical(database, _db) ||
        snapshot.source == WorkspaceSnapshotSource.privateAuthenticated ||
        snapshot.entry.revision != snapshot.headRevision ||
        snapshot.entry.path.mount != WorkspaceMount.project ||
        snapshot.entry.path.relative.contains('/')) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    guard?.call();
    final storage = await _workspaceStorage();
    guard?.call();
    return storage.runAdmitted(() async {
      void current() {
        storage.checkReadCurrent();
        if (_legacySnapshotCloseDebts.isNotEmpty) {
          throw const WorkspaceException(
            AppErrorCode.workspaceMountUnavailable,
          );
        }
        guard?.call();
      }

      current();
      final before = await _captureLegacySnapshot(
        projectId,
        snapshot.entry.path,
        null,
        mappedFileId,
      );
      current();
      final locator = before['source_path'] as String?;
      if (locator == null) {
        throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
      }
      if (PrivateFileLocator.parseIfPrivate(locator) != null) {
        throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
      }
      final entry = snapshot.entry;
      if (before['file_uuid'] != entry.fileUuid ||
          before['head_revision'] != snapshot.headRevision ||
          before['source_revision'] != entry.revision ||
          before['source_size'] != entry.sizeBytes ||
          before['source_hash'] != entry.contentHash ||
          before['source_time'] !=
              entry.updatedAt.millisecondsSinceEpoch ~/ 1000) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      final table = mappedFileId == null ? 'project_files' : 'workspace_files';
      final id =
          before[mappedFileId == null ? 'legacy_id' : 'mapped_id'] as int;
      const units = WorkspaceTextReader.maxSourceBytes;
      const encoded = 3 * units;
      const admitted =
          "typeof(extracted_text)='text' AND length(extracted_text)<=$units "
          'AND length(CAST(extracted_text AS BLOB))<=$encoded';
      final row = await _db
          .customSelect(
            'SELECT CASE WHEN $admitted THEN extracted_text ELSE NULL END preview,'
            'extracted_text IS NOT NULL AND NOT ($admitted) rejected '
            'FROM $table WHERE id=? LIMIT 1',
            variables: [Variable<int>(id)],
            readsFrom: {
              if (mappedFileId == null)
                _db.projectFiles
              else
                _db.workspaceFiles,
            },
          )
          .getSingleOrNull();
      current();
      final after = await _captureLegacySnapshot(
        projectId,
        snapshot.entry.path,
        null,
        mappedFileId,
      );
      current();
      if (jsonEncode(before) != jsonEncode(after)) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      if (row == null || row.read<int>('rejected') != 0) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      final text = row.readNullable<String>('preview');
      if (text != null && text.length > units) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      return text == null ? null : WorkspaceStoredPreview(text);
    });
  }

  Future<WorkspaceByteSnapshot> _readLegacyWorkspaceSnapshot(
    AppDatabase database,
    int projectId,
    WorkspacePath path,
    int maxBytes,
    String? expectedUuid,
    int? expectedRevision,
    int? history,
    int? mappedFileId,
    void Function()? guard,
  ) async {
    if (!identical(database, _db)) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    if (path.mount != WorkspaceMount.project ||
        path.relative.isEmpty ||
        path.relative.contains('/') ||
        WorkspacePath.tryParse(path.display) != path ||
        maxBytes < 0 ||
        maxBytes > WorkspaceTextReader.maxSourceBytes ||
        (expectedRevision != null && expectedRevision < 1) ||
        (history != null && history < 1) ||
        (mappedFileId != null && mappedFileId < 1)) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    if (_legacySnapshotCloseDebts.isNotEmpty) {
      throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
    }
    guard?.call();
    final storage = await _workspaceStorage();
    guard?.call();
    return storage.runAdmitted(() async {
      void current() {
        storage.checkReadCurrent();
        if (_legacySnapshotCloseDebts.isNotEmpty) {
          throw const WorkspaceException(
            AppErrorCode.workspaceMountUnavailable,
          );
        }
        guard?.call();
      }

      Future<T> step<T>(Future<T> Function() action) async {
        current();
        final value = await action();
        current();
        return value;
      }

      current();
      final capture = await step(
        () => _captureLegacySnapshot(projectId, path, history, mappedFileId),
      );
      final row = capture;
      final uuid = row['file_uuid'] as String;
      final head = row['head_revision'] as int;
      if (head < 1 || (row['source_revision'] as int) < 1) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      if ((expectedUuid != null && uuid != expectedUuid) ||
          (expectedRevision != null && head != expectedRevision)) {
        throw WorkspaceException(
          AppErrorCode.workspaceRevisionConflict,
          currentRevision: head,
        );
      }
      final size = row['source_size'] as int;
      if (size < 0 || size > maxBytes) {
        throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
      }
      final storedHash = row['source_hash'] as String?;
      if (row['hash_invalid'] == 1 ||
          (storedHash != null &&
              !RegExp(r'^[0-9a-f]{64}$').hasMatch(storedHash))) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      final locator = row['source_path'] as String?;
      if (locator == null || row['source_mime_invalid'] == 1) {
        throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
      }
      // Both valid private references and malformed/future reserved tags refuse
      // here: legacy observation can never resolve private ciphertext as a File.
      if (PrivateFileLocator.parseIfPrivate(locator) != null) {
        throw const WorkspaceException(AppErrorCode.workspaceMountUnavailable);
      }
      final physical = await step(() => validatedProjectFilePath(locator));
      RandomAccessFile? input;
      final builder = BytesBuilder(copy: false);
      late Uint8List bytes;
      late String observed;
      try {
        // Capture a successful open before rechecking admission so a stale
        // generation still joins the actual original descriptor in finally.
        input = await File(physical).open();
        current();
        final length = await step(input.length);
        if (length != size) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
        while (true) {
          final chunk = await step(() => input!.read(64 * 1024));
          if (chunk.isEmpty) {
            break;
          }
          if (chunk.length > maxBytes - builder.length) {
            throw const WorkspaceException(AppErrorCode.workspaceTooLarge);
          }
          builder.add(chunk);
        }
        bytes = builder.takeBytes();
        observed = crypto.sha256.convert(bytes).toString();
        if (bytes.length != size ||
            (storedHash != null && observed != storedHash)) {
          throw const WorkspaceException(
            AppErrorCode.workspaceRevisionConflict,
          );
        }
      } finally {
        try {
          if (input != null) {
            try {
              await input.close();
            } catch (error, stack) {
              final debt = _LegacySnapshotCloseDebt(input);
              _legacySnapshotCloseDebts.add(debt);
              // This inherited admission retains the ORIGINAL work lease even
              // while the graph closes. It grants no new I/O and never retries
              // an unknown native close. Restart, not a timestamp, retires it.
              debt.retention = storage.runAdmitted(
                () => debt.settlement.future,
              );
              unawaited(debt.retention);
              Error.throwWithStackTrace(error, stack);
            }
          }
        } finally {
          builder.clear();
        }
      }
      current();
      final after = await step(
        () => _captureLegacySnapshot(projectId, path, history, mappedFileId),
      );
      if (jsonEncode(after) != jsonEncode(capture)) {
        throw const WorkspaceException(AppErrorCode.workspaceRevisionConflict);
      }
      return WorkspaceByteSnapshot(
        entry: WorkspaceEntry(
          fileUuid: uuid,
          path: path,
          kind: WorkspaceEntryKind.file,
          mimeType: row['source_mime'] as String?,
          sizeBytes: size,
          revision: row['source_revision'] as int,
          contentHash: storedHash,
          updatedAt: DateTime.fromMillisecondsSinceEpoch(
            (row['source_time'] as int) * 1000,
          ),
          lastWriter: WorkspaceActor.values
              .where((a) => a.name == row['source_actor'])
              .firstOrNull,
        ),
        headRevision: head,
        source: storedHash == null
            ? WorkspaceSnapshotSource.legacyObserved
            : WorkspaceSnapshotSource.physicalVerified,
        observedByteSha256: storedHash == null ? observed : null,
        bytes: bytes,
      );
    });
  }

  Future<Map<String, Object?>> _captureLegacySnapshot(
    int projectId,
    WorkspacePath path,
    int? history,
    int? mappedFileId,
  ) async {
    final historical = history != null;
    final mapped = mappedFileId != null;
    String bounded(String expression, int maximum) =>
        'CASE WHEN length(CAST($expression AS BLOB)) <= $maximum '
        'THEN $expression ELSE NULL END';
    final source = historical ? 'r' : 'p';
    final mappedSource = historical ? 'v' : 'w';
    final length = mapped ? '$mappedSource.size_bytes' : '$source.file_size';
    final locator = mapped ? '$mappedSource.storage_path' : '$source.file_path';
    final hash = mapped ? '$mappedSource.content_hash' : '$source.content_hash';
    final mime = mapped ? '$mappedSource.mime_type' : '$source.mime_type';
    final selected = mapped
        ? (historical ? 'v.revision_number' : 'w.current_revision')
        : (historical ? 'r.revision_number' : 'p.current_revision');
    final created = mapped
        ? (historical ? 'v.created_at' : 'w.updated_at')
        : (historical ? 'r.created_at' : 'p.updated_at');
    final actor = mapped
        ? (historical ? 'v.actor' : 'w.origin')
        : (historical ? 'r.created_by' : "'user'");
    final uuid = mapped
        ? bounded('w.file_uuid', 128)
        : "COALESCE(${bounded('p.sync_id', 128)},'legacy-project-' || p.id)";
    final rows = await _db
        .customSelect(
          'SELECT p.id legacy_id,p.project_id,p.current_revision legacy_head,'
          'p.local_revision,p.updated_at legacy_time,p.is_deleted legacy_deleted,'
          '${bounded('p.file_name', 255)} legacy_name,'
          '${bounded('p.file_path', 4096)} legacy_path,'
          '${bounded('p.content_hash', 64)} legacy_hash,p.file_size legacy_size,'
          '${bounded('p.mime_type', 512)} legacy_mime,'
          'p.content_hash IS NOT NULL AND length(CAST(p.content_hash AS BLOB))>64 legacy_hash_invalid,'
          'p.mime_type IS NOT NULL AND length(CAST(p.mime_type AS BLOB))>512 legacy_mime_invalid,'
          'p.sync_id IS NOT NULL AND length(CAST(p.sync_id AS BLOB))>128 identity_invalid,'
          '$uuid file_uuid,'
          '${mapped ? 'w.current_revision' : 'p.current_revision'} head_revision,'
          '$selected source_revision,${bounded(locator, 4096)} source_path,'
          '$length source_size,${bounded(hash, 64)} source_hash,'
          '$hash IS NOT NULL AND length(CAST($hash AS BLOB))>64 hash_invalid,'
          '${bounded(mime, 512)} source_mime,'
          '$mime IS NOT NULL AND length(CAST($mime AS BLOB))>512 source_mime_invalid,'
          '$created source_time,${bounded(actor, 32)} source_actor'
          '${historical ? ',r.id legacy_revision_id,r.revision_number legacy_revision' : ''}'
          '${mapped ? ',w.id mapped_id,w.local_revision mapped_version,w.updated_at mapped_time,w.kind mapped_kind,w.is_deleted mapped_deleted' : ''}'
          '${mapped && historical ? ',v.id mapped_revision_id' : ''} '
          'FROM project_files p JOIN projects j ON j.id=p.project_id AND j.is_deleted=0 '
          '${mapped ? 'JOIN workspace_files w ON w.legacy_project_file_id=p.id ' : ''}'
          '${mapped && historical ? 'JOIN workspace_file_revisions v ON v.file_id=w.id AND v.revision_number=? JOIN project_file_revisions r ON r.id=v.legacy_project_file_revision_id AND r.project_file_id=p.id AND r.revision_number=v.revision_number ' : ''}'
          '${!mapped && historical ? 'JOIN project_file_revisions r ON r.project_file_id=p.id AND r.revision_number=? ' : ''}'
          'WHERE p.project_id=? AND ${mapped ? 'w.path' : 'p.file_name'}=? AND p.is_deleted=0 '
          '${mapped ? "AND w.id=? AND w.scope='project' AND w.project_id=p.project_id AND w.conversation_id IS NULL AND w.is_deleted=0 AND $locator=$source.file_path AND $length=$source.file_size AND $hash IS $source.content_hash AND $mime IS CASE WHEN length($source.mime_type)>127 THEN NULL ELSE $source.mime_type END " : ''}'
          '${mapped && !historical ? 'AND w.current_revision=p.current_revision ' : ''}'
          'LIMIT 2',
          variables: [
            if (historical) Variable<int>(history),
            Variable<int>(projectId),
            Variable<String>(path.relative),
            if (mapped) Variable<int>(mappedFileId),
          ],
          readsFrom: {
            _db.projects,
            _db.projectFiles,
            _db.projectFileRevisions,
            if (mapped) _db.workspaceFiles,
            if (mapped && historical) _db.workspaceFileRevisions,
          },
        )
        .get();
    if (rows.length != 1) {
      throw const WorkspaceException(AppErrorCode.workspaceNotFound);
    }
    final data = rows.single.data;
    if (data['legacy_hash_invalid'] == 1 ||
        data['legacy_mime_invalid'] == 1 ||
        data['identity_invalid'] == 1 ||
        data['file_uuid'] == null ||
        data['legacy_path'] == null ||
        data['legacy_name'] == null) {
      throw const WorkspaceException(AppErrorCode.workspacePathInvalid);
    }
    return Map<String, Object?>.unmodifiable(data);
  }
}

/// Actual failed native closer plus retained original graph debt. No ordinary
/// result or later admission can turn this uncertainty into settlement.
final class _LegacySnapshotCloseDebt {
  _LegacySnapshotCloseDebt(this.input);
  final RandomAccessFile input;
  final Completer<void> settlement = Completer<void>();
  late final Future<void> retention;
}
