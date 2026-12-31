// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';
import 'dart:convert';

import 'package:archive/archive.dart';
import 'package:crypto/crypto.dart';
import 'package:aws_common/aws_common.dart';
import 'package:file_picker/file_picker.dart';
import 'package:file_picker/src/platform/file_picker_platform_interface.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/utils/app_directories.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/local_file_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/installation/'
    'installation_identity_service.dart';

import '../../../helpers/backup_retention_paths.dart';

class _TestPathProvider extends PathProviderPlatform {
  _TestPathProvider(this.root);

  final String root;

  @override
  Future<String?> getApplicationSupportPath() async => root;
}

final class _BackupFilePicker extends FilePickerPlatform {
  _BackupFilePicker(this.result);

  final FilePickerResult result;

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
  }) async => result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  group('BackupFileService', () {
    late BackupFileService service;

    setUp(() {
      service = BackupFileService();
      SharedPreferences.setMockInitialValues({});
    });

    BackupManifest manifest() {
      return BackupManifest(
        version: BackupManifest.currentVersion,
        appVersion: '1.0.0',
        createdAt: DateTime.utc(2026, 6, 2),
        platform: 'android',
        schemaVersion: 6,
        statistics: const BackupStatistics(
          foldersCount: 0,
          systemPromptsCount: 0,
          conversationsCount: 1,
          messagesCount: 2,
          attachmentsCount: 1,
          attachmentsSizeBytes: 4,
        ),
        checksums: const {},
      );
    }

    test('media promises match the exact portable archive inventory', () async {
      const id = '22222222-2222-4222-8222-222222222222';
      final bytes = Uint8List.fromList(List.generate(163, (i) => i % 251));
      final promise = HermesMediaBackupEntry(
        assetId: id,
        generation: 1,
        path: 'hermes_media/$id.uhb',
        encryptedSize: bytes.length,
        encryptedSha256: sha256.convert(bytes).toString(),
      );
      final mediaManifest = BackupManifest.fromJson({
        ...manifest().toJson(),
        'hermes_media': [promise.toJson()],
      });
      final archive = await service.createArchive(
        manifest: mediaManifest,
        databaseData: Uint8List.fromList([1]),
        encryptedApiKeys: '',
        preferences: const {},
        attachments: const {},
        hermesMedia: {'$id.uhb': bytes},
      );
      expect(
        (await service.extractArchive(archive)).hermesMedia['$id.uhb'],
        bytes,
      );
      final decoded = ZipDecoder().decodeBytes(archive);
      for (final failure in [
        'missing',
        'extra',
        'corrupt',
        'nested',
        'case',
        'separator',
        'traversal',
      ]) {
        final altered = Archive();
        for (final entry in decoded.files) {
          if (entry.name != promise.path) {
            altered.addFile(entry);
            continue;
          }
          if (failure == 'missing') continue;
          final name = switch (failure) {
            'nested' => 'hermes_media/nested/$id.uhb',
            'case' => 'hermes_media/$id.UHB',
            'separator' => 'hermes_media\\$id.uhb',
            'traversal' => 'hermes_media/../$id.uhb',
            _ => promise.path,
          };
          final payload = Uint8List.fromList(bytes);
          if (failure == 'corrupt') payload[80] ^= 1;
          altered.addFile(
            ArchiveFile.noCompress(name, payload.length, payload),
          );
          if (failure == 'extra') {
            altered.addFile(
              ArchiveFile.noCompress(
                'hermes_media/33333333-3333-4333-8333-333333333333.uhb',
                payload.length,
                payload,
              ),
            );
          }
        }
        await expectLater(
          service.extractArchive(
            Uint8List.fromList(ZipEncoder().encode(altered)),
          ),
          throwsA(anything),
          reason: failure,
        );
      }
      await expectLater(
        service.createArchive(
          manifest: mediaManifest,
          databaseData: Uint8List.fromList([1]),
          encryptedApiKeys: '',
          preferences: const {},
          attachments: const {},
          hermesMedia: const {},
        ),
        throwsA(anything),
      );
    });

    test('agent file promise rejects missing and corrupt bytes', () async {
      final bytes = Uint8List.fromList([1, 2, 3]);
      final agentManifest = BackupManifest.fromJson({
        ...manifest().toJson(),
        'agent_files': {'workspace-1': sha256.convert(bytes).toString()},
      });
      final archive = await service.createArchive(
        manifest: agentManifest,
        databaseData: Uint8List.fromList([1]),
        encryptedApiKeys: '',
        preferences: const {},
        attachments: const {},
        agentFiles: {'workspace-1': bytes},
      );
      expect(
        (await service.extractArchive(archive)).agentFiles['workspace-1'],
        bytes,
      );
      final decoded = ZipDecoder().decodeBytes(archive);
      for (final failure in ['missing', 'corrupt']) {
        final altered = Archive();
        for (final entry in decoded.files) {
          if (entry.name !=
              '${BackupFileService.agentFilesFolder}/workspace-1') {
            altered.addFile(entry);
          } else if (failure == 'corrupt') {
            altered.addFile(
              ArchiveFile.noCompress(entry.name, 3, const [1, 2, 4]),
            );
          }
        }
        await expectLater(
          service.extractArchive(
            Uint8List.fromList(ZipEncoder().encode(altered)),
          ),
          throwsA(
            isA<BackupException>().having(
              (error) => error.type,
              'type',
              BackupErrorType.checksumMismatch,
            ),
          ),
          reason: failure,
        );
      }
    });

    Uint8List archiveWith(List<ArchiveFile> extraFiles) {
      final manifestBytes = utf8.encode(jsonEncode(manifest().toJson()));
      final archive = Archive()
        ..addFile(
          ArchiveFile.noCompress(
            BackupFileService.manifestFileName,
            manifestBytes.length,
            manifestBytes,
          ),
        )
        ..addFile(
          ArchiveFile.noCompress(BackupFileService.databaseFileName, 1, const [
            1,
          ]),
        );
      for (final file in extraFiles) {
        archive.addFile(file);
      }
      return Uint8List.fromList(ZipEncoder().encode(archive));
    }

    Uint8List forgeDeclaredSize(
      Uint8List archiveData, {
      required String entryName,
      required int declaredSize,
    }) {
      final forged = Uint8List.fromList(archiveData);
      final data = ByteData.sublistView(forged);
      for (var offset = 0; offset + 46 <= forged.length; offset++) {
        if (data.getUint32(offset, Endian.little) != 0x02014b50) continue;
        final nameLength = data.getUint16(offset + 28, Endian.little);
        if (offset + 46 + nameLength > forged.length) continue;
        final name = utf8.decode(
          forged.sublist(offset + 46, offset + 46 + nameLength),
        );
        if (name != entryName) continue;
        data.setUint32(offset + 24, declaredSize, Endian.little);
        return forged;
      }
      throw StateError('ZIP entry not found');
    }

    Uint8List forgeCentralDirectoryName(
      Uint8List archiveData, {
      required String fromName,
      required String toName,
    }) {
      final replacement = utf8.encode(toName);
      final forged = Uint8List.fromList(archiveData);
      final data = ByteData.sublistView(forged);
      for (var offset = 0; offset + 46 <= forged.length; offset++) {
        if (data.getUint32(offset, Endian.little) != 0x02014b50) continue;
        final nameLength = data.getUint16(offset + 28, Endian.little);
        if (offset + 46 + nameLength > forged.length) continue;
        final name = utf8.decode(
          forged.sublist(offset + 46, offset + 46 + nameLength),
        );
        if (name != fromName) continue;
        if (replacement.length != nameLength) {
          throw ArgumentError('ZIP entry names must have equal byte lengths');
        }
        forged.setRange(offset + 46, offset + 46 + nameLength, replacement);
        return forged;
      }
      throw StateError('ZIP entry not found');
    }

    test('cloud retention accepts versioned owned names only', () async {
      await useEmptyBackupPartition();
      final marker = await BackupFileService.getOrCreateOwnershipMarker(
        identity: const LocalDataIdentity.guest(),
      );
      const otherMarker = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final now = DateTime.utc(2026, 7, 24);
      final backups = [
        CloudBackupInfo(
          id: 'current-tokenized',
          fileName:
              'unboundchat_backup_${marker}_20260724_120001_a1b2c3d4.unboundbackup',
          createdAt: now.add(const Duration(seconds: 1)),
          fileSize: 1,
        ),
        CloudBackupInfo(
          id: 'current-legacy',
          fileName:
              'unboundchat_backup_${marker}_20260724_120000.unboundbackup',
          createdAt: now,
          fileSize: 1,
        ),
        CloudBackupInfo(
          id: 'other-device',
          fileName:
              'unboundchat_backup_${otherMarker}_20260723_120000.unboundbackup',
          createdAt: now.subtract(const Duration(days: 1)),
          fileSize: 1,
        ),
        CloudBackupInfo(
          id: 'legacy',
          fileName: 'unboundchat_backup_20260722_120000.unboundbackup',
          createdAt: now.subtract(const Duration(days: 2)),
          fileSize: 1,
        ),
      ];

      final owned = await BackupFileService.ownedCloudBackups(
        backups,
        identity: const LocalDataIdentity.guest(),
      );

      expect(owned.map((backup) => backup.id), [
        'current-tokenized',
        'current-legacy',
      ]);
    });

    test('backup ownership keeps its legacy marker separate', () async {
      const backupMarker = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
      SharedPreferences.setMockInitialValues({
        'backup_installation_marker_v1': backupMarker,
      });

      final marker = await BackupFileService.getOrCreateOwnershipMarker(
        identity: const LocalDataIdentity.guest(),
      );
      final preferences = await SharedPreferences.getInstance();

      expect(marker, startsWith('v2_'));
      expect(marker, isNot(backupMarker));
      expect(
        preferences.getString('backup_installation_marker_v1'),
        backupMarker,
      );
      expect(
        preferences.getString(InstallationIdentityService.storageKey),
        isNull,
      );
      expect(
        InstallationIdentityService.storageKey,
        isNot('backup_installation_marker_v1'),
      );
    });

    test('generated names carry an injected attempt-unique token', () async {
      final tokens = ['a1b2c3d4', 'e5f60718'].iterator;
      final tokenizedService = BackupFileService(
        backupFileTokenGenerator: () {
          tokens.moveNext();
          return tokens.current;
        },
      );

      final first = await tokenizedService.generateBackupFileName();
      final second = await tokenizedService.generateBackupFileName();

      expect(first, endsWith('_a1b2c3d4.unboundbackup'));
      expect(second, endsWith('_e5f60718.unboundbackup'));
      expect(first, isNot(second));
    });

    test('old and tokenized names both pass import validation', () async {
      final originalFilePicker = FilePickerPlatform.instance;
      addTearDown(() => FilePickerPlatform.instance = originalFilePicker);
      final root = await Directory.systemTemp.createTemp(
        'backup-import-name-test-',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final bytes = Uint8List.fromList(
        const BackupFileHeader(
          fileVersion: BackupFileHeader.versionUnencrypted,
        ).toBytes(),
      );
      const names = [
        'unboundchat_backup_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_'
            '20260724_120000.unboundbackup',
        'unboundchat_backup_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_'
            '20260724_120001_a1b2c3d4.unboundbackup',
      ];

      for (final name in names) {
        final file = File(p.join(root.path, name));
        await file.writeAsBytes(bytes);
        FilePickerPlatform.instance = _BackupFilePicker(
          FilePickerResult([
            PlatformFile(name: name, size: bytes.length, path: file.path),
          ]),
        );

        final imported = await LocalFileProvider().importBackupFile();

        expect(imported?.fileName, name);
        expect(imported?.data, bytes);
      }
    });

    Matcher ingressLimitFailure() => isA<BackupException>()
        .having(
          (error) => error.type,
          'type',
          BackupErrorType.cloudDownloadFailed,
        )
        .having((error) => error.message, 'message', contains('ingress size'));

    test(
      'S3 download aborts before retaining bytes beyond the ingress limit',
      () {
        final provider = S3BackupProvider(
          maximumDownloadSizeBytes: 4,
          downloadResponse: (_) async => AWSStreamedHttpResponse(
            statusCode: 200,
            body: Stream<List<int>>.fromIterable(const [
              [1, 2, 3],
              [4, 5],
            ]),
          ),
        );

        expect(
          provider.downloadBackup(fileId: 'oversized-s3-object'),
          throwsA(ingressLimitFailure()),
        );
      },
    );

    test(
      'network-share download aborts before retaining bytes beyond ingress limit',
      () {
        final provider = NetworkShareBackupProvider(
          maximumDownloadSizeBytes: 4,
          downloadStream: (_, _) async => Stream<List<int>>.fromIterable(const [
            [1, 2, 3],
            [4, 5],
          ]),
        );

        expect(
          provider.downloadBackup(fileId: 'oversized-smb-file'),
          throwsA(ingressLimitFailure()),
        );
      },
    );

    int creationPayloadSize({
      required BackupManifest backupManifest,
      required Uint8List databaseData,
      required String encryptedApiKeys,
      required Map<String, dynamic> preferences,
      required Map<String, Uint8List> attachments,
      required Map<String, Uint8List> projectVaultFiles,
    }) {
      var total =
          utf8.encode(jsonEncode(backupManifest.toJson())).length +
          databaseData.length +
          utf8.encode(encryptedApiKeys).length +
          utf8.encode(jsonEncode(preferences)).length;
      for (final data in attachments.values) {
        total += data.length;
      }
      for (final data in projectVaultFiles.values) {
        total += data.length;
      }
      return total;
    }

    test(
      'createArchive stores entries without deflate and still extracts',
      () async {
        final databaseData = Uint8List.fromList([1, 2, 3, 4, 5]);
        final attachmentData = Uint8List.fromList([9, 8, 7, 6]);

        final archiveData = await service.createArchive(
          manifest: manifest(),
          databaseData: databaseData,
          encryptedApiKeys: '{"api_key_openrouter":"encrypted"}',
          preferences: const {'theme_mode': 'dark'},
          attachments: {'attachment.bin': attachmentData},
        );

        final zip = ZipDecoder().decodeBytes(archiveData);
        final compressionByName = {
          for (final file in zip.files) file.name: file.compression,
        };

        expect(compressionByName.values, everyElement(CompressionType.none));

        final extracted = await service.extractArchive(archiveData);

        expect(extracted.databaseData, databaseData);
        expect(
          extracted.encryptedApiKeys,
          '{"api_key_openrouter":"encrypted"}',
        );
        expect(extracted.preferences['theme_mode'], 'dark');
        expect(extracted.attachments['attachment.bin'], attachmentData);
        expect(extracted.manifest.appVersion, '1.0.0');
        expect(extracted.manifest.schemaVersion, 6);
      },
    );

    test(
      'createArchive preserves case-distinct project paths through extraction',
      () async {
        final archiveData = await service.createArchive(
          manifest: manifest(),
          databaseData: Uint8List.fromList([1]),
          encryptedApiKeys: '{}',
          preferences: const {},
          attachments: const {},
          projectVaultFiles: {
            'docs/A.txt': Uint8List.fromList([65]),
            'docs/a.txt': Uint8List.fromList([97]),
          },
        );

        final extracted = await service.extractArchive(archiveData);

        expect(extracted.projectVaultFiles['docs/A.txt'], orderedEquals([65]));
        expect(extracted.projectVaultFiles['docs/a.txt'], orderedEquals([97]));
      },
    );

    test('createArchive rejects separator-alias duplicates', () async {
      await expectLater(
        service.createArchive(
          manifest: manifest(),
          databaseData: Uint8List.fromList([1]),
          encryptedApiKeys: '{}',
          preferences: const {},
          attachments: const {},
          projectVaultFiles: {
            'folder/file.txt': Uint8List.fromList([1]),
            r'folder\file.txt': Uint8List.fromList([2]),
          },
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.message,
            'message',
            contains('duplicate entry paths'),
          ),
        ),
      );
    });

    test('createArchive rejects traversal paths', () async {
      await expectLater(
        service.createArchive(
          manifest: manifest(),
          databaseData: Uint8List.fromList([1]),
          encryptedApiKeys: '{}',
          preferences: const {},
          attachments: const {},
          projectVaultFiles: {
            '../outside.txt': Uint8List.fromList([1]),
          },
        ),
        throwsA(
          isA<BackupException>().having(
            (error) => error.message,
            'message',
            contains('unsafe entry path'),
          ),
        ),
      );
    });

    test(
      'createArchive enforces payload and encoded archive size boundaries',
      () async {
        final backupManifest = manifest();
        final databaseData = Uint8List.fromList([1, 2]);
        const encryptedApiKeys = '{}';
        const preferences = <String, dynamic>{'theme': 'dark'};
        final attachments = <String, Uint8List>{
          'file.bin': Uint8List.fromList([3]),
        };
        final projectVaultFiles = <String, Uint8List>{
          'folder/file.txt': Uint8List.fromList([4]),
        };
        final payloadSize = creationPayloadSize(
          backupManifest: backupManifest,
          databaseData: databaseData,
          encryptedApiKeys: encryptedApiKeys,
          preferences: preferences,
          attachments: attachments,
          projectVaultFiles: projectVaultFiles,
        );

        final payloadBoundaryService = BackupFileService(
          expandedSizeLimitBytes: payloadSize,
        );
        final baselineArchive = await payloadBoundaryService.createArchive(
          manifest: backupManifest,
          databaseData: databaseData,
          encryptedApiKeys: encryptedApiKeys,
          preferences: preferences,
          attachments: attachments,
          projectVaultFiles: projectVaultFiles,
        );
        await expectLater(
          payloadBoundaryService.extractArchive(baselineArchive),
          completes,
        );

        final payloadOverLimitService = BackupFileService(
          expandedSizeLimitBytes: payloadSize - 1,
        );
        await expectLater(
          payloadOverLimitService.createArchive(
            manifest: backupManifest,
            databaseData: databaseData,
            encryptedApiKeys: encryptedApiKeys,
            preferences: preferences,
            attachments: attachments,
            projectVaultFiles: projectVaultFiles,
          ),
          throwsA(
            isA<BackupException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('Backup contents exceed'),
                contains('${payloadSize - 1} bytes'),
              ),
            ),
          ),
        );

        final archiveBoundaryService = BackupFileService(
          archiveSizeLimitBytes: baselineArchive.length,
          expandedSizeLimitBytes: payloadSize,
        );
        final boundaryArchive = await archiveBoundaryService.createArchive(
          manifest: backupManifest,
          databaseData: databaseData,
          encryptedApiKeys: encryptedApiKeys,
          preferences: preferences,
          attachments: attachments,
          projectVaultFiles: projectVaultFiles,
        );
        expect(boundaryArchive.length, baselineArchive.length);
        await expectLater(
          archiveBoundaryService.extractArchive(boundaryArchive),
          completes,
        );

        final archiveOverLimitService = BackupFileService(
          archiveSizeLimitBytes: baselineArchive.length - 1,
          expandedSizeLimitBytes: payloadSize,
        );
        await expectLater(
          archiveOverLimitService.createArchive(
            manifest: backupManifest,
            databaseData: databaseData,
            encryptedApiKeys: encryptedApiKeys,
            preferences: preferences,
            attachments: attachments,
            projectVaultFiles: projectVaultFiles,
          ),
          throwsA(
            isA<BackupException>().having(
              (error) => error.message,
              'message',
              allOf(
                contains('Created backup archive exceeds'),
                contains('${baselineArchive.length - 1} bytes'),
              ),
            ),
          ),
        );
      },
    );

    test('extractArchive rejects traversal paths before restore', () async {
      final archiveData = archiveWith([
        ArchiveFile.noCompress(
          '${BackupFileService.projectVaultsFolder}/../../outside.txt',
          1,
          const [1],
        ),
      ]);

      await expectLater(
        service.extractArchive(archiveData),
        throwsA(
          isA<BackupException>().having(
            (error) => error.message,
            'message',
            contains('unsafe entry path'),
          ),
        ),
      );
    });

    test('extractArchive rejects canonically duplicate paths', () async {
      final archiveData = archiveWith([
        ArchiveFile.noCompress(
          '${BackupFileService.projectVaultsFolder}/folder/file.txt',
          1,
          const [1],
        ),
        ArchiveFile.noCompress(r'project_vaults\folder\file.txt', 1, const [2]),
      ]);

      await expectLater(
        service.extractArchive(archiveData),
        throwsA(
          isA<BackupException>().having(
            (error) => error.message,
            'message',
            contains('duplicate entry paths'),
          ),
        ),
      );
    });

    test('extractArchive rejects exact duplicate paths', () async {
      const entryName = 'project_vaults/folder/file1.txt';
      const duplicateSource = 'project_vaults/folder/file2.txt';
      final archiveData = forgeCentralDirectoryName(
        archiveWith([
          ArchiveFile.noCompress(entryName, 1, const [1]),
          ArchiveFile.noCompress(duplicateSource, 1, const [2]),
        ]),
        fromName: duplicateSource,
        toName: entryName,
      );

      await expectLater(
        service.extractArchive(archiveData),
        throwsA(
          isA<BackupException>().having(
            (error) => error.message,
            'message',
            contains('duplicate entry paths'),
          ),
        ),
      );
    });

    test(
      'extractArchive rejects high-ratio entries before expansion',
      () async {
        final bomb = Uint8List(2 * 1024 * 1024);
        final archiveData = archiveWith([
          ArchiveFile.bytes(
            '${BackupFileService.attachmentsFolder}/bomb.bin',
            bomb,
          ),
        ]);

        await expectLater(
          service.extractArchive(archiveData),
          throwsA(
            isA<BackupException>().having(
              (error) => error.message,
              'message',
              contains('unsafe compression ratio'),
            ),
          ),
        );
      },
    );

    test('extractArchive caps expansion at the declared entry size', () async {
      const entryName = 'attachments/forged-size.bin';
      final archiveData = archiveWith([
        ArchiveFile.bytes(entryName, Uint8List(2 * 1024 * 1024)),
      ]);
      final forged = forgeDeclaredSize(
        archiveData,
        entryName: entryName,
        declaredSize: 512 * 1024,
      );

      await expectLater(
        service.extractArchive(forged),
        throwsA(
          isA<BackupException>().having(
            (error) => error.message,
            'message',
            contains('expanded beyond its declared size'),
          ),
        ),
      );
    });
    test(
      'source reads share one cumulative metadata budget at the boundary',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'backup-source-budget-test-',
        );
        addTearDown(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
        final first = File(p.join(root.path, 'first.bin'))
          ..writeAsBytesSync([1, 2]);
        final second = File(p.join(root.path, 'second.bin'))
          ..writeAsBytesSync([3, 4, 5]);
        final files = <String, File>{
          'attachments/first': first,
          'vault/second': second,
        };
        final progress = <BackupProgress>[];

        final exact = await BackupFileService(
          expandedSizeLimitBytes: 5,
        ).readSourceFiles(files, onProgress: progress.add);

        expect(exact['attachments/first'], [1, 2]);
        expect(exact['vault/second'], [3, 4, 5]);
        expect(progress, hasLength(2));

        progress.clear();
        await expectLater(
          BackupFileService(
            expandedSizeLimitBytes: 4,
          ).readSourceFiles(files, onProgress: progress.add),
          throwsA(
            isA<BackupException>()
                .having(
                  (error) => error.message,
                  'message',
                  contains('Backup sources exceed'),
                )
                .having(
                  (error) => error.type.name,
                  'failure class',
                  'sizeLimitExceeded',
                ),
          ),
        );
        expect(
          progress,
          isEmpty,
          reason: 'the entire metadata set must be rejected before file reads',
        );
      },
    );

    test('loadBackupFile rejects an oversized outer envelope', () async {
      final root = await Directory.systemTemp.createTemp(
        'backup-envelope-limit-test-',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final envelope = File(p.join(root.path, 'large.unboundbackup'));
      await envelope.writeAsBytes([1, 2, 3, 4, 5]);

      await expectLater(
        BackupFileService(
          archiveSizeLimitBytes: 4,
        ).loadBackupFile(envelope.path),
        throwsA(
          isA<BackupException>()
              .having(
                (error) => error.type,
                'type',
                BackupErrorType.corruptedBackup,
              )
              .having(
                (error) => error.message,
                'message',
                contains('envelope exceeds'),
              ),
        ),
      );
    });

    test(
      'retention follows the account-scoped configured custom path',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'backup-custom-retention-test-',
        );
        addTearDown(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
        final previousPathProvider = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _TestPathProvider(
          p.join(root.path, 'support'),
        );
        AppDirectories.clearCache();
        addTearDown(() {
          AppDirectories.clearCache();
          PathProviderPlatform.instance = previousPathProvider;
        });
        final identity = LocalDataIdentity.authenticated('retention-account');
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString(
          localDataPreferenceKey(identity, 'custom_backup_path'),
          root.path,
        );
        final configuredService = BackupFileService(identity: identity);
        final oldest = await configuredService.saveBackupFile(
          Uint8List.fromList([1]),
          await configuredService.generateBackupFileName(),
          customPath: root.path,
        );
        final middle = await configuredService.saveBackupFile(
          Uint8List.fromList([2]),
          await configuredService.generateBackupFileName(),
          customPath: root.path,
        );
        final newest = await configuredService.saveBackupFile(
          Uint8List.fromList([3]),
          await configuredService.generateBackupFileName(),
          customPath: root.path,
        );
        await oldest.setLastModified(DateTime.utc(2026, 1, 1));
        await middle.setLastModified(DateTime.utc(2026, 1, 2));
        await newest.setLastModified(DateTime.utc(2026, 1, 3));

        await configuredService.cleanupOldBackups(1);

        expect(await oldest.exists(), isFalse);
        expect(await middle.exists(), isFalse);
        expect(await newest.exists(), isTrue);
      },
    );

    test('custom backup roots are physically partitioned by account', () async {
      final root = await Directory.systemTemp.createTemp(
        'backup-file-partition-test-',
      );
      addTearDown(() async {
        if (await root.exists()) await root.delete(recursive: true);
      });
      final previousPathProvider = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestPathProvider(root.path);
      AppDirectories.clearCache();
      addTearDown(() {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previousPathProvider;
      });
      final firstIdentity = LocalDataIdentity.authenticated('first-account');
      final secondIdentity = LocalDataIdentity.authenticated('second-account');
      final first = BackupFileService(identity: firstIdentity);
      final second = BackupFileService(identity: secondIdentity);

      final firstFile = await first.saveBackupFile(
        Uint8List.fromList([1]),
        'first.unboundbackup',
        customPath: root.path,
      );
      final secondFile = await second.saveBackupFile(
        Uint8List.fromList([2]),
        'second.unboundbackup',
        customPath: root.path,
      );

      expect(firstFile.path, isNot(secondFile.path));
      expect(firstFile.path, contains(firstIdentity.namespace!));
      expect(firstFile.path, isNot(contains('first-account')));
      expect(
        (await first.listLocalBackups(
          customPath: root.path,
        )).map((backup) => p.basename(backup.filePath)),
        ['first.unboundbackup'],
      );
      expect(
        (await second.listLocalBackups(
          customPath: root.path,
        )).map((backup) => p.basename(backup.filePath)),
        ['second.unboundbackup'],
      );
    });

    test('local listing ignores sibling partials and staged files', () async {
      final root = await (Directory(
        'build/test-tmp',
      )..createSync(recursive: true)).createTemp('backup-list-partials-');
      addTearDown(() => root.delete(recursive: true));
      final previous = PathProviderPlatform.instance;
      PathProviderPlatform.instance = _TestPathProvider(root.path);
      AppDirectories.clearCache();
      addTearDown(() {
        AppDirectories.clearCache();
        PathProviderPlatform.instance = previous;
      });
      final fileService = BackupFileService();
      final saved = await fileService.saveBackupFile(
        Uint8List.fromList([1, 2, 3]),
        'saved.unboundbackup',
      );
      final partial = File(
        '${saved.path}.partial-11111111111141118111111111111111',
      );
      await partial.writeAsBytes([1]);
      final stage = await Directory(
        p.join(
          saved.parent.path,
          '.backup-stage-11111111111141118111111111111111',
        ),
      ).create();
      await File(
        p.join(stage.path, 'envelope.unboundbackup'),
      ).writeAsBytes([1]);
      final backups = await fileService.listLocalBackups();
      expect(backups.map((backup) => backup.fileName), ['saved.unboundbackup']);
      expect(await partial.exists(), isTrue);
    });

    test(
      'local ordering uses timestamps for old and tokenized names',
      () async {
        final root = await Directory.systemTemp.createTemp(
          'backup-name-order-test-',
        );
        addTearDown(() async {
          if (await root.exists()) await root.delete(recursive: true);
        });
        final previousPathProvider = PathProviderPlatform.instance;
        PathProviderPlatform.instance = _TestPathProvider(root.path);
        AppDirectories.clearCache();
        addTearDown(() {
          AppDirectories.clearCache();
          PathProviderPlatform.instance = previousPathProvider;
        });
        final orderingService = BackupFileService();
        final oldName = await orderingService.saveBackupFile(
          Uint8List.fromList([1]),
          'unboundchat_backup_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_'
          '20260724_120000.unboundbackup',
        );
        final tokenizedName = await orderingService.saveBackupFile(
          Uint8List.fromList([2]),
          'unboundchat_backup_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa_'
          '20260723_120000_a1b2c3d4.unboundbackup',
        );
        await oldName.setLastModified(DateTime.utc(2026, 1, 1));
        await tokenizedName.setLastModified(DateTime.utc(2026, 1, 2));

        final backups = await orderingService.listLocalBackups();

        expect(backups.map((backup) => backup.fileName), [
          p.basename(tokenizedName.path),
          p.basename(oldName.path),
        ]);
      },
    );
  });
}
