// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_path_provider.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_toggle_row.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/storage/secure_storage_service.dart';

import '../../helpers/mock_services.dart';
import '../../helpers/test_app.dart';

class _KeyMaterial extends Mock implements BackupEncryptionKeyMaterial {}

class _Controller extends Mock implements SettingsBackupController {}

class _Path extends BackupPathNotifier {
  @override
  BackupPathState build() => const BackupPathState(isLoading: false);
}

class _Drive extends GoogleDriveStateNotifier {
  @override
  GoogleDriveState build() => const GoogleDriveState();
}

class _Settings extends ScheduledBackupSettingsNotifier {
  _Settings(this.settings);
  final ScheduledBackupSettings settings;
  @override
  ScheduledBackupSettings build() => settings;
}

class _Encryption extends BackupEncryptionStateNotifier {
  _Encryption(this.initial);
  final BackupEncryptionState initial;
  @override
  BackupEncryptionState build() => initial;
  void disableInFixture() => state = state.copyWith(isEncryptionEnabled: false);
  @override
  Future<void> waitForResolution() async {}
  @override
  Future<BackupEncryptionKeyMaterial?> getEncryptionKey() async =>
      _KeyMaterial();
}

List<Override> _baseOverrides({BackupTarget? excluded}) => [
  googleDriveStateProvider.overrideWith(_Drive.new),
  backupPathProvider.overrideWith(_Path.new),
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
  if (excluded != BackupTarget.s3)
    s3BackupSnapshotProvider.overrideWith(
      (_) async => const SettingsRemoteBackupSnapshot<S3BackupConfig>(
        isConnected: false,
      ),
    ),
  if (excluded != BackupTarget.networkShare)
    networkShareBackupSnapshotProvider.overrideWith(
      (_) async => const SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
        isConnected: false,
      ),
    ),
];

void main() {
  late List<String> logs;
  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlatformUI.debugIsDesktopOverride = false;
    logs = [];
    AppLogger.instance.installSessionSink(logs.add);
  });
  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
    AppLogger.instance.clearSessionSink();
  });

  for (final target in [BackupTarget.s3, BackupTarget.networkShare]) {
    testWidgets(
      'thrown $target save reaches failure feedback and reconciles snapshot',
      (tester) async {
        tester.view.physicalSize = const Size(1000, 2000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        const s3 = S3BackupConfig(
          endpoint: 'https://example.test',
          region: 'test',
          bucket: 'test',
        );
        const network = NetworkShareBackupConfig(host: 'host', share: 'share');
        registerFallbackValue(s3);
        registerFallbackValue(network);
        registerFallbackValue(
          const S3BackupCredentials(accessKeyId: '', secretAccessKey: ''),
        );
        registerFallbackValue(const NetworkShareCredentials());
        final controller = _Controller();
        when(
          () => controller.testS3Config(
            config: any(named: 'config'),
            credentials: any(named: 'credentials'),
            preserveExistingCredentials: true,
          ),
        ).thenAnswer((_) async => AuthResult.success());
        when(
          () => controller.testNetworkShareConfig(
            config: any(named: 'config'),
            credentials: any(named: 'credentials'),
            preserveExistingCredentials: true,
          ),
        ).thenAnswer((_) async => AuthResult.success());
        when(
          () => controller.saveS3Config(
            config: any(named: 'config'),
            credentials: any(named: 'credentials'),
            preserveExistingCredentials: true,
          ),
        ).thenThrow(StateError('credential-private-marker'));
        when(
          () => controller.saveNetworkShareConfig(
            config: any(named: 'config'),
            credentials: any(named: 'credentials'),
            preserveExistingCredentials: true,
          ),
        ).thenThrow(StateError('credential-private-marker'));
        var snapshots = 0;
        await tester.pumpWidget(
          createTestApp(
            child: const BackupSettingsScreen(),
            overrides: [
              ..._baseOverrides(excluded: target),
              settingsBackupControllerProvider.overrideWithValue(controller),
              scheduledBackupSettingsProvider.overrideWith(
                () => _Settings(
                  const ScheduledBackupSettings(targets: {BackupTarget.local}),
                ),
              ),
              backupEncryptionStateProvider.overrideWith(
                () =>
                    _Encryption(const BackupEncryptionState(isResolved: true)),
              ),
              if (target == BackupTarget.s3)
                s3BackupSnapshotProvider.overrideWith((_) async {
                  snapshots++;
                  return const SettingsRemoteBackupSnapshot<S3BackupConfig>(
                    isConnected: true,
                    config: s3,
                  );
                })
              else
                networkShareBackupSnapshotProvider.overrideWith((_) async {
                  snapshots++;
                  return const SettingsRemoteBackupSnapshot<
                    NetworkShareBackupConfig
                  >(isConnected: true, config: network);
                }),
            ],
          ),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(find.text('Edit'), 250);
        await tester.tap(find.text('Edit'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text('Save destination'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Save destination'));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
        expect(
          find.text('Could not configure backup destination: Unknown error'),
          findsOneWidget,
        );
        expect(snapshots, 2);
        expect(
          logs.any(
            (line) => line.contains(
              target == BackupTarget.s3
                  ? 'backup.s3_config.failed'
                  : 'backup.network_share_config.failed',
            ),
          ),
          isTrue,
        );
        expect(find.textContaining('credential-private-marker'), findsNothing);
        expect(logs.join(), isNot(contains('credential-private-marker')));
      },
    );
  }

  testWidgets(
    'unavailable encryption offers retry and recovers without restart',
    (tester) async {
      final storage = MockSecureStorageService();
      when(
        () => storage.localDataIdentity,
      ).thenReturn(const LocalDataIdentity.guest());
      var reads = 0;
      when(() => storage.hasBackupEncryptionKey()).thenAnswer((_) async {
        if (++reads == 1) {
          throw BackupEncryptionConfigurationReadException(
            cause: StateError('private-marker'),
          );
        }
        return false;
      });
      await tester.pumpWidget(
        createTestApp(
          child: const BackupSettingsScreen(),
          overrides: [
            ..._baseOverrides(),
            secureStorageProvider.overrideWithValue(storage),
            scheduledBackupSettingsProvider.overrideWith(
              () => _Settings(const ScheduledBackupSettings()),
            ),
          ],
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('Encryption not configured'), findsNothing);
      expect(find.text('Retry'), findsOneWidget);
      expect(
        logs.any(
          (line) => line.contains('backup.encryption_resolution.failed'),
        ),
        isTrue,
      );
      await tester.tap(find.text('Retry'));
      await tester.pumpAndSettle();
      expect(reads, 2);
      expect(find.text('Retry'), findsNothing);
      final row = tester.widget<SettingsToggleRow>(
        find.widgetWithText(SettingsToggleRow, 'Encrypt Backup'),
      );
      expect(row.onChanged, isNotNull);
      expect(row.value, isFalse);
    },
  );

  testWidgets(
    'an active persisted schedule becomes paused when encryption is disabled',
    (tester) async {
      final encryption = _Encryption(
        const BackupEncryptionState(
          isResolved: true,
          isEncryptionEnabled: true,
          hasEncryptionKey: true,
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          child: const BackupSettingsScreen(),
          overrides: [
            ..._baseOverrides(),
            scheduledBackupSettingsProvider.overrideWith(
              () => _Settings(const ScheduledBackupSettings(enabled: true)),
            ),
            backupEncryptionStateProvider.overrideWith(() => encryption),
          ],
        ),
      );
      await tester.pumpAndSettle();
      final finder = find.widgetWithText(
        SettingsToggleRow,
        'Automatic Backups',
      );
      await tester.scrollUntilVisible(finder, 300);
      expect(tester.widget<SettingsToggleRow>(finder).value, isTrue);
      encryption.disableInFixture();
      await tester.pumpAndSettle();
      final paused = tester.widget<SettingsToggleRow>(finder);
      expect(paused.value, isFalse);
      expect(paused.onChanged, isNull);
      final container = ProviderScope.containerOf(
        tester.element(find.byType(BackupSettingsScreen)),
      );
      expect(container.read(scheduledBackupSettingsProvider).enabled, isTrue);
      expect(
        container.read(backupEncryptionStateProvider).hasEncryptionKey,
        isTrue,
      );
    },
  );

  for (final enabled in [false, true]) {
    testWidgets(
      'retained key with encryption disabled pauses schedule enabled=$enabled',
      (tester) async {
        await tester.pumpWidget(
          createTestApp(
            child: const BackupSettingsScreen(),
            overrides: [
              ..._baseOverrides(),
              scheduledBackupSettingsProvider.overrideWith(
                () => _Settings(ScheduledBackupSettings(enabled: enabled)),
              ),
              backupEncryptionStateProvider.overrideWith(
                () => _Encryption(
                  const BackupEncryptionState(
                    isResolved: true,
                    hasEncryptionKey: true,
                  ),
                ),
              ),
            ],
          ),
        );
        await tester.pumpAndSettle();
        final finder = find.widgetWithText(
          SettingsToggleRow,
          'Automatic Backups',
        );
        await tester.scrollUntilVisible(finder, 300);
        final row = tester.widget<SettingsToggleRow>(finder);
        expect(
          logs.any(
            (line) =>
                line.contains('settings.scheduled_backup_settings.observed') &&
                line.contains('allowed=false'),
          ),
          isTrue,
        );
        expect(row.onChanged, isNull);
        expect(row.value, isFalse);
        expect(row.subtitle, isNotEmpty);
        final container = ProviderScope.containerOf(
          tester.element(find.byType(BackupSettingsScreen)),
        );
        expect(
          container.read(scheduledBackupSettingsProvider).enabled,
          enabled,
        );
      },
    );
  }

  for (final target in [BackupTarget.s3, BackupTarget.networkShare]) {
    for (final throwsRead in [false, true]) {
      testWidgets(
        'selected $target resolves before dispatch and aborts unavailable throws=$throwsRead',
        (tester) async {
          final controller = _Controller();
          final ready = Completer<bool>();
          await tester.pumpWidget(
            createTestApp(
              child: const BackupSettingsScreen(),
              overrides: [
                ..._baseOverrides(excluded: target),
                settingsBackupControllerProvider.overrideWithValue(controller),
                scheduledBackupSettingsProvider.overrideWith(
                  () => _Settings(
                    ScheduledBackupSettings(
                      targets: {BackupTarget.local, target},
                    ),
                  ),
                ),
                backupEncryptionStateProvider.overrideWith(
                  () => _Encryption(
                    const BackupEncryptionState(
                      isResolved: true,
                      isEncryptionEnabled: true,
                      hasEncryptionKey: true,
                    ),
                  ),
                ),
                if (target == BackupTarget.s3)
                  s3BackupSnapshotProvider.overrideWith(
                    (_) async => SettingsRemoteBackupSnapshot<S3BackupConfig>(
                      isConnected: await ready.future,
                    ),
                  )
                else
                  networkShareBackupSnapshotProvider.overrideWith(
                    (_) async =>
                        SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
                          isConnected: await ready.future,
                        ),
                  ),
              ],
            ),
          );
          await tester.pumpAndSettle();
          await tester.tap(find.text('Backup Now'));
          await tester.pump();
          // The old code silently dispatched a local-only backup here.
          verifyZeroInteractions(controller);
          expect(find.text('Backup complete'), findsNothing);
          if (throwsRead) {
            ready.completeError(StateError('private-marker'));
          } else {
            ready.complete(false);
          }
          await tester.pumpAndSettle();
          verifyZeroInteractions(controller);
          expect(find.textContaining('Backup failed:'), findsOneWidget);
          expect(
            logs.any(
              (line) =>
                  line.contains('backup.create.failed') &&
                  line.contains('destination='),
            ),
            isTrue,
          );
          final prefs = await SharedPreferences.getInstance();
          expect(prefs.getString('last_backup_timestamp'), isNull);
        },
      );
    }
  }
}
