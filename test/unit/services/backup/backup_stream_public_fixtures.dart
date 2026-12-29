// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

const _streamFixturePassphrase = 'synthetic-passphrase';

final class _StageCleanupFault extends IOOverrides {
  final IOOverrides? previous = IOOverrides.current;
  @override
  Directory createDirectory(String path) {
    final native =
        previous?.createDirectory(path) ?? super.createDirectory(path);
    return RegExp(r'^\.backup-stage-[a-f0-9]{32}$').hasMatch(p.basename(path))
        ? _StageCleanupDirectory(native)
        : native;
  }
}

final class _StageCleanupDirectory extends Fake implements Directory {
  _StageCleanupDirectory(this.native);
  final Directory native;
  @override
  String get path => native.path;
  @override
  Future<bool> exists() => native.exists();
  @override
  Future<Directory> create({bool recursive = false}) async {
    await native.create(recursive: recursive);
    return this;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async =>
      throw const FileSystemException(
        'injected publication stage cleanup failure',
      );
}

final class _StaleStageSweepFault extends IOOverrides {
  _StaleStageSweepFault(this.root);
  final _StaleStageSweepRoot root;
  final IOOverrides? previous = IOOverrides.current;
  @override
  Directory createDirectory(String path) => path == root.path
      ? root
      : previous?.createDirectory(path) ?? super.createDirectory(path);
}

final class _StaleStageSweepRoot extends Fake implements Directory {
  _StaleStageSweepRoot(this.native, this.stalePath);
  final Directory native;
  final String stalePath;
  var deleteAttempts = 0;
  @override
  String get path => native.path;
  @override
  Future<bool> exists() => native.exists();
  @override
  bool existsSync() => native.existsSync();
  @override
  void createSync({bool recursive = false}) =>
      native.createSync(recursive: recursive);
  @override
  Future<Directory> create({bool recursive = false}) async {
    await native.create(recursive: recursive);
    return this;
  }

  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => native
      .list(recursive: recursive, followLinks: followLinks)
      .map(
        (entry) => entry.path == stalePath && entry is Directory
            ? _UndeletableStaleStage(entry, this)
            : entry,
      );
}

final class _UndeletableStaleStage extends Fake implements Directory {
  _UndeletableStaleStage(this.native, this.root);
  final Directory native;
  final _StaleStageSweepRoot root;
  @override
  String get path => native.path;
  @override
  Future<FileStat> stat() async => _ExpiredStageStat();
  @override
  Stream<FileSystemEntity> list({
    bool recursive = false,
    bool followLinks = true,
  }) => native.list(recursive: recursive, followLinks: followLinks);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    root.deleteAttempts++;
    throw FileSystemException('stale stage deletion refused', path);
  }
}

final class _ExpiredStageStat extends Fake implements FileStat {
  @override
  DateTime get modified => DateTime.utc(2000);
}

void _registerLargePublicBackupTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
}) {
  test('export survives an undeletable stale publication stage', () async {
    final root = temporaryRoot();
    final stale = await Directory(
      p.join(root.path, '.backup-stage-${'a' * 32}'),
    ).create();
    final envelope = File(p.join(stale.path, 'old.unboundbackup'));
    await envelope.writeAsString('retained ciphertext');
    final sweep = _StaleStageSweepRoot(root, stale.path);
    final fault = _StaleStageSweepFault(sweep);
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final result = await BackupRunLedger().runManualExclusive(
      const LocalDataIdentity.guest(),
      () => IOOverrides.runZoned(
        () => backup().createBackup(
          customPath: root.path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
            includeAttachments: false,
          ),
        ),
        createDirectory: fault.createDirectory,
      ),
    );
    expect(sweep.deleteAttempts, 1);
    expect(result.success, isTrue, reason: result.error);
    expect(await File(result.filePath!).exists(), isTrue);
    expect(await envelope.readAsString(), 'retained ciphertext');
    expect(
      lines.where((line) => line.contains('backup.local_cleanup.degraded')),
      contains(contains('reason=publication_stage')),
    );
    expect(lines.join('\n'), isNot(contains(stale.path)));
    expect(lines.join('\n'), isNot(contains('retained ciphertext')));
  });

  test('S4 published export survives stage cleanup failure', () async {
    final lines = <String>[];
    AppLogger.instance.installSessionSink(lines.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final material = await BackupEncryptionService()
        .createKeyMaterialFromPassphrase('cleanup-key');
    final result = await BackupRunLedger().runManualExclusive(
      const LocalDataIdentity.guest(),
      () => IOOverrides.runZoned(
        () => backup().createBackup(
          customPath: temporaryRoot().path,
          keyMaterial: material,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
          ),
        ),
        createDirectory: _StageCleanupFault().createDirectory,
      ),
    );
    expect(result.success, isTrue, reason: result.error);
    expect(await File(result.filePath!).exists(), isTrue);
    expect(
      lines.any((line) => line.contains('reason=publication_stage')),
      isTrue,
    );
    expect(
      temporaryRoot().listSync().whereType<Directory>().where(
        (dir) => p.basename(dir.path).startsWith('.backup-stage-'),
      ),
      hasLength(1),
    );
  });

  test(
    'S4 public mid-export cancellation joins plaintext and publication cleanup',
    () async {
      final conversation = await insertTestConversation(
        database(),
        title: 'cancel source',
      );
      final message = await insertTestMessage(
        database(),
        conversationId: conversation.id,
      );
      final attachments = await AppDirectories.getAttachmentsDirectory(
        identity: database().localDataIdentity,
      );
      final source = File(p.join(attachments.path, 'cancel.bin'));
      final handle = await source.open(mode: FileMode.write);
      try {
        await handle.truncate(64 * 1024 * 1024);
      } finally {
        await handle.close();
      }
      await database().customStatement(
        "INSERT INTO attachments (message_id,file_path,file_name,type,file_size) VALUES (?,?,?,'document',?)",
        [message.id, source.path, 'cancel.bin', 64 * 1024 * 1024],
      );
      final material = await BackupEncryptionService()
          .createKeyMaterialFromPassphrase('cancel-key');
      final token = BackupCancellationToken();
      Timer? timer;
      final result = await backup().createBackup(
        customPath: temporaryRoot().path,
        keyMaterial: material,
        cancellationToken: token,
        onProgress: (progress) {
          if (progress.stage == BackupStage.encrypting) {
            timer = Timer(const Duration(milliseconds: 50), token.cancel);
          }
        },
      );
      timer?.cancel();
      expect(token.isCancellationRequested, isTrue);
      expect(result.errorType, BackupErrorType.cancelled, reason: result.error);
      expect(await source.length(), 64 * 1024 * 1024);
      expect(
        (await database().select(database().conversations).get()).single.id,
        conversation.id,
      );
      final leftovers = temporaryRoot()
          .listSync(recursive: true)
          .whereType<Directory>()
          .where(
            (dir) =>
                p.basename(dir.path).startsWith('capture-') ||
                p.basename(dir.path).startsWith('.backup-stage-'),
          );
      expect(leftovers, isEmpty);
    },
  );

  test(
    'S4 public encrypted 320 MiB backup restores with bounded payload buffers',
    () async {
      final conversation = await insertTestConversation(
        database(),
        title: 'large source',
      );
      final message = await insertTestMessage(
        database(),
        conversationId: conversation.id,
      );
      final attachmentRoot = await AppDirectories.getAttachmentsDirectory(
        identity: database().localDataIdentity,
      );
      final source = File(p.join(attachmentRoot.path, 'large.bin'));
      final writer = await source.open(mode: FileMode.write);
      final bytes = Uint8List(BackupBuffers.chunkBytes);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i % 251;
      }
      try {
        for (var i = 0; i < 5120; i++) {
          await writer.writeFrom(bytes);
        }
      } finally {
        await writer.close();
      }
      final expectedHash = (await sha256.bind(source.openRead()).first)
          .toString();
      await database().customStatement(
        "INSERT INTO attachments (message_id,file_path,file_name,type,file_size) VALUES (?,?,?,'document',?)",
        [message.id, source.path, 'large.bin', 320 * 1024 * 1024],
      );
      BackupBuffers.reset();
      final material = await BackupEncryptionService()
          .createKeyMaterialFromPassphrase(_streamFixturePassphrase);
      final result = await backup().createBackup(
        customPath: temporaryRoot().path,
        keyMaterial: material,
        options: const BackupOptions(
          includeApiKeys: false,
          includeSettings: false,
        ),
      );
      expect(result.success, isTrue, reason: result.error);
      expect(
        await File(result.filePath!).length(),
        greaterThan(320 * 1024 * 1024),
      );
      final target = Directory(
        p.join(temporaryRoot().path, 'large-destination'),
      );
      await destination(target, const LocalDataIdentity.guest(), null);
      final prior = await insertTestConversation(
        database(),
        title: 'prior database',
      );
      final unrelated = File(
        p.join(
          (await AppDirectories.getAttachmentsDirectory(
            identity: database().localDataIdentity,
          )).path,
          'keep',
        ),
      );
      await unrelated.writeAsString('keep');
      final stop = RestoreCancellationToken();
      final cancelled = await backup().restoreFromFile(
        filePath: result.filePath!,
        securityKey: _streamFixturePassphrase,
        cancellationToken: stop,
        onProgress: (progress) {
          if (progress.stage == BackupStage.extractingArchive &&
              (progress.processedItems ?? 0) > 0) {
            stop.cancel();
          }
        },
      );
      expect(cancelled.errorType, BackupErrorType.cancelled);
      expect(
        (await database().select(database().conversations).get()).single.id,
        prior.id,
      );
      expect(await unrelated.readAsString(), 'keep');
      final restored = await backup().restoreFromFile(
        filePath: result.filePath!,
        securityKey: _streamFixturePassphrase,
      );
      expect(restored.success, isTrue, reason: restored.error);
      await destination(target, const LocalDataIdentity.guest(), null);
      final row = await database()
          .customSelect('SELECT file_path,file_size FROM attachments')
          .getSingle();
      final file = File(row.read<String>('file_path'));
      expect(await file.length(), 320 * 1024 * 1024);
      expect(
        (await sha256.bind(file.openRead()).first).toString(),
        expectedHash,
      );
      expect(await unrelated.readAsString(), 'keep');
      expect(BackupBuffers.bufferedBytes, 0);
      stdout.writeln(
        'S4 320 MiB public export/restore peak payload buffer bytes: '
        '${BackupBuffers.peakBufferedBytes}',
      );
      expect(BackupBuffers.peakBufferedBytes, lessThan(4 * 1024 * 1024));
      // Only journal-owned plaintext may outlive an interrupted operation.
      final temp = Directory(
        p.join(target.path, 'tmp', 'unboundchat_backup', 'guest'),
      );
      expect(
        temp.existsSync()
            ? temp.listSync(recursive: true).whereType<File>()
            : <File>[],
        isEmpty,
      );
    },
    timeout: const Timeout(Duration(minutes: 10)),
  );
}
