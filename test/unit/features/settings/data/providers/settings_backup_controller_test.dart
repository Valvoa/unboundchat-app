// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/services/backup/backup_file_service.dart';
import 'package:unboundchat/services/backup/backup_service.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/backup/cloud_providers/google_drive_provider.dart';
import 'package:unboundchat/services/backup/cloud_providers/s3_backup_provider.dart';

import '../../../../../helpers/backup_retention_paths.dart';

final _currentBackupServiceProvider = StateProvider<BackupService>(
  (ref) => throw StateError('Test backup service was not configured'),
);

class _MockBackupService extends Mock implements BackupService {}

class _MockGoogleDriveProvider extends Mock implements GoogleDriveProvider {}

class _MockS3BackupProvider extends Mock implements S3BackupProvider {}

void main() {
  test(
    'a composite read remains bound to its starting account service',
    () async {
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);

      final serviceA = _MockBackupService();
      final serviceB = _MockBackupService();
      final googleDriveA = _MockGoogleDriveProvider();
      final googleDriveB = _MockGoogleDriveProvider();
      final cachedUser = Completer<CloudUserInfo?>();

      when(() => serviceA.googleDrive).thenReturn(googleDriveA);
      when(() => serviceB.googleDrive).thenReturn(googleDriveB);
      when(
        () => googleDriveA.getCachedUserInfo(),
      ).thenAnswer((_) => cachedUser.future);
      when(() => googleDriveA.isAuthenticated()).thenAnswer((_) async => false);
      when(() => googleDriveB.isAuthenticated()).thenAnswer((_) async => false);

      final container = ProviderContainer(
        overrides: [
          _currentBackupServiceProvider.overrideWith((ref) => serviceA),
          backupServiceProvider.overrideWith(
            (ref) => ref.watch(_currentBackupServiceProvider),
          ),
        ],
      );
      addTearDown(container.dispose);

      final snapshotFuture = container
          .read(settingsBackupControllerProvider)
          .getGoogleDriveSnapshot();
      container.read(_currentBackupServiceProvider.notifier).state = serviceB;
      cachedUser.complete(null);

      final snapshot = await snapshotFuture;

      expect(snapshot.isConnected, isFalse);
      verify(() => googleDriveA.isAuthenticated()).called(1);
      verifyNever(() => googleDriveB.isAuthenticated());
    },
  );

  test(
    'manual S3 retention deletes only old backups owned by this installation',
    () async {
      await useEmptyBackupPartition();
      SharedPreferences.setMockInitialValues(<String, Object>{});
      final marker = await BackupFileService.getOrCreateOwnershipMarker();
      const otherMarker = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';
      final now = DateTime.utc(2026, 7, 26, 12);
      final provider = _MockS3BackupProvider();
      final backupService = _MockBackupService();
      when(() => backupService.s3).thenReturn(provider);
      when(() => provider.listBackups()).thenAnswer(
        (_) async => [
          CloudBackupInfo(
            id: 'own-new',
            fileName:
                'unboundchat_backup_${marker}_20260726_120000.unboundbackup',
            createdAt: now,
            fileSize: 1,
            providerType: CloudProviderType.s3,
          ),
          CloudBackupInfo(
            id: 'other-device',
            fileName:
                'unboundchat_backup_${otherMarker}_20260725_120000.unboundbackup',
            createdAt: now.subtract(const Duration(days: 1)),
            fileSize: 1,
            providerType: CloudProviderType.s3,
          ),
          CloudBackupInfo(
            id: 'unknown-origin',
            fileName: 'unboundchat_backup_20260724_120000.unboundbackup',
            createdAt: now.subtract(const Duration(days: 2)),
            fileSize: 1,
            providerType: CloudProviderType.s3,
          ),
          CloudBackupInfo(
            id: 'own-old',
            fileName:
                'unboundchat_backup_${marker}_20260723_120000.unboundbackup',
            createdAt: now.subtract(const Duration(days: 3)),
            fileSize: 1,
            providerType: CloudProviderType.s3,
          ),
        ],
      );
      when(() => provider.deleteBackup(any())).thenAnswer((_) async {});

      final container = ProviderContainer(
        overrides: [backupServiceProvider.overrideWithValue(backupService)],
      );
      addTearDown(container.dispose);

      await container
          .read(settingsBackupControllerProvider)
          .cleanupOldRemoteBackups(
            providerType: CloudProviderType.s3,
            keepCount: 1,
          );

      verify(() => provider.deleteBackup('own-old')).called(1);
      verifyNever(() => provider.deleteBackup('own-new'));
      verifyNever(() => provider.deleteBackup('other-device'));
      verifyNever(() => provider.deleteBackup('unknown-origin'));
    },
  );
}
