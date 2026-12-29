// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:drift/native.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/database/database.dart';
import 'package:unboundchat/core/database/database_provider.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../../helpers/mock_services.dart';
import '../../../helpers/test_data_builders.dart';

class _Paths extends PathProviderPlatform {
  _Paths(this.root);
  final Directory root;
  Future<String> _path(String name) async =>
      (await Directory(p.join(root.path, name)).create(recursive: true)).path;
  @override
  Future<String?> getTemporaryPath() => _path('tmp');
  @override
  Future<String?> getApplicationSupportPath() => _path('support');
  @override
  Future<String?> getApplicationDocumentsPath() => _path('docs');
}

BackupManifest _manifest() => BackupManifest(
  version: BackupManifest.currentVersion,
  appVersion: '1.0.0',
  createdAt: DateTime.utc(2026, 9, 20),
  platform: 'linux',
  schemaVersion: 1,
  statistics: const BackupStatistics(
    foldersCount: 0,
    systemPromptsCount: 0,
    conversationsCount: 0,
    messagesCount: 0,
    attachmentsCount: 0,
    attachmentsSizeBytes: 0,
  ),
  checksums: const {},
);

Future<Uint8List> _archive(BackupFileService service) => service.createArchive(
  manifest: _manifest(),
  databaseData: Uint8List.fromList([1, 2]),
  encryptedApiKeys: '{}',
  preferences: const {},
  attachments: const {},
);

final _boundedFailure = throwsA(
  isA<BackupException>().having(
    (e) => e.type,
    'type',
    BackupErrorType.corruptedBackup,
  ),
);

final _captureLimitFailure = throwsA(
  isA<BackupException>().having(
    (e) => e.type,
    'type',
    BackupErrorType.sizeLimitExceeded,
  ),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await Directory('build').createTemp('q20-');
    SharedPreferences.setMockInitialValues({});
  });
  tearDown(() async => root.delete(recursive: true));

  test(
    'Q20 exact expanded and encoded limit; one byte over fails typed',
    () async {
      final payload =
          utf8.encode(jsonEncode(_manifest().toJson())).length + 2 + 2 + 2;
      final archive = await _archive(
        BackupFileService(expandedSizeLimitBytes: payload),
      );
      final exact = BackupFileService(
        expandedSizeLimitBytes: payload,
        archiveSizeLimitBytes: archive.length,
      );
      expect((await _archive(exact)).length, archive.length);
      await expectLater(exact.extractArchive(archive), completes);
      await expectLater(
        _archive(BackupFileService(expandedSizeLimitBytes: payload - 1)),
        _captureLimitFailure,
      );
      final tooSmall = BackupFileService(
        archiveSizeLimitBytes: archive.length - 1,
      );
      await expectLater(_archive(tooSmall), _captureLimitFailure);
      await expectLater(tooSmall.extractArchive(archive), _boundedFailure);
    },
  );

  test(
    'Q20 combined real source files include reserved database bytes',
    () async {
      final first = File(p.join(root.path, 'first'))..writeAsBytesSync([1, 2]);
      final second = File(p.join(root.path, 'second'))
        ..writeAsBytesSync([3, 4, 5]);
      final files = {'first': first, 'second': second};
      final service = BackupFileService(expandedSizeLimitBytes: 9);
      expect((await service.readSourceFiles(files, reservedBytes: 4)).values, [
        [1, 2],
        [3, 4, 5],
      ]);
      var reads = 0;
      await expectLater(
        service.readSourceFiles(
          files,
          reservedBytes: 5,
          onProgress: (_) => reads++,
        ),
        _captureLimitFailure,
      );
      expect(
        reads,
        0,
        reason: 'aggregate preflight must reject before reading',
      );
      expect(first.readAsBytesSync(), [1, 2]);
      expect(second.readAsBytesSync(), [3, 4, 5]);
    },
  );

  test('Q20 deterministic real source growth after stat is bounded', () async {
    final first = File(p.join(root.path, 'first'))..writeAsBytesSync([1]);
    final second = File(p.join(root.path, 'second'))..writeAsBytesSync([2]);
    // All source metadata is collected before progress for the first file.
    // This is a public seam between stat and read, not a timer race.
    await expectLater(
      BackupFileService(expandedSizeLimitBytes: 2).readSourceFiles(
        {'first': first, 'second': second},
        onProgress: (progress) {
          if (progress.processedItems == 1) second.writeAsBytesSync([2, 3]);
        },
      ),
      _boundedFailure,
    );
    expect(first.readAsBytesSync(), [1]);
    expect(second.readAsBytesSync(), [2, 3]);
  });

  test('Q20 bounded stream detects growth during consumption', () async {
    final file = File(p.join(root.path, 'stream'))..writeAsBytesSync([1, 2]);
    Stream<List<int>> growing() async* {
      yield await file.readAsBytes();
      file.writeAsBytesSync([3], mode: FileMode.append);
      yield await file.openRead(2).expand((chunk) => [chunk]).first;
    }

    await expectLater(
      BackupFileService(
        archiveSizeLimitBytes: 2,
      ).readBackupStream(growing(), declaredSize: 2),
      _boundedFailure,
    );
    expect(file.lengthSync(), 3);
  });

  test(
    'Q20 highly compressible small input cannot evade expansion limit',
    () async {
      final archive = Archive()
        ..addFile(ArchiveFile.bytes('attachments/zeros', Uint8List(65536)));
      final bytes = Uint8List.fromList(ZipEncoder().encode(archive));
      expect(bytes.length, lessThan(4096));
      await expectLater(
        BackupFileService(expandedSizeLimitBytes: 4096).extractArchive(bytes),
        _boundedFailure,
      );
    },
  );

  test(
    'Q20 public create/restore failures preserve data and remove stages',
    () async {
      final previousPaths = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _Paths(root);
      AppDirectories.clearCache();
      PackageInfo.setMockInitialValues(
        appName: 'Probe',
        packageName: 'probe',
        version: '1.0.0',
        buildNumber: '1',
        buildSignature: '',
      );
      const channel = MethodChannel(
        'plugins.it_nomads.com/flutter_secure_storage',
      );
      final secure = <String, String>{};
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            final args = (call.arguments as Map?) ?? {};
            switch (call.method) {
              case 'read':
                return secure[args['key']];
              case 'write':
                secure[args['key'] as String] = args['value'] as String;
                return null;
              case 'delete':
                secure.remove(args['key']);
                return null;
              case 'readAll':
                return Map<String, String>.from(secure);
              case 'containsKey':
                return secure.containsKey(args['key']);
              case 'deleteAll':
                secure.clear();
                return null;
              default:
                throw StateError('unsupported secure storage call');
            }
          });
      final db = AppDatabase.forTesting(NativeDatabase.memory());
      final sync = MockSyncAuthService();
      when(() => sync.isSyncEnabled()).thenAnswer((_) async => false);
      when(() => sync.isAuthenticated).thenReturn(false);
      final removedStages = <String>[];
      final container = ProviderContainer(
        overrides: [
          databaseProvider.overrideWithValue(db),
          backupServiceProvider.overrideWith(
            (ref) => BackupService(
              ref,
              temporaryDirectoryDeleter: (directory) async {
                removedStages.add(directory.path);
                await directory.delete(recursive: true);
              },
            ),
          ),

          syncAuthProvider.overrideWithValue(sync),
        ],
      );
      try {
        final conversation = await insertTestConversation(
          db,
          title: 'prior database',
        );
        final attachments = await AppDirectories.getAttachmentsDirectory(
          identity: db.localDataIdentity,
        );
        final projects = await AppDirectories.getProjectVaultsDirectory(
          identity: db.localDataIdentity,
        );
        final priorFile = File(p.join(attachments.path, 'prior.bin'))
          ..writeAsBytesSync([7, 8, 9]);
        final priorProject = File(p.join(projects.path, 'prior.txt'))
          ..writeAsStringSync('synthetic prior project');
        final service = container.read(backupServiceProvider);
        var reachedArchive = false;
        final failed = await service.createBackup(
          customPath: root.path,
          options: const BackupOptions(
            includeApiKeys: false,
            includeSettings: false,
            includeAttachments: false,
          ),
          onProgress: (progress) {
            if (progress.stage == BackupStage.creatingArchive) {
              reachedArchive = true;
              throw const BackupException(
                'synthetic bounded archive failure',
                BackupErrorType.corruptedBackup,
              );
            }
          },
        );
        expect(reachedArchive, isTrue);
        expect(failed.success, isFalse);
        expect(failed.errorType, BackupErrorType.corruptedBackup);
        final malformed = File(p.join(root.path, 'invalid.unboundbackup'))
          ..writeAsBytesSync(
            BackupEncryptionService().createUnencryptedBackup(
              archiveData: await _archive(BackupFileService()),
            ),
          );
        final restored = await service.restoreFromFile(
          filePath: malformed.path,
        );
        expect(restored.success, isFalse);
        expect(restored.errorType, BackupErrorType.corruptedBackup);
        expect(
          removedStages.any(
            (path) => p.basename(p.normalize(path)).startsWith('snapshot-'),
          ),
          isTrue,
        );
        expect(
          removedStages.any(
            (path) => p.basename(p.normalize(path)).startsWith('preflight-'),
          ),
          isTrue,
        );
        for (final path in removedStages) {
          expect(
            p.isWithin(
              p.normalize(root.absolute.path),
              p.normalize(Directory(path).absolute.path),
            ),
            isTrue,
          );
          expect(Directory(path).existsSync(), isFalse);
        }
        expect(
          (await db.select(db.conversations).get()).single.id,
          conversation.id,
        );
        expect(priorFile.readAsBytesSync(), [7, 8, 9]);
        expect(priorProject.readAsStringSync(), 'synthetic prior project');
        for (final directory in [attachments, projects]) {
          expect(
            directory
                .listSync(recursive: true)
                .whereType<Directory>()
                .where(
                  (d) => p
                      .basename(p.normalize(d.path))
                      .contains('.restore-stage-'),
                ),
            isEmpty,
          );
        }
        final stages = await Directory(
          p.join(root.path, 'tmp'),
        ).list(recursive: true).toList();
        expect(stages.whereType<File>(), isEmpty);
        expect(
          stages.whereType<Directory>().where(
            (d) => RegExp(
              r'(snapshot|preflight|install|stage)',
            ).hasMatch(p.basename(p.normalize(d.path))),
          ),
          isEmpty,
        );
      } finally {
        container.dispose();
        await db.close();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
        PathProviderPlatform.instance = previousPaths;
        AppDirectories.clearCache();
      }
    },
  );
}
