// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_storage_capacity.dart';

final class _LocalTempPaths extends PathProviderPlatform {
  _LocalTempPaths(this.root);
  final Directory root;
  @override
  Future<String?> getTemporaryPath() async => root.path;
}

final class _OfflineDestination extends BackupFileService {
  var destinationReads = 0;
  @override
  Future<Directory> getBackupDirectory({String? customPath}) async {
    destinationReads++;
    throw const FileSystemException('offline destination');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await (Directory(
      'build/test-tmp',
    )..createSync(recursive: true)).createTemp('space-');
  });
  tearDown(() => root.delete(recursive: true));

  test(
    'preflight counts staging bytes and leaves the live-write reserve',
    () async {
      const size = 320 * 1024 * 1024;
      const minimum = size + BackupStorageCapacity.reserveBytes;
      await expectLater(
        BackupStorageCapacity.require(
          root,
          size,
          availableBytes: (_) async => minimum - 1,
        ),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.insufficientStorage,
          ),
        ),
      );
      await BackupStorageCapacity.require(
        root,
        size,
        availableBytes: (_) async => minimum,
      );
    },
  );

  test(
    'native free-space probe returns space available to this user',
    () async {
      expect(
        await BackupStorageCapacity.readAvailableBytes(root),
        Platform.isWindows ? greaterThan(0) : isNull,
      );
    },
  );

  test('unknown capacity skips the preflight for a large backup', () async {
    await BackupStorageCapacity.require(
      root,
      320 * 1024 * 1024,
      availableBytes: (_) async => null,
    );
    await expectLater(
      BackupStorageCapacity.require(
        root,
        -1,
        availableBytes: (_) async => null,
      ),
      throwsA(isA<BackupException>()),
    );
  });

  test('owned stage names use the same hex format on every OS', () async {
    final service = BackupFileService();
    final stage = await service.createPublicationStage(root);
    expect(
      stage.path.split(Platform.pathSeparator).last,
      matches(r'^\.backup-stage-[a-f0-9]{32}$'),
    );
    await File('${stage.path}/backup.unboundbackup').writeAsBytes([1]);
    await service.cleanupStaleBackupStages(
      root,
      now: DateTime.now().add(const Duration(days: 2)),
    );
    expect(await stage.exists(), isFalse);
  });

  test(
    'startup plaintext cleanup does not probe an offline export folder',
    () async {
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _LocalTempPaths(root);
      addTearDown(() => PathProviderPlatform.instance = previous);
      final plaintext = Directory('${root.path}/unboundchat_backup/guest');
      await plaintext.create(recursive: true);
      await File('${plaintext.path}/private').writeAsBytes([1]);
      final service = _OfflineDestination();
      await service.cleanupTempDirectory(strict: true);
      expect(service.destinationReads, 0);
      expect(await plaintext.exists(), isFalse);
    },
  );

  for (final reason in BackupCleanupReason.values) {
    test('cleanup debt keeps a settled result for ${reason.name}', () async {
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      final result = await (() async {
        try {
          return 'success';
        } finally {
          await BackupBlob.cleanupDirectory(
            root,
            reason: reason,
            delete: (_) async => throw const FileSystemException('denied'),
          );
        }
      })();
      expect(result, 'success');
      expect(
        lines.any(
          (line) =>
              line.contains(
                'event=${LogEvents.backupLocalCleanupDegraded.id}',
              ) &&
              line.contains(
                'reason=${switch (reason) {
                  BackupCleanupReason.publicationStage => 'publication_stage',
                  BackupCleanupReason.decodedPayload => 'decoded_payload',
                  BackupCleanupReason.cloudDownload => 'cloud_download',
                }}',
              ),
        ),
        isTrue,
      );
      expect(await root.exists(), isTrue);
    });
  }

  test('ENOSPC remains storage failure through nested backup errors', () {
    const error = FileSystemException('full', '', OSError('disk full', 28));
    expect(
      BackupStorageCapacity.errorType(error, BackupErrorType.unknown),
      BackupErrorType.insufficientStorage,
    );
    expect(
      BackupStorageCapacity.errorType(
        const BackupException('snapshot', BackupErrorType.databaseError, error),
        BackupErrorType.databaseError,
      ),
      BackupErrorType.insufficientStorage,
    );
    expect(
      BackupStorageCapacity.errorType(
        const FileSystemException('denied', '', OSError('denied', 13)),
        BackupErrorType.fileAccessDenied,
      ),
      BackupErrorType.fileAccessDenied,
    );
  });

  test(
    'staging sweep keeps fresh, foreign and linked folders and is bounded',
    () async {
      final service = BackupFileService();
      for (var i = 0; i < 70; i++) {
        final stage = Directory(
          '${root.path}/.backup-stage-${i.toRadixString(16).padLeft(32, '0')}',
        );
        await stage.create();
        await File('${stage.path}/backup.unboundbackup').writeAsBytes([1]);
      }
      final foreign = Directory('${root.path}/.backup-stage-foreign');
      await foreign.create();
      await File('${foreign.path}/keep.txt').writeAsString('keep');
      final other = Directory('${root.path}/other');
      await other.create();
      await Link(
        '${root.path}/.backup-stage-linked',
      ).create(other.absolute.path);
      await service.cleanupStaleBackupStages(root);
      expect(
        root.listSync(followLinks: false).whereType<Directory>(),
        hasLength(72),
      );
      final later = DateTime.now().add(const Duration(days: 2));
      await service.cleanupStaleBackupStages(root, now: later);
      expect(
        root.listSync(followLinks: false).whereType<Directory>(),
        hasLength(8),
      );
      await service.cleanupStaleBackupStages(root, now: later);
      expect(
        root.listSync(followLinks: false).whereType<Directory>(),
        hasLength(2),
      );
      expect(await File('${foreign.path}/keep.txt').readAsString(), 'keep');
      expect(await Link('${root.path}/.backup-stage-linked').exists(), isTrue);
    },
  );
}
