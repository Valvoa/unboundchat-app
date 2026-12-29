// SPDX-License-Identifier: MIT
import 'dart:io';
import 'dart:isolate';
import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:archive/archive.dart';
import 'package:unboundchat/services/backup/backup_blob.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';

BackupManifest _manifest() => BackupManifest(
  version: BackupManifest.currentVersion,
  appVersion: '1.0.0',
  createdAt: DateTime.utc(2026, 10, 6),
  platform: 'linux',
  schemaVersion: 8,
  statistics: const BackupStatistics(
    foldersCount: 0,
    systemPromptsCount: 0,
    conversationsCount: 0,
    messagesCount: 0,
    attachmentsCount: 1,
    attachmentsSizeBytes: 320 * 1024 * 1024,
  ),
  checksums: const {},
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late Directory root;
  setUp(() async {
    root = await (Directory(
      'build/test-tmp',
    )..createSync(recursive: true)).createTemp('stream-');
    BackupBuffers.reset();
  });
  tearDown(() async {
    expect(BackupBuffers.bufferedBytes, 0);
    await root.delete(recursive: true);
  });

  test(
    'S4 320 MiB disk capture, archive and extraction use small buffers',
    () async {
      final file = File('${root.path}/attachment');
      final output = await file.open(mode: FileMode.write);
      final chunk = Uint8List(64 * 1024);
      for (var i = 0; i < chunk.length; i++) {
        chunk[i] = i % 251;
      }
      try {
        for (var i = 0; i < 5120; i++) {
          await output.writeFrom(chunk);
        }
      } finally {
        await output.close();
      }
      final service = BackupFileService();
      // The byte-backed path is unchanged and reproduces the original refusal.
      await expectLater(
        service.readSourceFiles({'big': file}),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.sizeLimitExceeded,
          ),
        ),
      );
      final captured = await service.stageSourceFiles({
        'big': file,
      }, Directory('${root.path}/capture'));
      expect(captured['big']!.length, 320 * 1024 * 1024);
      final db = File('${root.path}/db')..writeAsBytesSync([1, 2, 3]);
      final archive = await service.createArchiveFile(
        target: File('${root.path}/archive.zip'),
        manifest: _manifest(),
        files: {
          'database.sqlite': await BackupBlob.inspect(db),
          'attachments/big': captured['big']!,
        },
        preferences: const {},
      );
      final extracted = await service.extractArchiveFile(
        archive,
        Directory('${root.path}/extract'),
      );
      expect(extracted.attachments['big']!.length, captured['big']!.length);
      expect(extracted.attachments['big']!.digest, captured['big']!.digest);
      expect(BackupBuffers.peakBufferedBytes, lessThan(4 * 1024 * 1024));
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'S4 old writers and new disk reader agree for all envelope versions',
    () async {
      final files = BackupFileService();
      final crypto = BackupEncryptionService();
      final zip = await files.createArchive(
        manifest: _manifest(),
        databaseData: Uint8List.fromList([1, 2, 3]),
        encryptedApiKeys: '',
        preferences: const {},
        attachments: {
          'old': Uint8List.fromList([4, 5, 6]),
        },
      );
      // Earlier ZIP writers also compressed entries. Feed a multi-chunk
      // payload through the disk inflater, rather than only stored ZIP records.
      final deflatedPayload = Uint8List.fromList(
        List.generate(320 * 1024, (index) => index % 251),
      );
      final deflated = Archive()
        ..addFile(
          ArchiveFile.bytes(
            'manifest.json',
            utf8.encode(jsonEncode(_manifest().toJson())),
          ),
        )
        ..addFile(ArchiveFile.bytes('database.sqlite', [1, 2, 3]))
        ..addFile(ArchiveFile.bytes('preferences.json', utf8.encode('{}')))
        ..addFile(ArchiveFile.bytes('attachments/deflated', deflatedPayload));
      final compressed = File('${root.path}/compressed.zip');
      await compressed.writeAsBytes(ZipEncoder().encode(deflated));
      final inflated = await files.extractArchiveFile(
        compressed,
        Directory('${root.path}/compressed-entries'),
      );
      expect(
        await inflated.attachments['deflated']!.file.readAsBytes(),
        deflatedPayload,
      );
      final material = await crypto.createKeyMaterialFromPassphrase(
        'fixture-key',
      );
      final envelopes = [
        crypto.createUnencryptedBackup(archiveData: zip),
        await crypto.createLegacyEncryptedBackupForTesting(
          archiveData: zip,
          securityKey: 'fixture-key',
        ),
        await crypto.createWrappedEncryptedBackup(
          archiveData: zip,
          keyMaterial: material,
        ),
      ];
      for (var version = 0; version < envelopes.length; version++) {
        final envelope = File('${root.path}/old-$version')
          ..writeAsBytesSync(envelopes[version]);
        await crypto.consumeBackupFileScoped<void>(
          file: envelope,
          archive: File('${root.path}/zip-$version'),
          securityKey: 'fixture-key',
          consume: (archive, _) async {
            final extracted = await files.extractArchiveFile(
              archive,
              Directory('${root.path}/legacy-$version'),
            );
            expect(await extracted.databaseData.file.readAsBytes(), [1, 2, 3]);
            expect(await extracted.attachments['old']!.file.readAsBytes(), [
              4,
              5,
              6,
            ]);
          },
        );
        expect(File('${root.path}/zip-$version').existsSync(), isFalse);
      }
      final streamed = File('${root.path}/new');
      final source = File('${root.path}/zip-source')..writeAsBytesSync(zip);
      await crypto.createWrappedEncryptedBackupFileScoped(
        keyMaterial: material,
        target: streamed,
        buildArchive: (_) async => source,
      );
      expect(
        await crypto.extractBackupData(
          fileData: await streamed.readAsBytes(),
          securityKey: 'fixture-key',
        ),
        zip,
        reason: 'byte adapter accepts the chunked writer',
      );
    },
  );

  test('S4 disk extraction rejects CRC and local header corruption', () async {
    final files = BackupFileService();
    final good = await files.createArchive(
      manifest: _manifest(),
      databaseData: Uint8List.fromList([1, 2, 3]),
      encryptedApiKeys: '',
      preferences: const {},
      attachments: const {},
    );
    for (final fault in ['crc', 'header', 'truncate']) {
      final bytes = Uint8List.fromList(good);
      final local = ByteData.sublistView(bytes);
      if (fault == 'crc') {
        final start =
            30 +
            local.getUint16(26, Endian.little) +
            local.getUint16(28, Endian.little);
        bytes[start] ^= 1;
      } else if (fault == 'header') {
        bytes[0] ^= 1;
      }
      final file = File('${root.path}/zip-$fault');
      await file.writeAsBytes(
        fault == 'truncate' ? bytes.sublist(0, bytes.length - 1) : bytes,
      );
      final stage = Directory('${root.path}/bad-$fault');
      await expectLater(
        files.extractArchiveFile(file, stage),
        throwsA(isA<BackupException>()),
      );
      expect(stage.existsSync() ? stage.listSync() : [], isEmpty);
    }
  });

  test('S4 legacy GCM streams across block and chunk boundaries', () async {
    final crypto = BackupEncryptionService();
    final material = await crypto.createKeyMaterialFromPassphrase('legacy');
    for (final length in [0, 1, 15, 16, 17, 65535, 65536, 65537, 131073]) {
      final plain = Uint8List.fromList(
        List.generate(length, (index) => index % 251),
      );
      final bytes = await crypto.createWrappedEncryptedBackup(
        archiveData: plain,
        keyMaterial: material,
      );
      final file = File('${root.path}/legacy-$length');
      await file.writeAsBytes(bytes);
      final stage = File('${root.path}/legacy-plain');
      await crypto.consumeBackupFileScoped<void>(
        file: file,
        archive: stage,
        securityKey: 'legacy',
        consume: (archive, keys) async {
          expect(await archive.readAsBytes(), plain);
        },
      );
      expect(
        BackupBuffers.lastCryptoWorkerIsolate,
        isNot(Isolate.current.hashCode),
      );
      expect(stage.existsSync(), isFalse);
      bytes[bytes.length - 1] ^= 1;
      await file.writeAsBytes(bytes);
      var admitted = false;
      await expectLater(
        crypto.consumeBackupFileScoped<void>(
          file: file,
          archive: stage,
          securityKey: 'legacy',
          consume: (archive, keys) async {
            admitted = true;
          },
        ),
        throwsA(isA<BackupException>()),
      );
      expect(admitted, isFalse);
      expect(stage.existsSync(), isFalse);
    }
    expect(BackupBuffers.peakBufferedBytes, lessThan(1024 * 1024));
  });

  test(
    'S4 corruption, truncation and wrong key never admit the consumer',
    () async {
      final crypto = BackupEncryptionService();
      final material = await crypto.createKeyMaterialFromPassphrase(
        'fixture-key',
      );
      final source = File('${root.path}/source')
        ..writeAsBytesSync(Uint8List(1024 * 1024));
      final good = File('${root.path}/good');
      await crypto.createWrappedEncryptedBackupFileScoped(
        keyMaterial: material,
        target: good,
        buildArchive: (_) async => source,
      );
      for (final fault in ['wrong-key', 'truncate', 'corrupt', 'append']) {
        final file = await good.copy('${root.path}/$fault');
        final handle = await file.open(mode: FileMode.append);
        try {
          if (fault == 'truncate') {
            await handle.truncate(await handle.length() - 3);
          }
          if (fault == 'corrupt') {
            await handle.setPosition(await handle.length() - 100);
            await handle.writeByte(9);
          }
          if (fault == 'append') await handle.writeByte(9);
        } finally {
          await handle.close();
        }
        var applied = false;
        final archive = File('${root.path}/plaintext-$fault');
        await expectLater(
          crypto.consumeBackupFileScoped<void>(
            file: file,
            archive: archive,
            securityKey: fault == 'wrong-key' ? 'wrong' : 'fixture-key',
            consume: (_, _) async {
              applied = true;
            },
          ),
          throwsA(isA<BackupException>()),
        );
        expect(applied, isFalse);
        expect(archive.existsSync(), isFalse);
      }
    },
  );

  test(
    'S4 cancelled chunk writes and decryption remove their partial files',
    () async {
      final crypto = BackupEncryptionService();
      final material = await crypto.createKeyMaterialFromPassphrase(
        'fixture-key',
      );
      final source = File('${root.path}/source')
        ..writeAsBytesSync(Uint8List(4 * 1024 * 1024));
      final target = File('${root.path}/cancelled');
      var chunks = 0;
      void cancel() {
        if (++chunks == 12) {
          throw const BackupException(
            'Backup creation cancelled',
            BackupErrorType.cancelled,
          );
        }
      }

      await expectLater(
        crypto.createWrappedEncryptedBackupFileScoped(
          keyMaterial: material,
          target: target,
          buildArchive: (_) async => source,
          check: cancel,
        ),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.cancelled,
          ),
        ),
      );
      expect(target.existsSync(), isFalse);
      final good = File('${root.path}/good');
      await crypto.createWrappedEncryptedBackupFileScoped(
        keyMaterial: material,
        target: good,
        buildArchive: (_) async => source,
      );
      chunks = 0;
      var applied = false;
      final archive = File('${root.path}/plaintext');
      await expectLater(
        crypto.consumeBackupFileScoped<void>(
          file: good,
          archive: archive,
          keyMaterial: material,
          check: cancel,
          consume: (_, _) async {
            applied = true;
          },
        ),
        throwsA(isA<BackupException>()),
      );
      expect(applied, isFalse);
      expect(archive.existsSync(), isFalse);
      expect(source.lengthSync(), 4 * 1024 * 1024);
    },
  );
  test(
    'v4 authenticates framing, order, metadata and format version',
    () async {
      final crypto = BackupEncryptionService();
      final material = await crypto.createKeyMaterialFromPassphrase(
        'tamper-key',
      );
      final source = File('${root.path}/plain');
      await source.writeAsBytes(Uint8List(3 * 65536));
      final good = File('${root.path}/sealed');
      await crypto.createWrappedEncryptedBackupFileScoped(
        keyMaterial: material,
        target: good,
        buildArchive: (_) async => source,
      );
      expect(
        BackupBuffers.lastCryptoWorkerIsolate,
        isNot(Isolate.current.hashCode),
      );
      final bytes = await good.readAsBytes();
      final start = 12 + ByteData.sublistView(bytes).getUint32(8);
      final records = <Uint8List>[];
      var offset = start;
      while (offset < bytes.length) {
        final length = ByteData.sublistView(bytes).getUint32(offset + 4);
        records.add(
          Uint8List.sublistView(bytes, offset, offset + 9 + length + 16),
        );
        offset += 9 + length + 16;
      }
      Uint8List join(List<Uint8List> chunks) =>
          (BytesBuilder(copy: false)
                ..add(bytes.sublist(0, start))
                ..add(chunks.expand((chunk) => chunk).toList()))
              .takeBytes();
      final metadata = Uint8List.fromList(bytes);
      final raw = utf8.decode(metadata.sublist(12, start));
      final nonceStart =
          12 + raw.indexOf('"nonce_prefix":"') + '"nonce_prefix":"'.length;
      metadata[nonceStart] = metadata[nonceStart] == 65 ? 66 : 65;
      final corrupted = Uint8List.fromList(bytes);
      corrupted[start + records.first.length + 10] ^= 1;
      final firstBad = Uint8List.fromList(bytes)..[start + 10] ^= 1;
      final downgrade = Uint8List.fromList(bytes)..[7] = 3;
      final v3 = await crypto.createWrappedEncryptedBackup(
        archiveData: Uint8List.fromList([1, 2, 3]),
        keyMaterial: material,
      );
      v3[7] = 4;
      final faults = <String, Uint8List>{
        'boundary-cut': Uint8List.sublistView(
          bytes,
          0,
          start + records.first.length,
        ),
        'drop-final': join(records.sublist(0, records.length - 1)),
        'swap': join([records[1], records[0], ...records.skip(2)]),
        'duplicate': join([records[0], records[0], ...records.skip(2)]),
        'metadata': metadata,
        'corrupt-record': corrupted,
        'first-auth': firstBad,
        'v4-as-v3': downgrade,
        'v3-as-v4': v3,
        'wrong-key': bytes,
      };
      for (final entry in faults.entries) {
        final file = File('${root.path}/${entry.key}');
        await file.writeAsBytes(entry.value);
        final output = File('${root.path}/decoded');
        var admitted = false;
        await expectLater(
          crypto.consumeBackupFileScoped<void>(
            file: file,
            archive: output,
            securityKey: entry.key == 'wrong-key' ? 'wrong' : 'tamper-key',
            consume: (_, _) async {
              admitted = true;
            },
          ),
          throwsA(
            isA<BackupException>().having(
              (e) => e.type,
              'type',
              entry.key == 'first-auth' ||
                      entry.key == 'wrong-key' ||
                      entry.key == 'metadata' ||
                      entry.key == 'v4-as-v3'
                  ? BackupErrorType.invalidSecurityKey
                  : BackupErrorType.corruptedBackup,
            ),
          ),
          reason: entry.key,
        );
        expect(admitted, isFalse, reason: entry.key);
        expect(output.existsSync(), isFalse, reason: entry.key);
      }
    },
  );

  test(
    '64 and 320 MiB crypto runs use the same peak payload buffers',
    () async {
      final crypto = BackupEncryptionService();
      final material = await crypto.createKeyMaterialFromPassphrase(
        'scaling-key',
      );
      final peaks = <int>[];
      for (final mib in [64, 320]) {
        BackupBuffers.reset();
        final file = File('${root.path}/source-$mib');
        final handle = await file.open(mode: FileMode.write);
        try {
          await handle.truncate(mib * 1024 * 1024);
        } finally {
          await handle.close();
        }
        final target = File('${root.path}/envelope-$mib');
        await crypto.createWrappedEncryptedBackupFileScoped(
          keyMaterial: material,
          target: target,
          buildArchive: (_) async => file,
        );
        expect(
          BackupBuffers.lastCryptoWorkerIsolate,
          isNot(Isolate.current.hashCode),
        );
        await crypto.consumeBackupFileScoped<void>(
          file: target,
          archive: File('${root.path}/decoded'),
          keyMaterial: material,
          consume: (plain, _) async {
            expect(await plain.length(), mib * 1024 * 1024);
          },
        );
        peaks.add(BackupBuffers.peakBufferedBytes);
        await file.delete();
        await target.delete();
      }
      expect(peaks[1], peaks[0]);
      expect(peaks[1], lessThan(1024 * 1024));
      stdout.writeln(
        'S4 crypto peak buffers: 64 MiB=${peaks[0]}, 320 MiB=${peaks[1]}',
      );
    },
    timeout: const Timeout(Duration(minutes: 5)),
  );

  test(
    'creation rejects an incomplete inventory before writing bytes',
    () async {
      final service = BackupFileService();
      final db = File('${root.path}/db')..writeAsBytesSync([1, 2, 3]);
      final agent = await BackupBlob.inspect(db);
      final output = File('${root.path}/bad-inventory.zip');
      await expectLater(
        service.createArchiveFile(
          target: output,
          manifest: _manifest(),
          files: {
            'database.sqlite': agent,
            'project_vaults/__agent_files/workspace-1': agent,
          },
          preferences: const {},
        ),
        throwsA(
          isA<BackupException>().having(
            (e) => e.type,
            'type',
            BackupErrorType.checksumMismatch,
          ),
        ),
      );
      expect(output.existsSync(), isFalse);
    },
  );
}
