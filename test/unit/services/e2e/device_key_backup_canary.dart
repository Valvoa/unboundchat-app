// SPDX-License-Identifier: MIT
import 'dart:convert';
import 'dart:io';

import 'package:archive/archive.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/services/backup/backup_encryption_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/e2e/device_key_store.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

/// Uses the existing full backup harness so this checks real archive bytes.
void registerDeviceKeyBackupCanary({
  required Future<BackupResult> Function() createBackup,
  required Map<String, String> Function() readSecureStorage,
}) {
  test('E2E private key canaries never enter backup files or logs', () async {
    final logs = <String>[];
    AppLogger.instance.installSessionSink(logs.add);
    addTearDown(AppLogger.instance.clearSessionSink);
    final store = DeviceKeyStore(identity: const LocalDataIdentity.guest());
    await store.loadOrCreate(createOwnerKey: true);
    await store.rotateEncryptionKey();
    final record = readSecureStorage()['e2e_device_keys_v1']!;
    final fields = jsonDecode(record) as Map<String, dynamic>;
    final privateSeeds = [
      for (final role in ['signing', 'encryption', 'owner', 'previous'])
        fields[role] as String,
    ];
    final result = await createBackup();
    expect(result.success, isTrue, reason: result.error);
    final archiveBytes = await BackupEncryptionService().extractBackupData(
      fileData: await File(result.filePath!).readAsBytes(),
    );
    final archive = ZipDecoder().decodeBytes(archiveBytes);
    expect(archive.files, isNotEmpty);
    for (final file in archive.files.where((file) => file.isFile)) {
      final bytes = file.content as List<int>;
      final text = latin1.decode(bytes);
      expect(text.contains('e2e_device_keys_v1'), isFalse);
      for (final seed in privateSeeds) {
        expect(
          text.contains(seed),
          isFalse,
          reason: 'Private seed entered ${file.name}',
        );
        expect(
          text.contains(latin1.decode(base64Decode(seed))),
          isFalse,
          reason: 'Raw private seed entered ${file.name}',
        );
      }
    }
    final logText = logs.join('\n');
    for (final seed in privateSeeds) {
      expect(logText.contains(seed), isFalse);
    }
    expect(logText.contains(record), isFalse);
    // Guest has no departure and no erasure authority; drop the fixture record.
    await DeviceKeyStore.platformStorage.delete(key: 'e2e_device_keys_v1');
  });
}
