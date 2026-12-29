// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

// A real partial file is written before injecting OS errno 28. No disk filling.
final class _RestoreWriteOverrides extends IOOverrides {
  _RestoreWriteOverrides(this.phase, {this.hold = false, this.afterWrite});
  final String phase;
  final bool hold;
  final void Function()? afterWrite;
  final written = Completer<void>();
  final resume = Completer<void>();
  File? file;
  var failures = 0;
  // Forward real native node classification. Async default IOOverrides type
  // lookup differs from native sync classification on this SDK under wrappers.
  @override
  Future<FileSystemEntityType> fseGetType(
    String path,
    bool followLinks,
  ) async => super.fseGetTypeSync(path, followLinks);

  @override
  File createFile(String path) {
    final native = super.createFile(path);
    final parts = p.split(path);
    final match = phase == 'install'
        ? parts.any(
                (part) =>
                    RegExp(r'^install-[0-9]+-[0-9]+-[0-9]+$').hasMatch(part),
              ) &&
              p.basename(path) == 'database.sqlite'
        : parts.contains('workspace_v2') &&
              parts.any((part) => part.startsWith('preflight-'));
    return match ? _RestoreWriteFile(native, this) : native;
  }
}

final class _RestoreWriteFile extends Fake implements File {
  _RestoreWriteFile(this.file, this.owner);
  final File file;
  final _RestoreWriteOverrides owner;
  @override
  String get path => file.path;
  @override
  Directory get parent => file.parent;
  @override
  File get absolute => file.absolute;
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<int> length() => file.length();
  @override
  Future<String> resolveSymbolicLinks() => file.resolveSymbolicLinks();
  @override
  Future<FileStat> stat() => file.stat();
  @override
  Stream<List<int>> openRead([int? start, int? end]) =>
      file.openRead(start, end);
  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();
  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async =>
      mode == FileMode.write
      ? _RestoreWriteHandle(await file.open(mode: mode), file, owner)
      : file.open(mode: mode);
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  Future<File> copy(String path) => file.copy(path);
}

final class _RestoreWriteHandle extends NativeRandomAccessFileDelegate {
  _RestoreWriteHandle(super.native, this.file, this.owner);
  final File file;
  final _RestoreWriteOverrides owner;
  bool wrote = false;
  @override
  Future<RandomAccessFile> writeFrom(
    List<int> bytes, [
    int start = 0,
    int? end,
  ]) async {
    if (wrote) return native.writeFrom(bytes, start, end);
    wrote = true;
    owner.failures++;
    owner.file = file;
    await native.writeFrom(
      bytes,
      start,
      owner.hold || owner.afterWrite != null ? end : start + 16,
    );
    owner.afterWrite?.call();
    if (!owner.written.isCompleted) owner.written.complete();
    if (owner.hold) {
      await owner.resume.future;
      return this;
    }
    if (owner.afterWrite != null) return this;
    throw FileSystemException(
      'Simulated partial candidate write ENOSPC',
      file.path,
      const OSError('No space left on device', 28),
    );
  }
}

final class _RestoreCleanupOverrides extends IOOverrides {
  _RestoreCleanupOverrides(
    this.path, {
    this.wait,
    this.started,
    this.beforeDelete,
  });
  final String path;
  final Future<void>? wait;
  final Completer<void>? started;
  final Future<void> Function()? beforeDelete;
  @override
  Directory createDirectory(String candidate) {
    final directory = super.createDirectory(candidate);
    return p.equals(candidate, path)
        ? _RestoreCleanupDirectory(directory, this)
        : directory;
  }
}

final class _RestoreCleanupDirectory extends Fake implements Directory {
  _RestoreCleanupDirectory(this.directory, this.owner);
  final Directory directory;
  final _RestoreCleanupOverrides owner;
  @override
  String get path => directory.path;
  @override
  Future<bool> exists() => directory.exists();
  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    if (owner.wait != null) {
      await owner.beforeDelete?.call();
      owner.started!.complete();
      await owner.wait;
      return directory.delete(recursive: recursive);
    }
    throw FileSystemException(
      'simulated startup plaintext cleanup refusal',
      path,
    );
  }
}

void _registerInstallPlaintextFaultTests({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required SecureStorageService Function() secure,
  required Future<String> Function() fixture,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
  required void Function(
    void Function(BackupRestoreCrashPoint)?,
    Future<void> Function(Directory)?,
  )
  configure,
  required void Function(LocalDataIdentity) setIdentity,
}) {
  for (final fault in ['partial-write', 'freshness', 'cleanup-refusal']) {
    test(
      'installation plaintext lifetime covers $fault before database replacement',
      () async {
        final archive = await fixture();
        final device = Directory(
          p.join(temporaryRoot().path, 'install-fault-device'),
        );
        await destination(device, const LocalDataIdentity.guest(), null);
        await insertTestConversation(database(), title: 'original database');
        final attachments = await AppDirectories.getAttachmentsDirectory(
          identity: database().localDataIdentity,
        );
        final unrelated = File(p.join(attachments.path, 'unrelated.txt'));
        await unrelated.writeAsString('original unrelated');
        configure(
          null,
          fault == 'cleanup-refusal'
              ? (directory) async {
                  if (p.basename(directory.path).startsWith('install-')) {
                    throw const FileSystemException(
                      'simulated installation cleanup refusal',
                    );
                  }
                  await directory.delete(recursive: true);
                }
              : null,
        );
        final injected = _RestoreWriteOverrides(
          'install',
          afterWrite: fault == 'freshness'
              ? () => setIdentity(
                  LocalDataIdentity.authenticated('different-owner'),
                )
              : null,
        );
        final failed = await IOOverrides.runWithIOOverrides(
          () => backup().restoreFromFile(filePath: archive),
          injected,
        );
        expect(injected.failures, 1);
        expect(failed.success, isFalse);
        setIdentity(const LocalDataIdentity.guest());
        expect(
          (await database()
                  .customSelect('SELECT title FROM conversations')
                  .getSingle())
              .read<String>('title'),
          'original database',
        );
        expect(await unrelated.readAsString(), 'original unrelated');
        final partition = Directory(
          p.join(device.path, 'tmp', 'unboundchat_backup', 'guest'),
        );
        final installation = partition.existsSync()
            ? partition
                  .listSync(recursive: true)
                  .whereType<File>()
                  .where(
                    (file) => p
                        .split(file.path)
                        .any((part) => part.startsWith('install-')),
                  )
                  .toList()
            : <File>[];
        if (fault == 'cleanup-refusal') {
          expect(failed.error, contains('could not be removed securely'));
          expect(installation, hasLength(1));
          expect(await installation.single.length(), 16);
          expect(
            await secure().readPendingBackupRestoreTransaction(),
            isNotNull,
          );
        } else {
          expect(installation, isEmpty);
        }
        configure(null, null);
        await backup().recoverPendingRestore();
        expect(await partition.exists(), isFalse);
        expect(await secure().readPendingBackupRestoreTransaction(), isNull);
        final retried = await backup().restoreFromFile(filePath: archive);
        expect(retried.success, isTrue, reason: retried.error);
        expect(await unrelated.readAsString(), 'original unrelated');
      },
    );
  }
}
