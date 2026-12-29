// SPDX-License-Identifier: MIT
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/widgets/interactive.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/shared/providers/google_auth_capabilities_provider.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/cta_button.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart'
    show RestoreSource;
import 'package:unboundchat/features/settings/presentation/screens/restore_screen.dart';
import '../../helpers/mock_settings_backup_controller.dart';
import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(initTestPreferences);
  setUpAll(() {
    registerFallbackValue(RestoreCancellationToken());
    registerFallbackValue((BackupProgress _) {});
  });
  for (final action in ['clear', 'replace', 'local']) {
    testWidgets('selection $action releases the previous import', (
      tester,
    ) async {
      tester.view.physicalSize = const Size(1200, 1800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final controller = MockSettingsBackupController();
      var releases = 0;
      var picks = 0;
      when(controller.pickBackupFile).thenAnswer(
        (_) async => SettingsImportedBackupFile.owned(
          filePath: '/synthetic/import${++picks}.unboundbackup',
          cleanup: () async {
            releases++;
          },
        ),
      );
      await tester.pumpWidget(
        createTestApp(
          overrides: [...fixture.overrides, ...streamOverrides()],
          child: ProviderScope(
            overrides: [
              settingsBackupControllerProvider.overrideWithValue(controller),
              nativeGoogleAuthAvailableProvider.overrideWithValue(false),
              localBackupsProvider.overrideWithValue(
                AsyncData([
                  LocalBackupInfo(
                    filePath: '/synthetic/local',
                    fileName: 'local.unboundbackup',
                    createdAt: DateTime(2026),
                    fileSize: 8,
                  ),
                ]),
              ),
              cloudBackupsProvider.overrideWith((ref, provider) async => []),
              s3BackupSnapshotProvider.overrideWithValue(
                const AsyncData(
                  SettingsRemoteBackupSnapshot<S3BackupConfig>(
                    isConnected: false,
                  ),
                ),
              ),
              networkShareBackupSnapshotProvider.overrideWithValue(
                const AsyncData(
                  SettingsRemoteBackupSnapshot<NetworkShareBackupConfig>(
                    isConnected: false,
                  ),
                ),
              ),
            ],
            child: const RestoreScreen(source: RestoreSource.all),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Restore from File'));
      await tester.tap(find.text('Restore from File'));
      await tester.pumpAndSettle();
      expect(releases, 0);
      final target = action == 'clear'
          ? find.byWidgetPredicate(
              (widget) =>
                  widget is Interactive && widget.semanticLabel == 'Clear',
            )
          : find.text(
              action == 'replace' ? 'Restore from File' : 'local.unboundbackup',
            );
      await tester.ensureVisible(target);
      await tester.tap(target);
      await tester.pumpAndSettle();
      expect(releases, 1);
      await tester.pumpWidget(const SizedBox());
      await tester.pumpAndSettle();
      expect(releases, action == 'replace' ? 2 : 1);
    });
  }
  for (final phase in ['probe', 'restore']) {
    testWidgets('departure during $phase retains bytes until work settles', (
      tester,
    ) async {
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final controller = MockSettingsBackupController();
      var releases = 0;
      final file = SettingsImportedBackupFile.owned(
        filePath: '/synthetic/import.unboundbackup',
        cleanup: () async {
          releases++;
        },
      );
      when(controller.pickBackupFile).thenAnswer((_) async => file);
      final probe = Completer<bool>();
      final restore = Completer<RestoreResult>();
      when(() => controller.isBackupFileEncrypted(any())).thenAnswer(
        (_) => phase == 'probe' ? probe.future : Future.value(false),
      );
      when(
        () => controller.restoreFromFile(
          filePath: any(named: 'filePath'),
          securityKey: any(named: 'securityKey'),
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).thenAnswer((_) => restore.future);
      await tester.pumpWidget(
        createTestApp(
          child: const RestoreScreen(source: RestoreSource.file),
          overrides: [
            ...fixture.overrides,
            ...streamOverrides(),
            settingsBackupControllerProvider.overrideWithValue(controller),
          ],
        ),
      );
      await tester.pumpAndSettle();
      tester.widget<CtaButton>(find.byType(CtaButton)).onPressed!();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      verify(() => controller.isBackupFileEncrypted(any())).called(1);
      await tester.pumpWidget(const SizedBox());
      await tester.pump();
      expect(releases, 0);
      if (phase == 'probe') {
        probe.complete(false);
      } else {
        restore.complete(
          RestoreResult.failure('key', BackupErrorType.invalidSecurityKey),
        );
      }
      await tester.pumpAndSettle();
      expect(releases, 1);
      expect(tester.takeException(), isNull);
    });
  }

  for (final latePicker in [false, true]) {
    testWidgets('departure releases import, picker late=$latePicker', (
      tester,
    ) async {
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final controller = MockSettingsBackupController();
      final picked = Completer<SettingsImportedBackupFile?>();
      var releases = 0;
      final file = SettingsImportedBackupFile.owned(
        filePath: '/synthetic/import.unboundbackup',
        cleanup: () async {
          releases++;
        },
      );
      when(controller.pickBackupFile).thenAnswer((_) => picked.future);
      await tester.pumpWidget(
        createTestApp(
          child: const RestoreScreen(source: RestoreSource.file),
          overrides: [
            ...fixture.overrides,
            ...streamOverrides(),
            settingsBackupControllerProvider.overrideWithValue(controller),
          ],
        ),
      );
      if (!latePicker) {
        picked.complete(file);
        await tester.pumpAndSettle();
        expect(find.text('import.unboundbackup'), findsOneWidget);
        expect(releases, 0);
      }
      await tester.pumpWidget(const SizedBox());
      if (latePicker) picked.complete(file);
      await tester.pumpAndSettle();
      expect(releases, 1);
      expect(tester.takeException(), isNull);
    });
  }
}
