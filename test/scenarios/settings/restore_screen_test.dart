// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/data/providers/settings_backup_controller.dart';
import 'package:unboundchat/features/settings/presentation/providers/backup_provider.dart';
import 'package:unboundchat/features/settings/data/providers/settings_service_providers.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/screens/backup_settings_screen.dart'
    show RestoreSource;
import 'package:unboundchat/features/settings/presentation/screens/restore_screen.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_unlock_prompt_host.dart';
import 'package:unboundchat/features/settings/presentation/widgets/security_key_dialog.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/backup/backup_models.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/shared/widgets/backup_restore_completion_host.dart';
import 'package:unboundchat/shared/widgets/open_rail/kit/pill_chip.dart';

import '../_harness/scenario_harness.dart';
import '../../helpers/design_golden_harness.dart';

class _MockSettingsBackupController extends Mock
    implements SettingsBackupController {}

class _MockSettingsSentryLifecycle extends Mock
    implements SettingsSentryLifecycle {}

void main() {
  group('RestoreScreen scenario', () {
    setUpAll(() {
      registerFallbackValue(RestoreCancellationToken());
      registerFallbackValue((BackupProgress _) {});
    });
    setUpAll(loadDesignGoldenFonts);

    setUp(() async {
      await initTestPreferences();
    });

    for (final factor in DesignGoldenFormFactor.values) {
      for (final brightness in Brightness.values) {
        final size = factor == DesignGoldenFormFactor.mobile
            ? 'phone'
            : 'desktop';
        final mode = brightness == Brightness.light ? 'light' : 'dark';
        testWidgets('restore $size $mode golden', (tester) async {
          prepareDesignGoldenViewport(tester, factor);
          final (overrides: base, db: db) = createTestOverrides();
          addTearDown(db.close);
          final overrides = <Override>[
            ...base,
            ...streamOverrides(),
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
          ];
          await pumpDesignGolden(
            tester,
            home: ProviderScope(
              overrides: [
                localBackupsProvider.overrideWithValue(
                  AsyncData([
                    LocalBackupInfo(
                      filePath: '/synthetic/backup.ucbackup',
                      fileName: 'backup.ucbackup',
                      createdAt: DateTime(2026, 9, 28, 3),
                      fileSize: 42 * 1024 * 1024,
                    ),
                  ]),
                ),
              ],
              child: const RestoreScreen(source: RestoreSource.all),
            ),
            brightness: brightness,
            formFactor: factor,
            overrides: overrides,
          );
          await tester.pumpAndSettle();
          await expectLater(
            find.byType(RestoreScreen),
            matchesGoldenFile('goldens/restore_${mode}_$size.png'),
          );
        });
      }
    }

    testWidgets('local backup Restore pill starts the selected restore', (
      tester,
    ) async {
      final fixture = createTestOverrides();
      final controller = _MockSettingsBackupController();
      final restoring = Completer<RestoreResult>();
      const path = '/synthetic/pill-backup.ucbackup';
      addTearDown(fixture.db.close);
      when(
        () => controller.isBackupFileEncrypted(path),
      ).thenAnswer((_) async => false);
      when(
        () => controller.restoreFromFile(
          filePath: any(named: 'filePath'),
          securityKey: any(named: 'securityKey'),
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).thenAnswer((_) => restoring.future);

      await pumpScreen(
        tester,
        child: ProviderScope(
          overrides: [
            localBackupsProvider.overrideWithValue(
              AsyncData([
                LocalBackupInfo(
                  filePath: path,
                  fileName: 'pill-backup.ucbackup',
                  createdAt: DateTime(2026, 9, 28, 3),
                  fileSize: 1024,
                ),
              ]),
            ),
          ],
          child: const RestoreScreen(source: RestoreSource.all),
        ),
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(),
          settingsBackupControllerProvider.overrideWithValue(controller),
          s3BackupSnapshotProvider.overrideWithValue(
            const AsyncData(
              SettingsRemoteBackupSnapshot<S3BackupConfig>(isConnected: false),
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
      );
      final pill = find.widgetWithText(PillChip, 'Restore');
      expect(pill, findsOneWidget);
      await tester.tap(pill);
      await tester.pump();
      await tester.pump();
      verify(() => controller.isBackupFileEncrypted(path)).called(1);
      verify(
        () => controller.restoreFromFile(
          filePath: path,
          securityKey: null,
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).called(1);
      expect(tester.widget<PillChip>(pill).on, isTrue);
      restoring.complete(RestoreResult.success());
      await tester.pumpAndSettle();
    });

    testWidgets('completion survives disposal of the restoring Navigator', (
      tester,
    ) async {
      final fixture = createTestOverrides();
      final controller = _MockSettingsBackupController();
      final lifecycle = _MockSettingsSentryLifecycle();
      final restoring = Completer<RestoreResult>();
      final partitionReady = ValueNotifier(true);
      var exits = 0;
      var unlocks = 0;
      addTearDown(fixture.db.close);
      addTearDown(partitionReady.dispose);
      when(controller.pickBackupFile).thenAnswer(
        (_) async => const SettingsImportedBackupFile(
          filePath: '/tmp/partition-restore.unboundbackup',
        ),
      );
      when(
        () => controller.isBackupFileEncrypted(any()),
      ).thenAnswer((_) async => false);
      when(
        () => controller.restoreFromFile(
          filePath: any(named: 'filePath'),
          securityKey: any(named: 'securityKey'),
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).thenAnswer((_) => restoring.future);
      when(lifecycle.flushAndExit).thenAnswer((_) async => exits++);
      await ensureSupabaseInitialized();
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            ...fixture.overrides,
            settingsBackupControllerProvider.overrideWithValue(controller),
            settingsSentryLifecycleProvider.overrideWithValue(lifecycle),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.unlockRequired(
                SyncUnlockReason.keyMaterialAbsent,
              ),
            ),
            syncUnlockAttemptHandlerProvider.overrideWithValue((_) async {
              unlocks++;
              return const SyncUnlockAttemptResult(
                status: SyncUnlockAttemptStatus.unlocked,
              );
            }),
          ],
          child: MaterialApp(
            theme: AppTheme.light,
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => ValueListenableBuilder<bool>(
              valueListenable: partitionReady,
              builder: (context, ready, _) => ready
                  ? child!
                  : const Scaffold(body: Text('partition boundary')),
            ),
            home: const BackupRestoreCompletionHost(
              child: RestoreScreen(source: RestoreSource.file),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Restore').first);
      await tester.pump();
      await tester.pump();
      verify(
        () => controller.restoreFromFile(
          filePath: any(named: 'filePath'),
          securityKey: any(named: 'securityKey'),
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).called(1);
      partitionReady.value = false;
      await tester.pump();
      expect(find.byType(RestoreScreen), findsNothing);
      restoring.complete(RestoreResult.success());
      await tester.pump();
      partitionReady.value = true;
      await tester.pumpAndSettle();
      expect(find.text('Restore Complete'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Enter Passphrase'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'restored passphrase');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(unlocks, 1);
      expect(find.text('Syncing...'), findsOneWidget);
      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(exits, 1);
      expect(find.text('Restore Complete'), findsNothing);
      expect(unlocks, 1);
    });

    testWidgets('renders without crash and has no missing-l10n markers', (
      tester,
    ) async {
      final (overrides: overrides, db: _) = createTestOverrides();
      // The file source opens the platform picker in initState. Keep it open
      // (a user still browsing) through a controller fake: the real picker now
      // runs inside app lock's trusted window, whose five-minute watchdog would
      // otherwise outlive this render check.
      final controller = _MockSettingsBackupController();
      final picker = Completer<SettingsImportedBackupFile?>();
      when(controller.pickBackupFile).thenAnswer((_) => picker.future);
      await renderAndAssertHealthy(
        tester,
        child: const BackupRestoreCompletionHost(
          child: RestoreScreen(source: RestoreSource.file),
        ),
        overrides: [
          ...overrides,
          ...streamOverrides(),
          settingsBackupControllerProvider.overrideWithValue(controller),
        ],
        screenName: 'RestoreScreen',
      );
    });

    for (final cancel in [false, true]) {
      testWidgets(
        'encrypted restore key dialog ${cancel ? 'cancels without restoring' : 'validates and forwards the password'}',
        (tester) async {
          final fixture = createTestOverrides();
          final controller = _MockSettingsBackupController();
          final lifecycle = _MockSettingsSentryLifecycle();
          const path = '/tmp/encrypted-dialog.unboundbackup';
          final receivedKeys = <String?>[];
          addTearDown(fixture.db.close);
          when(controller.pickBackupFile).thenAnswer(
            (_) async => const SettingsImportedBackupFile(filePath: path),
          );
          when(
            () => controller.isBackupFileEncrypted(path),
          ).thenAnswer((_) async => true);
          when(
            () => controller.restoreFromFile(
              filePath: any(named: 'filePath'),
              securityKey: any(named: 'securityKey'),
              onProgress: any(named: 'onProgress'),
              cancellationToken: any(named: 'cancellationToken'),
              confirmPartialRestore: any(named: 'confirmPartialRestore'),
            ),
          ).thenAnswer((invocation) async {
            expect(invocation.namedArguments[#filePath], path);
            receivedKeys.add(
              invocation.namedArguments[#securityKey] as String?,
            );
            return RestoreResult.success();
          });
          when(lifecycle.flushAndExit).thenAnswer((_) async {});
          await pumpScreen(
            tester,
            child: const BackupRestoreCompletionHost(
              child: RestoreScreen(source: RestoreSource.file),
            ),
            overrides: [
              ...fixture.overrides,
              settingsBackupControllerProvider.overrideWithValue(controller),
              settingsSentryLifecycleProvider.overrideWithValue(lifecycle),
              syncUnlockStateProvider.overrideWithValue(
                const SyncUnlockState.ready(),
              ),
            ],
          );
          await tester.tap(find.text('Restore').first);
          await tester.pumpAndSettle();
          expect(tester.takeException(), isNull);
          expect(find.byType(SecurityKeyDialog), findsOneWidget);
          expect(find.byType(TextField), findsOneWidget);
          expect(
            tester.widget<TextField>(find.byType(TextField)).obscureText,
            isTrue,
          );
          expect(receivedKeys, isEmpty);

          // The key prompt cannot be dismissed by tapping outside it.
          await tester.tapAt(const Offset(1, 1));
          await tester.pumpAndSettle();
          expect(find.byType(SecurityKeyDialog), findsOneWidget);
          if (cancel) {
            await tester.enterText(find.byType(TextField), 'unused password');
            await tester.tap(find.text('Cancel'));
            await tester.pumpAndSettle();
            expect(find.byType(SecurityKeyDialog), findsNothing);
            expect(receivedKeys, isEmpty);
            verifyNever(lifecycle.flushAndExit);
          } else {
            await tester.tap(find.text('OK'));
            await tester.pumpAndSettle();
            expect(find.text('Security key is required'), findsOneWidget);
            expect(receivedKeys, isEmpty);
            await tester.enterText(find.byType(TextField), 'short');
            await tester.tap(find.text('OK'));
            await tester.pumpAndSettle();
            expect(
              find.text('Security key must be at least 8 characters'),
              findsOneWidget,
            );
            expect(receivedKeys, isEmpty);
            const password = '  exact restore password  ';
            await tester.enterText(find.byType(TextField), password);
            await tester.tap(find.text('OK'));
            await tester.pumpAndSettle();
            expect(receivedKeys, [password]);
            expect(find.text('Restore Complete'), findsOneWidget);
            await tester.tap(find.text('OK'));
            await tester.pumpAndSettle();
            verify(lifecycle.flushAndExit).called(1);
          }
          expect(tester.takeException(), isNull);
          await drainAnimations(tester);
        },
      );
    }

    testWidgets('success advances through unlock before sync status', (
      tester,
    ) async {
      final fixture = createTestOverrides();
      final controller = _MockSettingsBackupController();
      final lifecycle = _MockSettingsSentryLifecycle();
      final order = <String>[];
      addTearDown(fixture.db.close);

      when(controller.pickBackupFile).thenAnswer(
        (_) async => const SettingsImportedBackupFile(
          filePath: '/tmp/guided-restore.unboundbackup',
        ),
      );
      when(
        () => controller.isBackupFileEncrypted(any()),
      ).thenAnswer((_) async => false);
      when(
        () => controller.restoreFromFile(
          filePath: any(named: 'filePath'),
          securityKey: any(named: 'securityKey'),
          onProgress: any(named: 'onProgress'),
          cancellationToken: any(named: 'cancellationToken'),
          confirmPartialRestore: any(named: 'confirmPartialRestore'),
        ),
      ).thenAnswer((invocation) async {
        order.add('restore_success');
        return RestoreResult.success();
      });
      when(lifecycle.flushAndExit).thenAnswer((_) async {
        order.add('exit');
      });

      await pumpScreen(
        tester,
        child: const BackupRestoreCompletionHost(
          child: RestoreScreen(source: RestoreSource.file),
        ),
        overrides: <Override>[
          ...fixture.overrides,
          settingsBackupControllerProvider.overrideWithValue(controller),
          settingsSentryLifecycleProvider.overrideWithValue(lifecycle),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.unlockRequired(
              SyncUnlockReason.keyMaterialAbsent,
            ),
          ),
          syncUnlockAttemptHandlerProvider.overrideWithValue((_) async {
            order.add('unlock');
            return const SyncUnlockAttemptResult(
              status: SyncUnlockAttemptStatus.unlocked,
            );
          }),
        ],
      );

      await tester.tap(find.text('Restore').first);
      await tester.pumpAndSettle();
      expect(find.text('Restore Complete'), findsOneWidget);
      expect(order, ['restore_success']);

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(find.text('Enter Passphrase'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'restored passphrase');
      await tester.tap(find.text('Unlock'));
      await tester.pumpAndSettle();
      expect(find.text('Syncing...'), findsOneWidget);
      expect(order, ['restore_success', 'unlock']);

      await tester.tap(find.text('OK'));
      await tester.pumpAndSettle();
      expect(order, ['restore_success', 'unlock', 'exit']);
    });
  });
}
