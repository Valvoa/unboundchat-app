// SPDX-License-Identifier: MIT
part of 'backup_service_test.dart';

final class _WorkspaceEnospcOverrides extends IOOverrides {
  var failures = 0;

  @override
  File createFile(String path) {
    final file = super.createFile(path);
    if (p.split(path).contains('workspace_v2') &&
        p.split(path).any((part) => part.startsWith('preflight-'))) {
      return _WorkspaceEnospcFile(file, () => failures++);
    }
    return file;
  }
}

final class _WorkspaceEnospcFile extends NativeFileDelegate {
  _WorkspaceEnospcFile(this.file, this.onFailure) : super(file);
  final File file;
  final void Function() onFailure;

  @override
  String get path => file.path;

  @override
  Directory get parent => file.parent;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) async {
    onFailure();
    throw FileSystemException(
      'Simulated workspace staging ENOSPC',
      path,
      const OSError('No space left on device', 28),
    );
  }
}

void _registerWorkspaceDiskFullTest({
  required AppDatabase Function() database,
  required BackupService Function() backup,
  required Directory Function() temporaryRoot,
  required Future<void> Function(
    Directory,
    LocalDataIdentity,
    void Function(BackupRestoreCrashPoint)?,
  )
  destination,
  required DriftWorkspaceFileStore Function(AppDatabase, WorkspaceStoragePaths)
  store,
}) {
  test(
    'portable workspace staging ENOSPC preserves originals and permits retry',
    () async {
      const scope = WorkspaceScopeBinding();
      final path = WorkspacePath.parse('/home/portable.txt');
      final source = WorkspaceStoragePaths(
        (await WorkspaceStoragePaths.forIdentity(
          database().localDataIdentity,
        )).root,
      );
      final sourceApp = await AppDirectories.getAppDataDirectory();
      await insertTestConversation(database(), title: 'source database');
      await store(
        database(),
        source,
      ).writeText(scope, path, 'source bytes', actor: WorkspaceActor.user);
      final sourceUuid =
          (await database()
                  .customSelect('SELECT file_uuid FROM workspace_files')
                  .getSingle())
              .read<String>('file_uuid');
      final created = await backup().createBackup(
        customPath: temporaryRoot().path,
        options: const BackupOptions(
          includeApiKeys: false,
          includeSettings: false,
        ),
      );
      expect(created.success, isTrue, reason: created.error);

      final device = Directory(p.join(temporaryRoot().path, 'enospc-device'));
      const identity = LocalDataIdentity.guest();
      await destination(device, identity, null);
      final target = WorkspaceStoragePaths(
        (await WorkspaceStoragePaths.forIdentity(identity)).root,
      );
      await insertTestConversation(database(), title: 'original database');
      await store(
        database(),
        target,
      ).writeText(scope, path, 'original bytes', actor: WorkspaceActor.user);
      final attachments = await AppDirectories.getAttachmentsDirectory(
        identity: identity,
      );
      final unrelated = File(p.join(attachments.path, 'unrelated.bin'));
      await unrelated.writeAsBytes([7, 8, 9]);
      await sourceApp.delete(recursive: true);

      final injected = _WorkspaceEnospcOverrides();
      final failed = await IOOverrides.runWithIOOverrides(
        () => backup().restoreFromFile(filePath: created.filePath!),
        injected,
      );
      expect(injected.failures, 1);
      expect(failed.success, isFalse);
      expect(failed.errorType, BackupErrorType.insufficientStorage);
      expect(
        (await database()
                .customSelect('SELECT title FROM conversations')
                .getSingle())
            .read<String>('title'),
        'original database',
      );
      expect(
        utf8.decode(await store(database(), target).readBytes(scope, path)),
        'original bytes',
      );
      expect(await unrelated.readAsBytes(), [7, 8, 9]);
      final candidateBytes = Directory(p.join(target.root.path, sourceUuid));
      expect(
        await candidateBytes.exists()
            ? candidateBytes.listSync(recursive: true).whereType<File>()
            : <File>[],
        isEmpty,
      );
      expect(
        target.root
            .listSync(recursive: true)
            .whereType<Directory>()
            .where(
              (directory) =>
                  p.basename(directory.path).startsWith('.restore-stage-'),
            ),
        isEmpty,
      );

      final retried = await backup().restoreFromFile(
        filePath: created.filePath!,
      );
      expect(retried.success, isTrue, reason: retried.error);
      await destination(device, identity, null);
      await backup().recoverPendingRestore();
      expect(
        (await database()
                .customSelect('SELECT title FROM conversations')
                .getSingle())
            .read<String>('title'),
        'source database',
      );
      expect(
        utf8.decode(await store(database(), target).readBytes(scope, path)),
        'source bytes',
      );
      expect(await unrelated.readAsBytes(), [7, 8, 9]);
    },
  );
}
