// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/features/settings/data/providers/settings_sync_controller.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_options_section.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_tag.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../helpers/design_golden_harness.dart';
import '../../helpers/dialog_scroll.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/mock_settings_sync_controller.dart';
import '../../helpers/test_app.dart';

void main() {
  setUpAll(loadDesignGoldenFonts);
  for (final action in ['force', 'retry']) {
    testWidgets('$action manual sync keeps the network reason', (tester) async {
      final service = MockSyncService();
      when(() => service.currentStatus).thenReturn(
        SyncStatus(
          state: SyncState.idle,
          reason: SyncStatusReason.complete,
          lastSyncTime: DateTime.utc(2026),
        ),
      );
      when(() => service.statusStream).thenAnswer((_) => const Stream.empty());
      final queue = MockSyncQueueManager();
      when(() => queue.resetFailedOperations()).thenAnswer((_) async {});
      final result = SyncResult.failureForReason(
        SyncStatusReason.networkErrorWillRetry,
      );
      when(() => service.forceResync()).thenAnswer((_) async => result);
      when(() => service.sync()).thenAnswer((_) async => result);
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            syncServiceProvider.overrideWithValue(service),
            supabaseReadyProvider.overrideWithValue(true),
            syncQueueManagerProvider.overrideWithValue(queue),
            conflictCountProvider.overrideWithValue(const AsyncData(0)),
            syncQueueStatsProvider.overrideWithValue(
              AsyncData(
                SyncQueueStats(
                  pendingCount: 0,
                  failedCount: 2,
                  totalCount: 2,
                  countByEntityType: const {},
                  countByOperation: const {},
                ),
              ),
            ),
          ],
          child: Scaffold(
            resizeToAvoidBottomInset: false,
            body: SyncOptionsSection(
              onConflictsTap: () {},
              onSyncingChanged: (_) {},
              onWipeCleanup: () {},
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final l10n = lookupAppLocalizations(const Locale('en'));
      if (action == 'force') {
        await tester.tap(find.text(l10n.forceResync).first);
        await tester.pumpAndSettle();
        await expectDialogScroll(tester, keyboard: 280);
        await tester.tap(find.widgetWithText(FilledButton, l10n.forceResync));
      } else {
        await tester.tap(find.text(l10n.retry));
      }
      await tester.pumpAndSettle();
      expect(find.text(l10n.syncNetworkErrorWillRetry), findsOneWidget);
      expect(find.textContaining(l10n.unknownError), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    });
  }
  testWidgets('conflict count appears in the status tag', (tester) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          conflictCountProvider.overrideWith((_) async => 2),
          syncQueueStatsProvider.overrideWith(
            (_) async => SyncQueueStats(
              pendingCount: 0,
              failedCount: 0,
              totalCount: 0,
              countByEntityType: const {},
              countByOperation: const {},
            ),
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
    expect(find.widgetWithText(SettingsTag, '2'), findsOneWidget);
  });

  testWidgets('force resync pending result does not render completion', (
    tester,
  ) async {
    const count = 3;
    final syncService = MockSyncService();
    when(() => syncService.forceResync()).thenAnswer(
      (_) async => SyncResult(
        success: false,
        reason: SyncStatusReason.pendingRetry,
        error: SyncStatusReason.pendingRetry.code,
        remainingPendingCount: count,
      ),
    );

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          syncServiceProvider.overrideWithValue(syncService),
          conflictCountProvider.overrideWith((_) async => 0),
          syncQueueStatsProvider.overrideWith(
            (_) async => SyncQueueStats(
              pendingCount: 0,
              failedCount: 0,
              totalCount: 0,
              countByEntityType: const {},
              countByOperation: const {},
            ),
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

    await tester.tap(find.text('Force Full Resync').first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Force Full Resync'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.syncPendingRetry(count)), findsOneWidget);
    expect(find.text(l10n.syncComplete), findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('force resync may finish after the section is disposed', (
    tester,
  ) async {
    final syncService = MockSyncService();
    final forceResync = Completer<SyncResult>();
    when(() => syncService.forceResync()).thenAnswer((_) => forceResync.future);

    Widget buildSubject(Widget child) {
      return createTestApp(
        overrides: [
          syncServiceProvider.overrideWithValue(syncService),
          conflictCountProvider.overrideWith((_) async => 0),
          syncQueueStatsProvider.overrideWith(
            (_) async => SyncQueueStats(
              pendingCount: 0,
              failedCount: 0,
              totalCount: 0,
              countByEntityType: const {},
              countByOperation: const {},
            ),
          ),
        ],
        child: child,
      );
    }

    await tester.pumpWidget(
      buildSubject(
        SyncOptionsSection(
          onConflictsTap: () {},
          onSyncingChanged: (_) {},
          onWipeCleanup: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.text('Force Full Resync').first);
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, 'Force Full Resync'));
    await tester.pump();

    await tester.pumpWidget(buildSubject(const SizedBox.shrink()));
    forceResync.complete(SyncResult.success());
    await tester.pump();

    expect(tester.takeException(), isNull);
  });

  testWidgets('failed queue count is visible and retry starts a sync', (
    tester,
  ) async {
    const failedCount = 2;
    final syncService = MockSyncService();
    final queueManager = MockSyncQueueManager();
    when(() => queueManager.resetFailedOperations()).thenAnswer((_) async {});
    when(
      () => syncService.sync(),
    ).thenAnswer((_) async => SyncResult.success());

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          syncServiceProvider.overrideWithValue(syncService),
          syncQueueManagerProvider.overrideWithValue(queueManager),
          conflictCountProvider.overrideWith((_) async => 0),
          syncQueueStatsProvider.overrideWith(
            (_) async => SyncQueueStats(
              pendingCount: 0,
              failedCount: failedCount,
              totalCount: failedCount,
              countByEntityType: const {'message': failedCount},
              countByOperation: const {'update': failedCount},
            ),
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

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.failed), findsOneWidget);
    expect(find.text(l10n.pendingChanges(failedCount)), findsOneWidget);

    await tester.tap(find.text(l10n.retry));
    await tester.pumpAndSettle();

    verify(() => queueManager.resetFailedOperations()).called(1);
    verify(() => syncService.sync()).called(1);
  });

  for (final offered in [false, true]) {
    testWidgets(
      offered
          ? 'Wipe Cloud Data asks for confirmation once wiping is offered'
          : 'Wipe Cloud Data explains the pause and wipes nothing',
      (tester) async {
        final semantics = tester.ensureSemantics();
        final logs = <String>[];
        AppLogger.instance.installSessionSink(logs.add);
        addTearDown(AppLogger.instance.clearSessionSink);
        final controller = MockSettingsSyncController();
        await tester.pumpWidget(
          createTestApp(
            overrides: [
              if (offered)
                syncIdentityResetOfferedProvider.overrideWithValue(true),
              settingsSyncControllerProvider.overrideWithValue(controller),
              conflictCountProvider.overrideWith((_) async => 0),
              syncQueueStatsProvider.overrideWith(
                (_) async => SyncQueueStats(
                  pendingCount: 0,
                  failedCount: 0,
                  totalCount: 0,
                  countByEntityType: const {},
                  countByOperation: const {},
                ),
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
        final l10n = lookupAppLocalizations(const Locale('en'));

        // The row keeps its place and title either way.
        await tester.tap(find.text(l10n.wipeCloudData));
        await tester.pumpAndSettle();

        if (offered) {
          await expectDialogScroll(tester);
          expect(find.text(l10n.wipeAndSignOut), findsOneWidget);
          expect(find.text(l10n.syncWipeCloudPausedTitle), findsNothing);
          await tester.tap(find.text(l10n.cancel));
          await tester.pumpAndSettle();
        } else {
          expect(find.text(l10n.syncWipeCloudPausedTitle), findsOneWidget);
          // Announced once: no second node repeats the title.
          expect(
            find.bySemanticsLabel(l10n.syncWipeCloudPausedTitle),
            findsOneWidget,
          );
          expect(find.text(l10n.syncWipeCloudPausedBody), findsOneWidget);
          // Sync is not waiting here, so the local-safe note is not shown.
          expect(find.text(l10n.syncResetPausedLocalSafe), findsNothing);
          expect(find.text(l10n.wipeAndSignOut), findsNothing);
          await tester.tap(find.text(l10n.close));
          await tester.pumpAndSettle();
          expect(find.text(l10n.syncWipeCloudPausedTitle), findsNothing);
        }
        verifyNever(
          () => controller.wipeAllRemoteData(
            forIdentityReset: any(named: 'forIdentityReset'),
          ),
        );
        expect(
          logs.where((line) => line.contains('event=sync.remote_wipe.blocked')),
          offered
              ? isEmpty
              : [
                  allOf(
                    contains('reason=identity_reset_paused'),
                    contains('entry=wipe_cloud'),
                  ),
                ],
        );
        semantics.dispose();
      },
    );
  }
}
