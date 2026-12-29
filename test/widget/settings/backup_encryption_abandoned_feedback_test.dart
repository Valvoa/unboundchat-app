// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';

final _currentStorageProvider = StateProvider<SecureStorageService>(
  (ref) => throw StateError('Test storage was not configured'),
);

class _IdleGoogleDriveStateNotifier extends GoogleDriveStateNotifier {
  @override
  GoogleDriveState build() => const GoogleDriveState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets(
    'stale encryption update after durable key write shows no failure',
    (tester) async {
      final originalStorage = MockSecureStorageService();
      final replacementStorage = MockSecureStorageService();
      final releaseSave = Completer<void>();
      var durableWriteCompleted = false;

      for (final storage in [originalStorage, replacementStorage]) {
        when(
          () => storage.localDataIdentity,
        ).thenReturn(const LocalDataIdentity.guest());
        when(
          () => storage.hasBackupEncryptionKey(),
        ).thenAnswer((_) async => false);
      }
      when(() => originalStorage.saveBackupEncryptionKey(any())).thenAnswer((
        _,
      ) async {
        durableWriteCompleted = true;
        await releaseSave.future;
      });

      await tester.pumpWidget(
        createTestApp(
          child: const BackupSettingsScreen(),
          overrides: [
            _currentStorageProvider.overrideWith((ref) => originalStorage),
            secureStorageProvider.overrideWith(
              (ref) => ref.watch(_currentStorageProvider),
            ),
            googleDriveStateProvider.overrideWith(
              _IdleGoogleDriveStateNotifier.new,
            ),
            s3BackupSnapshotProvider.overrideWith(
              (ref) async => const SettingsRemoteBackupSnapshot<S3BackupConfig>(
                isConnected: false,
              ),
            ),
            networkShareBackupSnapshotProvider.overrideWith(
              (ref) async =>
                  const SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
                    isConnected: false,
                  ),
            ),
            comprehensiveBackupInfoProvider.overrideWith(
              (ref) async => const LastBackupInfo(),
            ),
            estimatedBackupSizeProvider.overrideWith(
              (ref) async => const BackupStatistics(
                foldersCount: 0,
                systemPromptsCount: 0,
                conversationsCount: 0,
                messagesCount: 0,
                attachmentsCount: 0,
                attachmentsSizeBytes: 0,
              ),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();

      await tester.tap(find.text('Encrypt Backup'));
      await tester.pumpAndSettle();
      final passwordFields = find.byType(TextField);
      expect(passwordFields, findsNWidgets(2));
      await tester.enterText(passwordFields.at(0), 'new-password');
      await tester.enterText(passwordFields.at(1), 'new-password');
      await tester.tap(find.text('OK'));
      await tester.pump();

      expect(durableWriteCompleted, isTrue);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(BackupSettingsScreen)),
      );
      container.read(_currentStorageProvider.notifier).state =
          replacementStorage;
      await tester.pump();

      releaseSave.complete();
      await tester.pumpAndSettle();

      expect(find.text('Failed to save: Unknown error'), findsNothing);
      expect(find.text('Encryption enabled'), findsNothing);
    },
  );
}
