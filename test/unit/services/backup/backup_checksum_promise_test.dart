// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';

void main() {
  late Directory root;
  setUp(
    () async =>
        root = await Directory.systemTemp.createTemp('backup-promises-'),
  );
  tearDown(() async => root.delete(recursive: true));

  for (final version in [1, 2, 3, 4, 5]) {
    for (final excluded in [false, true]) {
      test(
        'checksum completeness version=$version excluded=$excluded',
        () async {
          final service = BackupFileService();
          final bytes = Uint8List.fromList([1, 2, 3]);
          final checksum = await service.calculateChecksum(bytes);
          final manifest = BackupManifest(
            version: version,
            appVersion: '1.0.0',
            createdAt: DateTime.utc(2026),
            platform: 'linux',
            schemaVersion: 8,
            statistics: const BackupStatistics(
              foldersCount: 0,
              systemPromptsCount: 0,
              conversationsCount: 0,
              messagesCount: 0,
              attachmentsCount: 0,
              attachmentsSizeBytes: 0,
            ),
            checksums: {
              'database': checksum,
              if (!excluded) 'attachments/missing': checksum,
              if (!excluded) 'project_vaults/missing': checksum,
            },
          );
          final zip = await service.createArchive(
            manifest: manifest,
            databaseData: bytes,
            encryptedApiKeys: '',
            preferences: {},
            attachments: {},
          );
          final extracted = await service.extractArchive(zip);
          final file = File(p.join(root.path, 'source.zip'));
          await file.writeAsBytes(zip);
          if (version == 5 && !excluded) {
            await expectLater(
              service.verifyChecksums(extracted),
              throwsA(
                isA<BackupException>().having(
                  (e) => e.type,
                  'type',
                  BackupErrorType.checksumMismatch,
                ),
              ),
            );
            await expectLater(
              service.extractArchiveFile(
                file,
                Directory(p.join(root.path, 'extracted')),
              ),
              throwsA(
                isA<BackupException>().having(
                  (e) => e.type,
                  'type',
                  BackupErrorType.checksumMismatch,
                ),
              ),
            );
          } else {
            await service.verifyChecksums(extracted);
            final disk = await service.extractArchiveFile(
              file,
              Directory(p.join(root.path, 'extracted')),
            );
            expect(disk.databaseData.digest, checksum.substring(7));
          }
        },
      );
    }
  }
}
