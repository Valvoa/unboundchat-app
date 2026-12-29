// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/l10n/app_localizations_en.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/logging/log_events.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';
import 'package:unboundchat/shared/providers/subscription_presentation_provider.dart';

import '../../helpers/test_app.dart';

class _Controller extends Mock implements SettingsBackupController {}

class _IdleDrive extends GoogleDriveStateNotifier {
  @override
  GoogleDriveState build() => const GoogleDriveState();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

  final validMaterial = jsonEncode({
    'version': 1,
    'kdf_version': 1,
    'kdf': 'argon2id',
    'memory_kib': 19456,
    'iterations': 2,
    'parallelism': 1,
    'key_length': 32,
    'salt': base64Encode(List<int>.filled(32, 1)),
    'passphrase_wrapping_key': base64Encode(List<int>.filled(32, 2)),
    'device_wrapping_key': base64Encode(List<int>.filled(32, 3)),
  });
  for (final scenario in ['malformed', 'empty', 'absent', 'disabled']) {
    final corrupt = scenario == 'malformed' || scenario == 'empty';
    final material = switch (scenario) {
      'malformed' => '{synthetic malformed secret',
      'empty' => '',
      'disabled' => validMaterial,
      _ => null,
    };
    testWidgets('local backup admission with $scenario key material', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({
        'backup_encryption_enabled': corrupt,
      });
      PlatformUI.debugIsDesktopOverride = false;
      addTearDown(() => PlatformUI.debugIsDesktopOverride = null);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
            // Migration cleanup may delete obsolete legacy slots, but may never
            // replace the authoritative material during this read.
            if (call.method == 'delete') return null;
            expect(call.method, 'read');
            final args = call.arguments as Map;
            return args['key'] == 'backup_v3_key_material' ? material : null;
          });
      addTearDown(
        () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null),
      );
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 3600);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);
      final controller = _Controller();
      var creates = 0;
      when(
        () => controller.createBackup(
          backupToLocal: true,
          backupToCloud: false,
          keyMaterial: null,
          onProgress: any(named: 'onProgress'),
          customPath: null,
        ),
      ).thenAnswer((_) async {
        creates++;
        return BackupResult.failure(
          'synthetic unexpected capture',
          BackupErrorType.unknown,
        );
      });

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            settingsBackupControllerProvider.overrideWithValue(controller),
            secureStorageProvider.overrideWithValue(SecureStorageService()),
            googleDriveStateProvider.overrideWith(_IdleDrive.new),
            s3BackupSnapshotProvider.overrideWith(
              (_) async => const SettingsRemoteBackupSnapshot<S3BackupConfig>(
                isConnected: false,
              ),
            ),
            networkShareBackupSnapshotProvider.overrideWith(
              (_) async =>
                  const SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
                    isConnected: false,
                  ),
            ),
            comprehensiveBackupInfoProvider.overrideWith(
              (_) async => const LastBackupInfo(),
            ),
            estimatedBackupSizeProvider.overrideWith(
              (_) async => const BackupStatistics(
                foldersCount: 0,
                systemPromptsCount: 0,
                conversationsCount: 0,
                messagesCount: 0,
                attachmentsCount: 0,
                attachmentsSizeBytes: 0,
              ),
            ),
            sharedFeatureUnlockedProvider.overrideWith((_, _) => true),
          ],
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(BackupSettingsScreen)),
      );
      await tester.ensureVisible(find.text(AppLocalizationsEn().backupNow));
      await tester.tap(find.text(AppLocalizationsEn().backupNow));
      await tester.pumpAndSettle();

      expect(creates, corrupt ? 0 : 1);
      final state = container.read(backupEncryptionStateProvider);
      expect(state.isResolved, !corrupt);
      if (!corrupt) {
        expect(state.isEncryptionEnabled, isFalse);
        expect(state.hasEncryptionKey, scenario == 'disabled');
      }
      expect(
        find.text(
          AppLocalizationsEn().backupFailed(AppLocalizationsEn().unknownError),
        ),
        findsOneWidget,
      );
      expect(
        lines.where(
          (line) =>
              line.contains(LogEvents.backupEncryptionResolutionFailed.id) &&
              line.contains(
                'errorCode=backup_encryption_configuration_read_failed',
              ),
        ),
        hasLength(corrupt ? 1 : 0),
      );
      expect(
        lines.where((line) => line.contains('synthetic malformed secret')),
        isEmpty,
      );
    });
  }
}
