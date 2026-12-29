// SPDX-License-Identifier: MIT
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';

import '../../../helpers/native_file_delegate.dart';

// Mutate precisely after inspection and before capture reads the live file.
class _ChangingSource extends NativeFileDelegate {
  _ChangingSource(super.native);
  var lengths = 0;
  @override
  Future<int> length() async {
    if (++lengths == 2) await native.writeAsString('aaaa');
    return super.length();
  }
}

void main() {
  late Directory root;
  setUp(
    () async => root = await (Directory(
      'build/test-tmp',
    )..createSync(recursive: true)).createTemp('backup-dedup-'),
  );
  tearDown(() async => root.delete(recursive: true));

  for (final limit in [8, BackupFileService.maximumBackupSizeBytes]) {
    test(
      'changing source preserves every staged promise with budget $limit',
      () async {
        final a = File(p.join(root.path, 'a'))..writeAsStringSync('aaaa');
        final b = File(p.join(root.path, 'b'))..writeAsStringSync('bbbb');
        final c = File(p.join(root.path, 'c'))..writeAsStringSync('cccc');
        final stage = Directory(p.join(root.path, 'race'));
        final service = BackupFileService();
        final progress = <int>[];
        final blobs = await BackupFileService(expandedSizeLimitBytes: limit)
            .stageSourceFiles(
              {
                'attachments/a': a,
                'attachments/b': _ChangingSource(b),
                'attachments/c': c,
              },
              stage,
              onProgress: (value) => progress.add(value.processedItems!),
            );
        for (final blob in blobs.values) {
          final actual = await BackupBlob.inspect(blob.file);
          expect(actual.digest, blob.digest);
          expect(actual.length, blob.length);
        }
        expect(
          blobs['attachments/b']!.file.path,
          blobs['attachments/a']!.file.path,
        );
        expect(await stage.list().toList(), hasLength(2));
        expect(progress, [1, 2, 3]);
        final database = await BackupBlob.inspect(a);
        final manifest = BackupManifest(
          version: BackupManifest.currentVersion,
          appVersion: '1.5.227',
          createdAt: DateTime.utc(2026, 11, 7),
          platform: 'linux',
          schemaVersion: 8,
          statistics: const BackupStatistics(
            foldersCount: 0,
            systemPromptsCount: 0,
            conversationsCount: 0,
            messagesCount: 0,
            attachmentsCount: 3,
            attachmentsSizeBytes: 12,
          ),
          checksums: {
            'database': 'sha256:${database.digest}',
            for (final entry in blobs.entries)
              entry.key: 'sha256:${entry.value.digest}',
          },
        );
        final archive = await service.createArchiveFile(
          target: File(p.join(root.path, 'archive.zip')),
          manifest: manifest,
          files: {'database.sqlite': database, ...blobs},
          preferences: const {},
        );
        final restored = await service.extractArchiveFile(
          archive,
          Directory(p.join(root.path, 'restored')),
        );
        expect(await restored.attachments['a']!.file.readAsString(), 'aaaa');
        expect(await restored.attachments['b']!.file.readAsString(), 'aaaa');
        expect(await restored.attachments['c']!.file.readAsString(), 'cccc');
      },
    );
  }

  test(
    'sweep nyyi6 budgets unique retained bytes and avoids duplicate copies',
    () async {
      final a = File(p.join(root.path, 'a'));
      final b = File(p.join(root.path, 'b'));
      await a.writeAsBytes(List.filled(80, 7));
      await b.writeAsBytes(List.filled(80, 7));
      final stage = Directory(p.join(root.path, 'stage'));
      final service = BackupFileService(expandedSizeLimitBytes: 128);
      final blobs = await service.stageSourceFiles({'a': a, 'b': b}, stage);
      expect(blobs.keys, ['a', 'b']);
      expect(blobs['a']!.length, 80);
      expect(blobs['b']!.digest, blobs['a']!.digest);
      expect(await stage.list().toList(), hasLength(1));
      expect(blobs['b']!.file.path, blobs['a']!.file.path);

      await b.writeAsBytes(List.filled(80, 8));
      await expectLater(
        service.stageSourceFiles({
          'a': a,
          'b': b,
        }, Directory(p.join(root.path, 'distinct'))),
        throwsA(
          isA<BackupException>().having(
            (error) => error.type,
            'type',
            BackupErrorType.sizeLimitExceeded,
          ),
        ),
      );
    },
  );
}
