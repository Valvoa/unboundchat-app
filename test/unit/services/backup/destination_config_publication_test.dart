// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

class _Storage extends SecureStorageService {
  final values = <String, String>{};
  bool rejectWrites = false;
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async {
    if (rejectWrites) throw StateError('credential-private-marker');
    values[key] = value;
  }

  @override
  Future<void> delete(String key) async => values.remove(key);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late _Storage storage;
  late List<String> logs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    storage = _Storage();
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() => AppLogger.instance.clearSessionSink());

  test(
    'complete destination records remain isolated by account namespace',
    () async {
      FlutterSecureStorage.setMockInitialValues({});
      final storageA = SecureStorageService(
        localDataIdentity: LocalDataIdentity.authenticated('account-a'),
      );
      final storageB = SecureStorageService(
        localDataIdentity: LocalDataIdentity.authenticated('account-b'),
      );
      final s3A = S3BackupProvider(secureStorage: storageA);
      final s3B = S3BackupProvider(secureStorage: storageB);
      const config = S3BackupConfig(
        endpoint: 'https://example.test',
        region: 'test',
        bucket: 'test',
      );
      await s3A.saveConfig(
        config: config,
        credentials: const S3BackupCredentials(
          accessKeyId: 'account-a-id',
          secretAccessKey: 'account-a-secret',
        ),
      );
      expect(await s3B.getConfig(), isNull);
      expect(await s3B.getCredentials(), isNull);
      final networkA = NetworkShareBackupProvider(secureStorage: storageA);
      final networkB = NetworkShareBackupProvider(secureStorage: storageB);
      await networkA.saveConfig(
        config: const NetworkShareBackupConfig(host: 'host', share: 'share'),
        credentials: const NetworkShareCredentials(
          username: 'account-a',
          password: 'account-a-password',
        ),
      );
      expect(await networkB.getConfig(), isNull);
      expect((await networkB.getCredentials()).password, isNull);
    },
  );

  test(
    'S3 failed persistence preserves previous config and all credentials after restart',
    () async {
      final provider = S3BackupProvider(secureStorage: storage);
      const previous = S3BackupConfig(
        endpoint: 'https://old.example.test',
        region: 'old',
        bucket: 'old',
      );
      const replacement = S3BackupConfig(
        endpoint: 'https://new.example.test',
        region: 'new',
        bucket: 'new',
      );
      await provider.saveConfig(
        config: previous,
        credentials: const S3BackupCredentials(
          accessKeyId: 'old-id',
          secretAccessKey: 'old-secret',
          sessionToken: 'old-token',
        ),
      );
      storage.rejectWrites = true;
      await expectLater(
        provider.saveConfig(
          config: replacement,
          credentials: const S3BackupCredentials(
            accessKeyId: 'new-id',
            secretAccessKey: 'new-secret',
          ),
        ),
        throwsStateError,
      );
      final reopened = S3BackupProvider(secureStorage: storage);
      expect((await reopened.getConfig())!.toJson(), previous.toJson());
      final credentials = (await reopened.getCredentials())!;
      expect(credentials.accessKeyId, 'old-id');
      expect(credentials.secretAccessKey, 'old-secret');
      expect(credentials.sessionToken, 'old-token');
      expect(
        logs.any((line) => line.contains('backup.s3_config.failed')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('credential-private-marker')));
    },
  );

  test(
    'network share failed persistence preserves previous config and credentials after restart',
    () async {
      final provider = NetworkShareBackupProvider(secureStorage: storage);
      const previous = NetworkShareBackupConfig(
        host: 'old-host',
        share: 'old-share',
      );
      const replacement = NetworkShareBackupConfig(
        host: 'new-host',
        share: 'new-share',
      );
      await provider.saveConfig(
        config: previous,
        credentials: const NetworkShareCredentials(
          domain: 'old-domain',
          username: 'old-user',
          password: 'old-password',
        ),
      );
      storage.rejectWrites = true;
      await expectLater(
        provider.saveConfig(
          config: replacement,
          credentials: const NetworkShareCredentials(
            domain: 'new-domain',
            username: 'new-user',
            password: 'new-password',
          ),
        ),
        throwsStateError,
      );
      final reopened = NetworkShareBackupProvider(secureStorage: storage);
      expect((await reopened.getConfig())!.toJson(), previous.toJson());
      final credentials = await reopened.getCredentials();
      expect(credentials.domain, 'old-domain');
      expect(credentials.username, 'old-user');
      expect(credentials.password, 'old-password');
      expect(
        logs.any((line) => line.contains('backup.network_share_config.failed')),
        isTrue,
      );
      expect(logs.join(), isNot(contains('credential-private-marker')));
    },
  );

  test(
    'legacy S3 remains readable and preserved credentials survive publication and removal',
    () async {
      const previous = S3BackupConfig(
        endpoint: 'https://legacy.example.test',
        region: 'legacy',
        bucket: 'legacy',
      );
      SharedPreferences.setMockInitialValues({
        S3BackupConfig.prefsKey: jsonEncode(previous.toJson()),
      });
      storage.values.addAll({
        S3BackupConfig.accessKeyIdKey: 'legacy-id',
        S3BackupConfig.secretAccessKeyKey: 'legacy-secret',
      });
      final provider = S3BackupProvider(secureStorage: storage);
      expect((await provider.getConfig())!.bucket, 'legacy');
      await provider.saveConfig(
        config: previous,
        credentials: const S3BackupCredentials(
          accessKeyId: '',
          secretAccessKey: '',
        ),
        preserveExistingCredentials: true,
      );
      expect(
        (await provider.getCredentials())!.secretAccessKey,
        'legacy-secret',
      );
      await provider.clearConfig();
      expect(await provider.getConfig(), isNull);
      expect(await provider.getCredentials(), isNull);
    },
  );
}
