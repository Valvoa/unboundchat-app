// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/core/config/platform_ui.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sections/data_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/download_location_controls.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_options_section.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/storage/secure_storage_provider.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../helpers/mock_services.dart';
import '../helpers/test_app.dart';

class _IdleGoogleDriveStateNotifier extends GoogleDriveStateNotifier {
  @override
  GoogleDriveState build() => const GoogleDriveState();
}

class _AuthenticatedIdentityNotifier extends LocalDataIdentityNotifier {
  @override
  LocalDataIdentity build() =>
      LocalDataIdentity.authenticated('fallback-test-account');
}

void main() {
  late List<String> errorLogs;
  setUp(() {
    errorLogs = [];
    AppLogger.instance.installSessionSink(errorLogs.add);
  });
  tearDown(AppLogger.instance.clearSessionSink);

  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    PlatformUI.debugIsDesktopOverride = false;
  });

  tearDown(() {
    PlatformUI.debugIsDesktopOverride = null;
  });

  testWidgets(
    'backup snapshot errors do not claim remote destinations are disconnected',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1200, 2400);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(tester.view.resetPhysicalSize);

      final storage = MockSecureStorageService();
      when(
        () => storage.localDataIdentity,
      ).thenReturn(const LocalDataIdentity.guest());
      when(
        () => storage.hasBackupEncryptionKey(),
      ).thenAnswer((_) async => false);

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            secureStorageProvider.overrideWithValue(storage),
            googleDriveStateProvider.overrideWith(
              _IdleGoogleDriveStateNotifier.new,
            ),
            s3BackupSnapshotProvider.overrideWith(
              (_) async => throw StateError('forced S3 snapshot read failure'),
            ),
            networkShareBackupSnapshotProvider.overrideWith(
              (_) async =>
                  throw StateError('forced network-share snapshot failure'),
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
          ],
          child: const BackupSettingsScreen(),
        ),
      );
      await tester.pumpAndSettle();

      expect(
        errorLogs,
        contains(
          allOf(
            contains('event=backup.s3_snapshot_load.failed'),
            contains('errorType=StateError'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
      expect(
        errorLogs,
        contains(
          allOf(
            contains('event=backup.network_share_snapshot_load.failed'),
            contains('errorType=StateError'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
      expect(find.text("Couldn't load this section"), findsNWidgets(2));
      // The one remaining label belongs to Google Drive's known disconnected
      // state. The failed S3 and network-share snapshots must not add two more.
      expect(find.text('Not Connected'), findsOneWidget);
    },
  );

  testWidgets('conflict-count errors keep an honest subtitle', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          conflictCountProvider.overrideWith(
            (_) async => throw StateError('forced conflict count failure'),
          ),
          syncQueueStatsProvider.overrideWith(
            (_) async => throw StateError('private queue failure'),
          ),
        ],
        child: Scaffold(
          body: SyncOptionsSection(
            onConflictsTap: () {},
            onSyncingChanged: (_) {},
            onWipeCleanup: () {},
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('Sync Conflicts'), findsOneWidget);
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=sync.conflict_count_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(
      errorLogs,
      contains(
        allOf(
          contains('event=sync.queue_stats_load.failed'),
          contains('errorType=StateError'),
          contains('errorCode=async_read_failed'),
        ),
      ),
    );
    expect(find.text("Couldn't load this section"), findsNWidgets(2));
  });

  testWidgets(
    'legacy workspace detection errors are not presented as import failures',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            localDataIdentityProvider.overrideWith(
              _AuthenticatedIdentityNotifier.new,
            ),
            legacyGuestWorkspaceDetectionProvider.overrideWith(
              (_) async =>
                  throw StateError('forced legacy workspace detection failure'),
            ),
          ],
          child: Scaffold(
            // Download controls are conditional on the target platform and
            // precede the legacy tile on Android as well as desktop.
            body: dataSectionTiles(
              isDevMode: false,
            ).where((tile) => tile is! DownloadLocationControls).elementAt(3),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text("Couldn't load this section"), findsOneWidget);
      expect(
        errorLogs,
        contains(
          allOf(
            contains('event=ui.render_section.degraded'),
            contains('errorRuntimeType=StateError'),
            contains('errorCode=async_read_failed'),
          ),
        ),
      );
      expect(
        find.text(
          'Guest workspace import could not be completed. '
          'Your original data is unchanged.',
        ),
        findsNothing,
      );
    },
  );
}
