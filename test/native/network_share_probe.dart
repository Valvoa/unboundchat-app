// SPDX-License-Identifier: MIT
// Explicit local fixture probe. Run with SMB_AUDIT_HOST=127.0.0.1:<port>
// and the matching libsmb2-r7 directory in LD_LIBRARY_PATH. This file is not
// named *_test.dart because the ordinary gate has no local Samba fixture.
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dart_smb2/dart_smb2.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

class _FixtureStorage extends SecureStorageService {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async {
    values.remove(key);
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final host = Platform.environment['SMB_AUDIT_HOST'];
  if (host == null || !RegExp(r'^127\.0\.0\.1:\d+$').hasMatch(host)) {
    throw StateError(
      'This probe requires an explicitly selected loopback fixture',
    );
  }
  const credentials = NetworkShareCredentials(
    username: 'fixture',
    password: 'fixture-only',
  );

  test(
    'encrypted signed SMB backup round-trip, Unicode paths and confirmed deletion',
    () async {
      SharedPreferences.setMockInitialValues({});
      final provider = NetworkShareBackupProvider(
        secureStorage: _FixtureStorage(),
      );
      final path = 'audit-${DateTime.now().microsecondsSinceEpoch}/č雪';
      await provider.saveConfig(
        config: NetworkShareBackupConfig(
          host: host,
          share: 'fixture',
          remotePath: path,
          requireSigning: true,
          requireEncryption: true,
        ),
        credentials: credentials,
      );
      await provider.testConnection();
      final data = Uint8List.fromList(
        List.generate(2 * 1024 * 1024, (index) => index % 251),
      );
      final directory = await Directory.systemTemp.createTemp(
        'unboundchat-smb-probe-',
      );
      final file = File('${directory.path}/source');
      await file.writeAsBytes(data);
      final uploaded = <String>[];
      try {
        uploaded.add(
          await provider.uploadBackup(
            fileName: 'small${BackupFileService.backupExtension}',
            data: Uint8List.fromList([1, 2, 3]),
          ),
        );
        uploaded.add(
          await provider.uploadBackupFile(
            fileName: 'č雪${BackupFileService.backupExtension}',
            file: file,
          ),
        );
        final listed = await provider.listBackups();
        expect(listed.map((entry) => entry.id).toSet(), uploaded.toSet());
        final downloaded = await provider.downloadBackup(fileId: uploaded.last);
        expect(sha256.convert(downloaded), sha256.convert(data));
        final stream = await provider.downloadBackupStream(
          fileId: uploaded.last,
        );
        final streamed = BytesBuilder(copy: false);
        await for (final chunk in stream) {
          streamed.add(chunk);
        }
        expect(sha256.convert(streamed.takeBytes()), sha256.convert(data));
        await expectLater(
          provider.testConnection(
            credentials: const NetworkShareCredentials(
              username: 'fixture',
              password: 'wrong-fixture-only',
            ),
          ),
          throwsA(anything),
        );
      } finally {
        for (final fileId in uploaded) {
          await provider.deleteBackup(fileId);
        }
        await directory.delete(recursive: true);
      }
      expect(await provider.listBackups(), isEmpty);
    },
    timeout: const Timeout(Duration(minutes: 2)),
  );

  test(
    'native stream cancellation is an error and NUL cannot redirect a write',
    () async {
      final pool = await Smb2Pool.connect(
        host: host,
        share: 'fixture',
        user: credentials.username,
        password: credentials.password,
        workers: 1,
        timeoutSeconds: 5,
        signing: true,
        seal: true,
        version: Smb2Version.any3,
      );
      final path = 'cancel-${DateTime.now().microsecondsSinceEpoch}.bin';
      final bytes = Uint8List(4 * 1024 * 1024);
      try {
        await pool.writeFile(path, bytes);
        var progress = 0;
        await expectLater(
          pool
              .streamFile(
                path,
                chunkSize: 65536,
                onProgress: (received, total) => progress = received,
                isCanceled: () => progress > 0,
              )
              .drain<void>(),
          throwsA(isA<Smb2Exception>()),
        );
        expect(progress, greaterThan(0));
        expect(progress, lessThan(bytes.length));
        await expectLater(
          pool.writeFile('$path\u0000suffix', Uint8List.fromList([1])),
          throwsA(anything),
        );
        expect((await pool.stat(path)).size, bytes.length);
      } finally {
        await pool.deleteFile(path);
        await pool.disconnect();
      }
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
  test(
    'a file truncated during download fails instead of returning short success',
    () async {
      final pool = await Smb2Pool.connect(
        host: host,
        share: 'fixture',
        user: credentials.username,
        password: credentials.password,
        workers: 1,
        timeoutSeconds: 5,
        signing: true,
        seal: true,
        version: Smb2Version.any3,
      );
      final path = 'truncated-${DateTime.now().microsecondsSinceEpoch}.bin';
      final bytes = Uint8List(4 * 1024 * 1024);
      try {
        await pool.writeFile(path, bytes);
        var received = 0;
        Future<void> readInterrupted() async {
          await for (final chunk in pool.streamFile(path, chunkSize: 65536)) {
            received += chunk.length;
            await pool.truncate(path, 0);
          }
        }

        await expectLater(readInterrupted(), throwsA(isA<Smb2Exception>()));
        expect(received, greaterThan(0));
        expect(received, lessThan(bytes.length));
      } finally {
        await pool.deleteFile(path);
        await pool.disconnect();
      }
    },
    timeout: const Timeout(Duration(minutes: 1)),
  );
}
