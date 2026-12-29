// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:mocktail/mocktail.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/backup/cloud_providers/local_file_provider.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/native_file_delegate.dart';

/// Records whether a trusted-interaction window was open at the moment the
/// platform picker ran. App lock reads the pause caused by an unguarded picker
/// as the user backgrounding the app and demands a fingerprint on return
/// (chatapp-0utd).
final class _RecordingRunner implements TrustedPlatformInteractionRunner {
  int openWindows = 0;
  int startedInteractions = 0;

  @override
  Future<T> runTrustedPlatformInteraction<T>(
    Future<T> Function() action,
  ) async {
    openWindows++;
    startedInteractions++;
    try {
      return await action();
    } finally {
      openWindows--;
    }
  }
}

final class _ObservingFilePicker extends FilePickerPlatform {
  _ObservingFilePicker(this.runner, {this.savePath});

  final _RecordingRunner runner;
  final String? savePath;

  FilePickerResult? selection;
  Exception? pickFailure;
  bool? pickFilesSawOpenWindow;
  bool? saveFileSawOpenWindow;
  Uint8List? savedBytes;

  @override
  Future<FilePickerResult?> pickFiles({
    String? dialogTitle,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Function(FilePickerStatus)? onFileLoading,
    int compressionQuality = 0,
    bool allowMultiple = false,
    bool withData = false,
    bool withReadStream = false,
    bool lockParentWindow = false,
    bool readSequential = false,
    bool cancelUploadOnWindowBlur = true,
  }) async {
    pickFilesSawOpenWindow = runner.openWindows > 0;
    if (pickFailure case final failure?) throw failure;
    return selection;
  }

  @override
  Future<String?> saveFile({
    String? dialogTitle,
    String? fileName,
    String? initialDirectory,
    FileType type = FileType.any,
    List<String>? allowedExtensions,
    Uint8List? bytes,
    bool lockParentWindow = false,
  }) async {
    savedBytes = bytes;
    saveFileSawOpenWindow = runner.openWindows > 0;
    return savePath;
  }
}

final class _TestBackupFileService extends BackupFileService {
  _TestBackupFileService(this.directory);
  final Directory directory;

  @override
  Future<Directory> getBackupDirectory({String? customPath}) async => directory;
}

final class _TemporaryPaths extends PathProviderPlatform {
  _TemporaryPaths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

final class _ExactGrantFile extends NativeFileDelegate {
  _ExactGrantFile(super.native);
  @override
  Directory get parent => throw const FileSystemException('parent forbidden');
}

final class _FailingSource extends NativeFileDelegate {
  _FailingSource(super.native);
  var reads = 0;
  @override
  Stream<List<int>> openRead([int? start, int? end]) async* {
    reads++;
    yield* native.openRead(start, end);
    if (reads == 2) throw const FileSystemException('injected read failure');
  }
}

class _BackupService extends Mock implements BackupService {}

class _MockDirectory extends Mock implements Directory {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _RecordingRunner runner;
  late _ObservingFilePicker picker;

  setUp(() {
    final original = FilePickerPlatform.instance;
    addTearDown(() => FilePickerPlatform.instance = original);
    runner = _RecordingRunner();
    picker = _ObservingFilePicker(
      runner,
      savePath: '/tmp/backup.unboundbackup',
    );
    FilePickerPlatform.instance = picker;
  });

  test('importBackupFile opens the picker inside the trusted window', () async {
    final provider = LocalFileProvider(platformInteractions: runner);

    final imported = await provider.importBackupFile();

    expect(imported, isNull);
    expect(picker.pickFilesSawOpenWindow, isTrue);
    expect(runner.startedInteractions, 1);
    expect(runner.openWindows, 0);
  });

  const maximumSize = BackupFileService.maximumDiskBackupSizeBytes;
  for (final (name, filename, size, code) in [
    (
      'picker rejects a declared size above the backup limit',
      'picked.unboundbackup',
      maximumSize + 1,
      AppErrorCode.backupSizeLimitExceeded,
    ),
    (
      'picker rejects an invalid suffix before checking the size limit',
      'picked.zip',
      maximumSize + 1,
      AppErrorCode.backupCorrupted,
    ),
    (
      'picker classifies negative backup metadata as corruption',
      'picked.unboundbackup',
      -1,
      AppErrorCode.backupCorrupted,
    ),
    (
      'picker checks source availability at the inclusive backup size limit',
      'picked.unboundbackup',
      maximumSize,
      AppErrorCode.backupFileAccessDenied,
    ),
  ]) {
    test(name, () async {
      picker.selection = FilePickerResult([
        PlatformFile(name: filename, size: size),
      ]);

      await expectLater(
        LocalFileProvider(platformInteractions: runner).importBackupFile(),
        throwsA(
          isA<BackupException>().having((e) => e.errorCode, 'code', code),
        ),
      );
    });
  }

  test('picker wraps platform invocation failures as file access', () async {
    const failure = FileSystemException('synthetic picker failure');
    picker.pickFailure = failure;

    await expectLater(
      LocalFileProvider(platformInteractions: runner).importBackupFile(),
      throwsA(
        isA<BackupException>()
            .having(
              (e) => e.errorCode,
              'code',
              AppErrorCode.backupFileAccessDenied,
            )
            .having((e) => e.originalError, 'original error', same(failure)),
      ),
    );
  });

  test(
    'saveBackupToSelectedLocation saves inside the trusted window',
    () async {
      final provider = LocalFileProvider(platformInteractions: runner);

      final path = await provider.saveBackupToSelectedLocation(
        data: Uint8List.fromList(const [1, 2, 3]),
        suggestedFileName: 'backup.unboundbackup',
      );

      expect(path, '/tmp/backup.unboundbackup');
      expect(picker.saveFileSawOpenWindow, isTrue);
      expect(runner.startedInteractions, 1);
      expect(runner.openWindows, 0);
    },
  );

  test(
    'Save as streams a 320 MiB source through an owned sibling partial',
    () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('save-');
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/source');
      final handle = await source.open(mode: FileMode.write);
      try {
        await handle.truncate(320 * 1024 * 1024);
      } finally {
        await handle.close();
      }
      final target = File('${root.path}/saved.unboundbackup');
      picker = _ObservingFilePicker(runner, savePath: target.path);
      FilePickerPlatform.instance = picker;
      BackupBuffers.reset();
      final path = await LocalFileProvider(platformInteractions: runner)
          .saveBackupFileToSelectedLocation(
            source: source,
            suggestedFileName: 'saved.unboundbackup',
          );
      expect(path, target.path);
      expect(picker.savedBytes, isNull);
      expect(picker.saveFileSawOpenWindow, isTrue);
      expect(await target.length(), 320 * 1024 * 1024);
      expect(
        (await BackupBlob.inspect(target)).digest,
        (await BackupBlob.inspect(source)).digest,
      );
      expect(File('${target.path}.partial').existsSync(), isFalse);
      expect(BackupBuffers.peakBufferedBytes, lessThanOrEqualTo(65536));
      expect(BackupBuffers.bufferedBytes, 0);
    },
    // Real 320 MiB copying and complete SHA-256 passes are throughput fixtures,
    // not latency claims. Coverage on the VM exceeds the default 30 seconds.
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'Save as succeeds without taking an older partial from another run',
    () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('save-owned-');
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/source')..writeAsBytesSync([1]);
      final target = File('${root.path}/saved')..writeAsBytesSync([2]);
      final partial = File('${target.path}.partial')..writeAsBytesSync([3]);
      FilePickerPlatform.instance = _ObservingFilePicker(
        runner,
        savePath: target.path,
      );
      expect(
        await LocalFileProvider().saveBackupFileToSelectedLocation(
          source: source,
          suggestedFileName: 'saved',
        ),
        target.path,
      );
      expect(await target.readAsBytes(), [1]);
      expect(await partial.readAsBytes(), [3]);
    },
  );

  test(
    'Save as sweeps only stale owned siblings without following links',
    () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('save-stale-');
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/source')..writeAsBytesSync([1, 2, 3]);
      final target = File('${root.path}/saved.unboundbackup')
        ..writeAsBytesSync([9]);
      final stale = File(
        '${root.path}/old.partial-11111111111141118111111111111111',
      )..writeAsBytesSync([4]);
      final young = File(
        '${target.path}.partial-22222222222242228222222222222222',
      )..writeAsBytesSync([5]);
      final foreign = File('${target.path}.partial-foreign')
        ..writeAsBytesSync([6]);
      final old = DateTime.now().subtract(const Duration(hours: 2));
      await stale.setLastModified(old);
      await foreign.setLastModified(old);
      Link? link;
      // Windows does not grant symlink creation to ordinary test accounts.
      if (!Platform.isWindows) {
        link = Link(
          '${root.path}/linked.partial-33333333333343338333333333333333',
        );
        await link.create(foreign.absolute.path);
      }
      final directory = await Directory(
        '${root.path}/folder.partial-44444444444444448444444444444444',
      ).create();
      final logs = <String>[];
      AppLogger.instance.installSessionSink(logs.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      FilePickerPlatform.instance = _ObservingFilePicker(
        runner,
        savePath: target.path,
      );
      await LocalFileProvider(
        pickerGrantsExactPath: false,
      ).saveBackupFileToSelectedLocation(
        source: source,
        suggestedFileName: 'saved',
      );
      expect(await stale.exists(), isFalse);
      expect(await young.readAsBytes(), [5]);
      expect(await foreign.readAsBytes(), [6]);
      if (link != null) expect(await link.exists(), isTrue);
      expect(await directory.exists(), isTrue);
      expect(await target.readAsBytes(), [1, 2, 3]);
      expect(
        logs.any(
          (line) =>
              line.contains('reason=stale_partial') &&
              line.contains('deletedCount=1'),
        ),
        isTrue,
      );
    },
  );

  test(
    'failed desktop Save as keeps the old backup and removes its partial',
    () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('save-failed-');
      addTearDown(() => root.delete(recursive: true));
      final source = File('${root.path}/source')..writeAsBytesSync([1, 2, 3]);
      final target = File('${root.path}/saved.unboundbackup')
        ..writeAsBytesSync([9]);
      FilePickerPlatform.instance = _ObservingFilePicker(
        runner,
        savePath: target.path,
      );
      await expectLater(
        LocalFileProvider(
          pickerGrantsExactPath: false,
        ).saveBackupFileToSelectedLocation(
          source: _FailingSource(source),
          suggestedFileName: 'saved',
        ),
        throwsA(isA<BackupException>()),
      );
      expect(await target.readAsBytes(), [9]);
      expect(
        root.listSync().whereType<File>().map((file) => file.path),
        unorderedEquals([source.path, target.path]),
      );
    },
  );

  for (final failure in [false, true]) {
    test(
      'file-only Save as forbids siblings and cleans failed copy: $failure',
      () async {
        final root = await (Directory(
          'build/test-tmp',
        )..createSync(recursive: true)).createTemp('exact-grant-');
        addTearDown(() => root.delete(recursive: true));
        final nativeSource = File('${root.path}/source')
          ..writeAsBytesSync([1, 2, 3]);
        final source = failure ? _FailingSource(nativeSource) : nativeSource;
        final target = File('${root.path}/saved');
        final grant = _ExactGrantFile(target);
        final targetAbsolute = target.absolute.path;
        final sourceAbsolute = source.absolute.path;
        FilePickerPlatform.instance = _ObservingFilePicker(
          runner,
          savePath: target.path,
        );
        await IOOverrides.runZoned(
          () async {
            final operation = LocalFileProvider(pickerGrantsExactPath: true)
                .saveBackupFileToSelectedLocation(
                  source: source,
                  suggestedFileName: 'saved',
                );
            if (failure) {
              await expectLater(operation, throwsA(isA<BackupException>()));
            } else {
              expect(await operation, target.path);
            }
          },
          createFile: (path) {
            if (path == target.path || path == targetAbsolute) return grant;
            if (path == source.path || path == sourceAbsolute) {
              return nativeSource;
            }
            throw FileSystemException('sibling create forbidden', path);
          },
        );
        expect(target.existsSync(), !failure);
        if (!failure) expect(await target.readAsBytes(), [1, 2, 3]);
        expect(root.listSync().whereType<File>().length, failure ? 1 : 2);
      },
    );
  }

  test('pickers still run when no runner is supplied', () async {
    final provider = LocalFileProvider();

    await provider.importBackupFile();

    expect(picker.pickFilesSawOpenWindow, isFalse);
    expect(runner.startedInteractions, 0);
  });

  for (final fault in [
    'valid',
    'truncated',
    'invalid-header',
    'short-header',
  ]) {
    test('S4 picker stream stage is owned and cleaned for $fault', () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('picker-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TemporaryPaths(root);
      addTearDown(() async {
        PathProviderPlatform.instance = previous;
        await root.delete(recursive: true);
      });
      final bytes = Uint8List(fault == 'short-header' ? 4 : 65536);
      if (fault == 'short-header') {
        bytes.setAll(0, BackupFileHeader.magic);
      } else {
        bytes.setRange(0, 8, const BackupFileHeader(fileVersion: 4).toBytes());
      }
      if (fault == 'invalid-header') bytes[0] = 0;
      picker.selection = FilePickerResult([
        PlatformFile(
          name: 'picked.unboundbackup',
          size: fault == 'truncated' ? bytes.length + 1 : bytes.length,
          readStream: Stream<List<int>>.value(bytes),
        ),
      ]);
      final provider = LocalFileProvider(platformInteractions: runner);
      if (fault == 'valid') {
        final imported = (await provider.importBackupFile())!;
        expect(imported.data.length, 8);
        final source = File(imported.filePath!);
        expect(await source.length(), bytes.length);
        expect(source.path, contains('/unboundchat_backup/guest/import-'));
        await provider.releaseImportedBackup(source.path);
        expect(source.existsSync(), isFalse);
      } else {
        await expectLater(
          provider.importBackupFile(),
          throwsA(
            isA<BackupException>().having(
              (e) => e.errorCode,
              'code',
              AppErrorCode.backupCorrupted,
            ),
          ),
        );
      }
      expect(root.listSync(recursive: true).whereType<File>(), isEmpty);
    });
  }

  group('picker staging access', () {
    late Directory root;

    setUp(() async {
      final temporary = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('picker-access-');
      addTearDown(() => temporary.delete(recursive: true));
      root = Directory(await temporary.resolveSymbolicLinks());
      final previous = PathProviderPlatform.instance;
      addTearDown(() => PathProviderPlatform.instance = previous);
      PathProviderPlatform.instance = _TemporaryPaths(root);
      picker.selection = FilePickerResult([
        PlatformFile(
          name: 'picked.unboundbackup',
          size: 1,
          bytes: Uint8List(1),
        ),
      ]);
    });

    final accessFailure = isA<BackupException>().having(
      (e) => e.errorCode,
      'code',
      AppErrorCode.backupFileAccessDenied,
    );

    test('refuses a staging link with the file access code', () async {
      final linkedPath = p.join(root.path, 'unboundchat_backup');

      await IOOverrides.runZoned(
        () => expectLater(
          LocalFileProvider().importBackupFile(),
          throwsA(
            accessFailure.having(
              (e) => e.originalError,
              'original error',
              isNull,
            ),
          ),
        ),
        fseGetType: (path, followLinks) {
          expect(path, linkedPath);
          expect(followLinks, isFalse);
          return Future.value(FileSystemEntityType.link);
        },
      );
    });

    test(
      'wraps a staging filesystem failure with the file access code',
      () async {
        await File(p.join(root.path, 'unboundchat_backup')).create();

        await expectLater(
          LocalFileProvider().importBackupFile(),
          throwsA(
            accessFailure.having(
              (e) => e.originalError,
              'original error',
              isA<FileSystemException>(),
            ),
          ),
        );
      },
    );

    test('wraps a staging cleanup failure with the file access code', () async {
      const failure = FileSystemException('synthetic cleanup failure');
      final stagePath = await root.createTemp('import-');
      final stage = _MockDirectory();
      when(() => stage.path).thenReturn(stagePath.path);
      when(() => stage.delete(recursive: true)).thenThrow(failure);
      final partition = _MockDirectory();
      when(
        () => partition.create(recursive: true),
      ).thenAnswer((_) async => partition);
      when(
        () => partition.createTemp('import-'),
      ).thenAnswer((_) async => stage);
      final partitionPath = p.join(root.path, 'unboundchat_backup', 'guest');
      final native = IOOverrides.current;

      await IOOverrides.runZoned(
        () => expectLater(
          LocalFileProvider().importBackupFile(),
          throwsA(
            accessFailure.having(
              (e) => e.originalError,
              'original error',
              same(failure),
            ),
          ),
        ),
        createDirectory: (path) => path == partitionPath
            ? partition
            : native?.createDirectory(path) ??
                  Zone.root.run(() => Directory(path)),
      );
      verify(() => stage.delete(recursive: true)).called(1);
    });
  });

  test(
    'selected stream import survives restore failure and another picker',
    () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('selection-');
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TemporaryPaths(root);
      addTearDown(() async {
        PathProviderPlatform.instance = previous;
        await root.delete(recursive: true);
      });
      final bytes = Uint8List.fromList(
        const BackupFileHeader(fileVersion: 4).toBytes(),
      );
      picker.selection = FilePickerResult([
        PlatformFile(
          name: 'picked.unboundbackup',
          size: bytes.length,
          readStream: Stream<List<int>>.value(bytes),
        ),
      ]);
      final local = LocalFileProvider(platformInteractions: runner);
      final service = _BackupService();
      when(() => service.localFile).thenReturn(local);
      when(
        service.importBackupFile,
      ).thenAnswer((_) => local.importBackupFile());
      final container = ProviderContainer(
        overrides: [backupServiceProvider.overrideWithValue(service)],
      );
      addTearDown(container.dispose);
      final controller = container.read(settingsBackupControllerProvider);
      final selected = (await controller.pickBackupFile())!;
      final source = File(selected.filePath!);
      when(() => service.restoreFromFile(filePath: source.path)).thenAnswer((
        _,
      ) async {
        // The facade's attempt cleanup must no longer own the selected file.
        await local.releaseImportedBackup(source.path);
        return RestoreResult.failure(
          'wrong key',
          BackupErrorType.invalidSecurityKey,
        );
      });
      await controller.restoreFromFile(filePath: source.path);
      expect(await source.exists(), isTrue);
      picker.selection = null;
      expect(await controller.pickBackupFile(), isNull);
      expect(await source.exists(), isTrue);
      await controller.restoreFromFile(filePath: source.path);
      expect(await source.exists(), isTrue);
      await selected.release();
      expect(await source.exists(), isFalse);
    },
  );

  test('selection cleanup never deletes a user-owned picker path', () async {
    final root = await (Directory(
      'build/test-tmp',
    )..createSync(recursive: true)).createTemp('user-source-');
    addTearDown(() => root.delete(recursive: true));
    final bytes = const BackupFileHeader(fileVersion: 4).toBytes();
    final source = File('${root.path}/source.unboundbackup');
    await source.writeAsBytes(bytes);
    picker.selection = FilePickerResult([
      PlatformFile(
        name: 'source.unboundbackup',
        path: source.path,
        size: bytes.length,
      ),
    ]);
    final local = LocalFileProvider(platformInteractions: runner);
    final service = _BackupService();
    when(() => service.localFile).thenReturn(local);
    when(service.importBackupFile).thenAnswer((_) => local.importBackupFile());
    final container = ProviderContainer(
      overrides: [backupServiceProvider.overrideWithValue(service)],
    );
    addTearDown(container.dispose);
    final selected = (await container
        .read(settingsBackupControllerProvider)
        .pickBackupFile())!;
    await selected.release();
    expect(await source.readAsBytes(), bytes);
  });

  test('shareBackup opens the share sheet inside the trusted window', () async {
    final directory = await Directory(
      'build/local-share-test',
    ).create(recursive: true);
    addTearDown(() => directory.delete(recursive: true));
    final provider = LocalFileProvider(
      platformInteractions: runner,
      fileService: _TestBackupFileService(directory),
    );

    await expectLater(
      provider.shareBackup(
        data: Uint8List.fromList(const [1, 2, 3]),
        fileName: 'backup.unboundbackup',
      ),
      throwsA(anything),
    );

    expect(runner.startedInteractions, 1);
    expect(runner.openWindows, 0);
  });

  test(
    'shareBackupFile opens the share sheet inside the trusted window',
    () async {
      final directory = await Directory(
        'build/local-share-file-test',
      ).create(recursive: true);
      addTearDown(() => directory.delete(recursive: true));
      final file = File('${directory.path}/backup.unboundbackup');
      await file.writeAsBytes(const [1, 2, 3]);
      final provider = LocalFileProvider(platformInteractions: runner);

      await expectLater(provider.shareBackupFile(file.path), throwsA(anything));

      expect(runner.startedInteractions, 1);
      expect(runner.openWindows, 0);
    },
  );
}
