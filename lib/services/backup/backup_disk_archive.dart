// SPDX-License-Identifier: MIT
part of 'backup_file_service.dart';

/// Disk payloads use the same ZIP and manifest versions as byte-backed archives.
/// ZIP32 is still bounded, but its bound is disk capacity rather than RAM.
final class DiskBackup {
  DiskBackup(
    this.manifest,
    this.files,
    this.preferences,
    this.encryptedApiKeys,
  );
  final BackupManifest manifest;
  final Map<String, BackupBlob> files;
  final Map<String, dynamic> preferences;
  final String? encryptedApiKeys;
  BackupBlob get databaseData => files[BackupFileService.databaseFileName]!;
  Map<String, BackupBlob> _folder(String prefix) => {
    for (final entry in files.entries)
      if (entry.key.startsWith('$prefix/'))
        entry.key.substring(prefix.length + 1): entry.value,
  };
  Map<String, BackupBlob> get attachments =>
      _folder(BackupFileService.attachmentsFolder);
  Map<String, BackupBlob> get projectVaultFiles => {
    for (final entry in _folder(BackupFileService.projectVaultsFolder).entries)
      if (!entry.key.startsWith('__agent_files/')) entry.key: entry.value,
  };
  Map<String, BackupBlob> get agentFiles =>
      _folder(BackupFileService.agentFilesFolder);
  Map<String, BackupBlob> get workspaceFiles =>
      _folder(BackupFileService.workspaceFilesFolder);
  Map<String, BackupBlob> get hermesMedia =>
      _folder(BackupFileService.hermesMediaFolder);
}

/// A sendable disk inventory. Workers open streams only after taking ownership.
final class BackupArchiveSource {
  BackupArchiveSource({
    required this.directory,
    required this.manifest,
    required this.files,
    required this.preferences,
    required this.encryptedApiKeys,
  }) : file = null;
  BackupArchiveSource.file(this.file)
    : directory = null,
      manifest = null,
      files = const {},
      preferences = const {},
      encryptedApiKeys = '';
  final File? file;
  final Directory? directory;
  final BackupManifest? manifest;
  final Map<String, BackupBlob> files;
  final Map<String, dynamic> preferences;
  final String encryptedApiKeys;

  Stream<List<int>> open({void Function()? check}) => file != null
      ? file!.openRead()
      : BackupFileService().createArchiveStream(
          directory: directory!,
          manifest: manifest!,
          files: files,
          preferences: preferences,
          encryptedApiKeys: encryptedApiKeys,
          check: check,
        );
}

final class _ZipView {
  _ZipView(this.input) : length = input.length;
  final InputStream input;
  final int length;
  Uint8List sublist(int start, int end) {
    if (start < 0 || end < start || end > length) {
      throw const BackupException(
        'Backup archive contains invalid entry metadata',
        BackupErrorType.corruptedBackup,
      );
    }
    input.position = start;
    return input.readBytes(end - start).toUint8List();
  }

  int getUint16(int offset, Endian endian) =>
      ByteData.sublistView(sublist(offset, offset + 2)).getUint16(0, endian);
  int getUint32(int offset, Endian endian) =>
      ByteData.sublistView(sublist(offset, offset + 4)).getUint32(0, endian);
}

extension BackupDiskArchive on BackupFileService {
  /// Own the suffix format; createTemp uses different formats on each OS.
  Future<Directory> createPublicationStage(Directory root) => Directory(
    p.join(root.path, '.backup-stage-${const Uuid().v4().replaceAll('-', '')}'),
  ).create();

  /// Only expired publication stages are ours. Never follow a user-made link.
  Future<void> cleanupStaleBackupStages(Directory root, {DateTime? now}) async {
    if (!await root.exists()) return;
    final cutoff = (now ?? DateTime.now()).subtract(const Duration(days: 1));
    var scanned = 0;
    var removed = 0;
    await for (final entry in root.list(followLinks: false)) {
      if (++scanned > 1024 || removed >= 64) break;
      if (entry is! Directory ||
          !RegExp(
            r'^\.backup-stage-[a-f0-9]{32}$',
          ).hasMatch(p.basename(entry.path))) {
        continue;
      }
      if (!(await entry.stat()).modified.isBefore(cutoff)) continue;
      final children = await entry.list(followLinks: false).take(2).toList();
      if (children.length > 1 ||
          children.any(
            (child) =>
                child is! File ||
                !child.path.endsWith(BackupFileService.backupExtension),
          )) {
        continue;
      }
      await entry.delete(recursive: true);
      removed++;
    }
  }

  int get _diskArchiveLimit =>
      _archiveSizeLimitBytes == BackupFileService.maximumBackupSizeBytes
      ? BackupFileService.maximumDiskBackupSizeBytes
      : _archiveSizeLimitBytes;
  int get _diskExpandedLimit =>
      _expandedSizeLimitBytes == BackupFileService.maximumBackupSizeBytes
      ? BackupFileService.maximumDiskBackupSizeBytes
      : _expandedSizeLimitBytes;

  /// Stages sources separately, so changing a live source cannot change a ZIP
  /// after checksums have been promised in its manifest.
  Future<Map<String, BackupBlob>> stageSourceFiles(
    Map<String, File> sources,
    Directory directory, {
    void Function()? check,
    BackupProgressCallback? onProgress,
  }) async {
    final result = <String, BackupBlob>{};
    var total = 0;
    // Count capture attempts, including discarded duplicates, so no promised
    // file can ever be overwritten by a later capture in this stage.
    var nextStage = 0;
    final retained = <String, BackupBlob>{};
    for (final entry in sources.entries) {
      check?.call();
      // Verify every distinct source, but copy only retained unique content.
      // A duplicate never consumes the remaining archive budget or disk space.
      final observed = await BackupBlob.inspect(entry.value, check: check);
      var blob = retained[observed.digest];
      if (blob == null || blob.length != observed.length) {
        blob = await BackupBlob.capture(
          entry.value,
          File(p.join(directory.path, '${nextStage++}')),
          check: check,
          maximumBytes: _diskExpandedLimit - total,
        );
        // Capture can observe different bytes than inspection. Deduplicate by
        // the captured promise too, without replacing any already-owned blob.
        final existing = retained[blob.digest];
        if (existing != null) {
          await blob.file.delete();
          blob = existing;
        } else {
          retained[blob.digest] = blob;
          total += blob.length;
        }
      }
      result[entry.key] = blob;
      onProgress?.call(
        BackupProgress(
          stage: BackupStage.packingAttachments,
          progress: result.length / sources.length,
          processedItems: result.length,
          totalItems: sources.length,
        ),
      );
    }
    return result;
  }

  /// Stores file bytes without compression, as the existing writer does for
  /// attachments. This avoids the ZIP library's whole-entry compressor buffer.
  Future<File> createArchiveFile({
    required File target,
    required BackupManifest manifest,
    required Map<String, BackupBlob> files,
    required Map<String, dynamic> preferences,
    String encryptedApiKeys = '',
    void Function()? check,
    BackupProgressCallback? onProgress,
  }) async {
    await BackupBlob.writeStream(
      createArchiveStream(
        directory: target.parent,
        manifest: manifest,
        files: files,
        preferences: preferences,
        encryptedApiKeys: encryptedApiKeys,
        check: check,
        onProgress: onProgress,
      ),
      target,
      check: check,
    );
    return target;
  }

  Stream<List<int>> createArchiveStream({
    required Directory directory,
    required BackupManifest manifest,
    required Map<String, BackupBlob> files,
    required Map<String, dynamic> preferences,
    String encryptedApiKeys = '',
    void Function()? check,
    BackupProgressCallback? onProgress,
  }) async* {
    _verifyDiskInventory(
      DiskBackup(manifest, files, preferences, encryptedApiKeys),
    );
    await directory.create(recursive: true);
    final metadataDirectory = await directory.createTemp('zip-metadata-');
    try {
      final all = Map<String, BackupBlob>.of(files);
      for (final entry in {
        BackupFileService.manifestFileName: jsonEncode(manifest.toJson()),
        BackupFileService.preferencesFileName: jsonEncode(preferences),
        BackupFileService.apiKeysFileName: encryptedApiKeys,
      }.entries) {
        if (utf8.encode(entry.value).length > BackupBlob.maximumMetadataBytes) {
          throw const BackupException(
            'Backup metadata exceeds the supported size limit of '
            '8388608 bytes',
            BackupErrorType.sizeLimitExceeded,
          );
        }
        final file = File(p.join(metadataDirectory.path, entry.key));
        await file.writeAsString(entry.value, flush: true);
        all[entry.key] = await BackupBlob.inspect(file);
      }
      final names = <String>{};
      var expanded = 0;
      var total = 22;
      for (final entry in all.entries) {
        final name = BackupFileService._canonicalArchivePath(entry.key);
        BackupFileService._requireSupportedArchivePath(name);
        if (name != entry.key ||
            !names.add(name) ||
            names.length > BackupFileService._maxArchiveEntries ||
            utf8.encode(name).length > BackupFileService._maxEntryNameBytes) {
          throw const BackupException(
            'Cannot create backup: duplicate or invalid entry paths',
            BackupErrorType.corruptedBackup,
          );
        }
        expanded += entry.value.length;
        total += entry.value.length + 76 + 2 * utf8.encode(name).length;
      }
      if (total > _diskArchiveLimit || expanded > _diskExpandedLimit) {
        throw BackupException(
          'Backup contents exceed the supported size limit of '
          '${expanded > _diskExpandedLimit ? _diskExpandedLimit : _diskArchiveLimit} bytes',
          BackupErrorType.sizeLimitExceeded,
        );
      }
      final central = <Uint8List>[];
      var centralBytes = 0;
      try {
        var offset = 0;
        for (final entry in all.entries) {
          check?.call();
          var crc = 0;
          await for (final chunk in BackupBuffers.track(
            entry.value.file.openRead(),
          )) {
            check?.call();
            crc = getCrc32(chunk, crc);
          }
          final name = utf8.encode(entry.key);
          final local = Uint8List(30 + name.length);
          final h = ByteData.sublistView(local);
          h.setUint32(0, 0x04034b50, Endian.little);
          h.setUint16(4, 20, Endian.little);
          h.setUint16(6, BackupFileService._zipFlagUtf8, Endian.little);
          h.setUint32(14, crc, Endian.little);
          h.setUint32(18, entry.value.length, Endian.little);
          h.setUint32(22, entry.value.length, Endian.little);
          h.setUint16(26, name.length, Endian.little);
          local.setRange(30, local.length, name);
          yield local;
          var copied = 0;
          await for (final chunk in BackupBuffers.track(
            entry.value.file.openRead(),
          )) {
            check?.call();
            if (chunk.length > entry.value.length - copied) {
              throw const BackupException(
                'A backup source changed size while it was being read',
                BackupErrorType.corruptedBackup,
              );
            }
            yield chunk;
            copied += chunk.length;
          }
          if (copied != entry.value.length) {
            throw const BackupException(
              'A backup source changed size while it was being read',
              BackupErrorType.corruptedBackup,
            );
          }
          final directory = Uint8List(46 + name.length);
          final d = ByteData.sublistView(directory);
          d.setUint32(
            0,
            BackupFileService._centralDirectoryEntrySignature,
            Endian.little,
          );
          d.setUint16(4, 20, Endian.little);
          d.setUint16(6, 20, Endian.little);
          d.setUint16(8, BackupFileService._zipFlagUtf8, Endian.little);
          d.setUint32(16, crc, Endian.little);
          d.setUint32(20, copied, Endian.little);
          d.setUint32(24, copied, Endian.little);
          d.setUint16(28, name.length, Endian.little);
          d.setUint32(42, offset, Endian.little);
          directory.setRange(46, directory.length, name);
          central.add(directory);
          centralBytes += directory.length;
          BackupBuffers.acquire(directory.length);
          offset += local.length + copied;
          onProgress?.call(
            BackupProgress(
              stage: BackupStage.creatingArchive,
              progress: central.length / all.length,
              processedItems: central.length,
              totalItems: all.length,
            ),
          );
        }
        final centralStart = offset;
        for (final record in central) {
          yield record;
          offset += record.length;
        }
        final end = Uint8List(22);
        final e = ByteData.sublistView(end);
        e.setUint32(
          0,
          BackupFileService._endOfCentralDirectorySignature,
          Endian.little,
        );
        e.setUint16(8, central.length, Endian.little);
        e.setUint16(10, central.length, Endian.little);
        e.setUint32(12, offset - centralStart, Endian.little);
        e.setUint32(16, centralStart, Endian.little);
        yield end;
        check?.call();
      } finally {
        BackupBuffers.release(centralBytes);
      }
    } finally {
      await metadataDirectory.delete(recursive: true);
    }
  }

  /// Validates the whole directory before writing entries to an owned temp root.
  Future<DiskBackup> extractArchiveFile(
    File archive,
    Directory directory, {
    void Function()? check,
    BackupProgressCallback? onProgress,
  }) async {
    final input = InputFileStream(
      archive.path,
      bufferSize: BackupBuffers.chunkBytes,
    );
    final view = _ZipView(input);
    late List<_ZipEntryMetadata> entries;
    // The file view caches one chunk and preflight retains the EOCD tail.
    BackupBuffers.acquire(BackupBuffers.chunkBytes + 65557);
    try {
      entries = _preflightZip(
        view,
        archiveLimit: _diskArchiveLimit,
        expandedLimit: _diskExpandedLimit,
        entryLimit: _diskExpandedLimit,
      );
    } on BackupException {
      rethrow;
    } catch (error) {
      throw BackupFileService._corruptedArchive(error);
    } finally {
      BackupBuffers.release(BackupBuffers.chunkBytes + 65557);
      await input.close();
    }
    await BackupStorageCapacity.require(
      directory,
      2 * entries.fold<int>(0, (sum, entry) => sum + entry.uncompressedSize),
    );
    final files = <String, BackupBlob>{};
    try {
      for (final entry in entries) {
        check?.call();
        final handle = await archive.open();
        late int start;
        try {
          await handle.setPosition(entry.localOffset);
          final bytes = await handle.read(30);
          if (bytes.length != 30) {
            throw const FormatException('Missing ZIP entry');
          }
          final local = ByteData.sublistView(bytes);
          final nameLength = local.getUint16(26, Endian.little);
          final extraLength = local.getUint16(28, Endian.little);
          final name = await handle.read(nameLength);
          start = entry.localOffset + 30 + nameLength + extraLength;
          if (local.getUint32(0, Endian.little) != 0x04034b50 ||
              name.length != nameLength ||
              nameLength > BackupFileService._maxEntryNameBytes ||
              BackupFileService._canonicalArchivePath(
                    (entry.flags & BackupFileService._zipFlagUtf8) != 0
                        ? utf8.decode(name)
                        : latin1.decode(name),
                  ) !=
                  entry.name ||
              local.getUint16(6, Endian.little) != entry.flags ||
              local.getUint16(8, Endian.little) != entry.method ||
              start + entry.compressedSize > entry.directoryOffset ||
              (entry.flags & 8) == 0 &&
                  (local.getUint32(14, Endian.little) != entry.crc32 ||
                      local.getUint32(18, Endian.little) !=
                          entry.compressedSize ||
                      local.getUint32(22, Endian.little) !=
                          entry.uncompressedSize)) {
            throw const FormatException('ZIP entry metadata mismatch');
          }
        } finally {
          await handle.close();
        }
        Stream<List<int>> bytes = archive.openRead(
          start,
          start + entry.compressedSize,
        );
        if (entry.method == 8) {
          // Deflate can expand one compressed chunk a thousandfold. Feed its
          // native decoder at most 1 KiB, including for untrusted old archives.
          bytes = io.ZLibDecoder(raw: true).bind(_deflateInput(bytes));
        }
        var crc = 0;
        Stream<List<int>> verified() async* {
          await for (final chunk in bytes) {
            check?.call();
            crc = getCrc32(chunk, crc);
            yield chunk;
          }
          if (crc != entry.crc32) {
            throw const FormatException('ZIP checksum mismatch');
          }
        }

        final file = File(p.join(directory.path, '${files.length}'));
        await BackupBlob.writeStream(
          verified(),
          file,
          expectedBytes: entry.uncompressedSize,
          maximumBytes: entry.uncompressedSize,
          check: check,
        );
        files[entry.name] = await BackupBlob.inspect(file, check: check);
        onProgress?.call(
          BackupProgress(
            stage: BackupStage.extractingArchive,
            progress: files.length / entries.length,
            processedItems: files.length,
            totalItems: entries.length,
          ),
        );
      }
      final manifestFile = files[BackupFileService.manifestFileName];
      if (manifestFile == null ||
          !files.containsKey(BackupFileService.databaseFileName)) {
        throw const FormatException('Missing backup manifest or database');
      }
      final manifest = await manifestFile.readMetadata(
        (bytes) => BackupManifest.fromJson(
          jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
        ),
      );
      _requireSupportedManifestVersion(manifest);
      final preferenceFile = files[BackupFileService.preferencesFileName];
      final preferences = preferenceFile == null
          ? <String, dynamic>{}
          : await preferenceFile.readMetadata(
              (bytes) => jsonDecode(utf8.decode(bytes)) as Map<String, dynamic>,
            );
      final apiKeys = files[BackupFileService.apiKeysFileName];
      final backup = DiskBackup(
        manifest,
        files,
        preferences,
        apiKeys == null ? null : await apiKeys.readMetadata(utf8.decode),
      );
      _verifyDiskInventory(backup);
      return backup;
    } on BackupException {
      rethrow;
    } catch (error) {
      if (BackupStorageCapacity.isOutOfSpace(error)) {
        throw BackupException(
          'Not enough storage to extract backup',
          BackupErrorType.insufficientStorage,
          error,
        );
      }
      throw BackupFileService._corruptedArchive(error);
    }
  }

  void _verifyDiskInventory(DiskBackup backup) {
    void require(bool valid) {
      if (!valid) {
        throw const BackupException(
          'Backup archive promise mismatch',
          BackupErrorType.checksumMismatch,
        );
      }
    }

    _requireChecksumFiles(backup.manifest, {
      for (final name in backup.files.keys)
        name == BackupFileService.databaseFileName ? 'database' : name,
    });
    for (final entry in backup.manifest.checksums.entries) {
      final name = entry.key == 'database'
          ? BackupFileService.databaseFileName
          : entry.key;
      final file = backup.files[name];
      if (file != null) require('sha256:${file.digest}' == entry.value);
    }
    final agents = backup.agentFiles;
    require(agents.length == backup.manifest.agentFileHashes.length);
    for (final entry in backup.manifest.agentFileHashes.entries) {
      require(
        RegExp(r'^(workspace|revision)-[1-9][0-9]*$').hasMatch(entry.key) &&
            agents[entry.key]?.digest == entry.value,
      );
    }
    final media = backup.hermesMedia;
    require(media.length == backup.manifest.hermesMedia.length);
    for (final entry in backup.manifest.hermesMedia) {
      require(
        media['${entry.assetId}.uhb']?.digest == entry.encryptedSha256 &&
            media['${entry.assetId}.uhb']?.length == entry.encryptedSize,
      );
    }
    final workspace = backup.workspaceFiles;
    final expected = <String>{};
    for (final entry in backup.manifest.workspaceFiles.values) {
      if (entry.digest == null) continue;
      expected.add(entry.digest!);
      require(
        workspace[entry.digest]?.length == entry.size &&
            workspace[entry.digest]?.digest == entry.digest,
      );
    }
    require(
      expected.length == workspace.length &&
          expected.containsAll(workspace.keys),
    );
    require(backup.manifest.version >= 5 || workspace.isEmpty);
    require(backup.manifest.version >= 4 || agents.isEmpty);
  }
}

Stream<List<int>> _deflateInput(Stream<List<int>> source) async* {
  await for (final chunk in BackupBuffers.track(source)) {
    for (var offset = 0; offset < chunk.length; offset += 1024) {
      final end = offset + 1024 < chunk.length ? offset + 1024 : chunk.length;
      yield chunk is Uint8List
          ? Uint8List.sublistView(chunk, offset, end)
          : chunk.sublist(offset, end);
    }
  }
}
