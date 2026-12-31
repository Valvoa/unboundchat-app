// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/backup/cloud_providers/cloud_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/network_share_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';
import 'package:unboundchat/services/logging/app_logger.dart';

import '../../../helpers/backup_retention_paths.dart';

class _Service extends Mock implements BackupService {}

class _S3 extends Mock implements S3BackupProvider {}

class _Share extends Mock implements NetworkShareBackupProvider {}

class _Drive extends GoogleDriveProvider {
  _Drive(LocalDataIdentity identity, this.backups) : super(identity: identity);

  final List<CloudBackupInfo> backups;
  final deleted = <String>[];

  @override
  Future<List<CloudBackupInfo>> listBackups() async => backups;

  @override
  Future<void> deleteBackup(String fileId) async => deleted.add(fileId);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUp(useEmptyBackupPartition);
  final account = LocalDataIdentity.authenticated('retention-a');
  final other = LocalDataIdentity.authenticated('retention-b');
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'backup_installation_marker_v1': 'a' * 32,
    }),
  );

  Future<List<CloudBackupInfo>> listing() async {
    final rows = <CloudBackupInfo>[];
    for (final identity in [other, const LocalDataIdentity.guest(), account]) {
      for (var i = 0; i < 8; i++) {
        rows.add(
          CloudBackupInfo(
            id: '${identity.safeLabel}-$i',
            fileName: await BackupFileService(
              identity: identity,
            ).generateBackupFileName(),
            createdAt: DateTime.utc(2026, 11, 6).subtract(Duration(minutes: i)),
            fileSize: 1,
          ),
        );
      }
    }
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('backup_installation_marker_v1', 'b' * 32);
    rows.add(
      CloudBackupInfo(
        id: 'foreign-installation',
        fileName: await BackupFileService(
          identity: account,
        ).generateBackupFileName(),
        createdAt: DateTime.utc(2026, 1, 1),
        fileSize: 1,
      ),
    );
    await prefs.setString('backup_installation_marker_v1', 'a' * 32);
    for (final marker in ['', '${'a' * 32}_']) {
      rows.add(
        CloudBackupInfo(
          id: 'legacy-$marker',
          fileName: 'unboundchat_backup_${marker}20260101_120000.unboundbackup',
          createdAt: DateTime.utc(2026, 1, 1),
          fileSize: 1,
        ),
      );
    }
    rows.add(
      CloudBackupInfo(
        id: 'renamed',
        fileName: rows
            .lastWhere((row) => row.id == '${account.safeLabel}-0')
            .fileName
            .replaceFirst('.unboundbackup', ' (copy).unboundbackup'),
        createdAt: DateTime.utc(2026),
        fileSize: 1,
      ),
    );
    return rows;
  }

  for (final identity in [account, const LocalDataIdentity.guest()]) {
    test(
      'shared folder retains only own quota for ${identity.safeLabel}',
      () async {
        final root = await Directory.systemTemp.createTemp('shared-backups-');
        addTearDown(() => root.delete(recursive: true));
        final service = BackupFileService(identity: identity);
        final rows = await listing();
        // Earlier v2 names had the same ownership marker without a random suffix.
        final marker = await BackupFileService.getOrCreateOwnershipMarker(
          identity: identity,
        );
        final older = await service.saveBackupFile(
          Uint8List(1),
          'unboundchat_backup_${marker}_20260101_120000.unboundbackup',
          customPath: root.path,
        );
        await older.setLastModified(DateTime.utc(2026));
        final kept = <String>[];
        for (final row in rows) {
          final file = await service.saveBackupFile(
            Uint8List(1),
            row.fileName,
            customPath: root.path,
          );
          await file.setLastModified(row.createdAt);
          if (![
            for (var i = 3; i < 8; i++) '${identity.safeLabel}-$i',
          ].contains(row.id)) {
            kept.add(row.fileName);
          }
        }
        await service.cleanupOldBackups(3, customPath: root.path);
        final visible = await service.listLocalBackups(customPath: root.path);
        expect(visible.map((row) => row.fileName), unorderedEquals(kept));
      },
    );
  }

  final expected = [for (var i = 3; i < 8; i++) '${account.safeLabel}-$i'];
  for (final type in [CloudProviderType.s3, CloudProviderType.networkShare]) {
    test(
      'manual $type retention keeps captured account across listing await',
      () async {
        final backups = await listing();
        final service = _Service();
        final CloudProvider remote;
        if (type == CloudProviderType.s3) {
          final provider = _S3();
          when(() => service.s3).thenReturn(provider);
          remote = provider;
        } else {
          final provider = _Share();
          when(() => service.networkShare).thenReturn(provider);
          remote = provider;
        }
        final container = ProviderContainer(
          overrides: [backupServiceProvider.overrideWithValue(service)],
        );
        addTearDown(container.dispose);
        final identity = container.read(localDataIdentityProvider.notifier);
        identity.setForTesting(account);
        final pending = Completer<List<CloudBackupInfo>>();
        when(() => remote.listBackups()).thenAnswer((_) => pending.future);
        final deleted = <String>[];
        when(() => remote.deleteBackup(any())).thenAnswer((call) async {
          deleted.add(call.positionalArguments.single as String);
        });
        final lines = <String>[];
        AppLogger.instance.installSessionSink(lines.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final cleanup = container
            .read(settingsBackupControllerProvider)
            .cleanupOldRemoteBackups(providerType: type, keepCount: 3);
        identity.setForTesting(other);
        pending.complete(backups);
        await cleanup;
        expect(deleted, expected);
        expect(lines.join(), contains('mode=installation_account_v2'));
        expect(lines.join(), contains('ownedCount=8 protectedCount=20'));
        expect(lines.join(), isNot(contains(account.namespace!)));
      },
    );
  }

  test(
    'Drive retention binds its provider account and protects legacy names',
    () async {
      final drive = _Drive(account, await listing());
      await drive.cleanupOldBackups(3);
      expect(drive.deleted, expected);
    },
  );

  test(
    'markers are stable and distinct for concurrent account creation',
    () async {
      SharedPreferences.setMockInitialValues({});
      final markers = await Future.wait([
        for (final identity in [
          account,
          other,
          const LocalDataIdentity.guest(),
          account,
        ])
          BackupFileService.getOrCreateOwnershipMarker(identity: identity),
      ]);
      expect(markers[0], markers[3]);
      expect(markers.toSet(), hasLength(3));
      for (final marker in markers) {
        expect(marker, matches(RegExp(r'^v2_[0-9a-f]{64}$')));
        expect(marker, isNot(contains(account.namespace!)));
      }
    },
  );
}
