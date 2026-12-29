// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:mocktail/mocktail.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_pipeline/push_pipeline.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_status_header.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_status_indicator.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_data_builders.dart';
import '../../helpers/test_database.dart';

const _technicalMarker = 'TECHNICAL_SYNC_DETAIL_8F31';

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  Future<void> pumpControls(WidgetTester tester, SyncStatus status) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.ready(),
          ),
          syncStatusProvider.overrideWithValue(AsyncData(status)),
          isSyncInProgressProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: SyncControls()),
        ),
      ),
    );
    await tester.pump();
  }

  testWidgets('syncing reason codes map to localized primary copy', (
    tester,
  ) async {
    final cases = <({SyncStatusReason reason, String code, String expected})>[
      (
        reason: SyncStatusReason.syncing,
        code: 'syncing',
        expected: l10n.syncing,
      ),
      (
        reason: SyncStatusReason.uploadingChanges,
        code: 'uploading_changes',
        expected: l10n.syncUploadingDeviceData,
      ),
      (
        reason: SyncStatusReason.downloadingChanges,
        code: 'downloading_changes',
        expected: l10n.syncDownloadingCloudData,
      ),
      (
        reason: SyncStatusReason.syncingAttachments,
        code: 'syncing_attachments',
        expected: l10n.syncingAttachments,
      ),
      (
        reason: SyncStatusReason.recoveringPreviousUploads,
        code: 'recovering_previous_uploads',
        expected: l10n.syncRecoveringPreviousUploads,
      ),
    ];

    for (final testCase in cases) {
      final status = SyncStatus(
        state: SyncState.syncing,
        reason: testCase.reason,
        message: _technicalMarker,
        isSyncingAttachments:
            testCase.reason == SyncStatusReason.syncingAttachments,
      );
      expect(testCase.reason.code, testCase.code);
      expect(localizedSyncStatusReason(l10n, status), testCase.expected);

      await pumpControls(tester, status);
      expect(find.text(testCase.expected), findsOneWidget);
      expect(find.textContaining(_technicalMarker), findsNothing);
    }

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.ready(),
          ),
          syncStatusProvider.overrideWithValue(
            AsyncData(
              SyncStatus(
                state: SyncState.syncing,
                reason: SyncStatusReason.uploadingChanges,
                message: _technicalMarker,
              ),
            ),
          ),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
          syncGracePeriodRemainingProvider.overrideWithValue(null),
          syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
          isSyncInProgressProvider.overrideWithValue(false),
        ],
        child: MaterialApp(
          theme: AppTheme.light,
          localizationsDelegates: AppLocalizations.localizationsDelegates,
          supportedLocales: AppLocalizations.supportedLocales,
          home: const Scaffold(body: SyncStatusIndicator()),
        ),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.syncUploadingDeviceData), findsOneWidget);
    expect(find.textContaining(_technicalMarker), findsNothing);
  });

  test('non-syncing reason codes remain typed diagnostic values', () {
    final cases =
        <
          ({
            SyncStatusReason reason,
            String code,
            SyncState state,
            int pendingChanges,
          })
        >[
          (
            reason: SyncStatusReason.recoveringUncertainUpload,
            code: 'recovering_uncertain_upload',
            state: SyncState.offline,
            pendingChanges: 1,
          ),
          (
            reason: SyncStatusReason.pendingRetry,
            code: 'pending_retry',
            state: SyncState.offline,
            pendingChanges: 2,
          ),
          (
            reason: SyncStatusReason.networkErrorWillRetry,
            code: 'network_error_will_retry',
            state: SyncState.offline,
            pendingChanges: 0,
          ),
          (
            reason: SyncStatusReason.complete,
            code: 'complete',
            state: SyncState.idle,
            pendingChanges: 0,
          ),
        ];

    for (final testCase in cases) {
      final status = SyncStatus(
        state: testCase.state,
        reason: testCase.reason,
        pendingChanges: testCase.pendingChanges,
      );

      expect(status.state, testCase.state);
      expect(status.reason, testCase.reason);
      expect(status.reason?.code, testCase.code);
    }
  });

  for (final theme in [AppTheme.light, AppTheme.dark]) {
    testWidgets('repair status stays readable at narrow width and large type '
        '${theme.brightness.name}', (tester) async {
      tester.view.physicalSize = const Size(320, 760);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final status = SyncStatus(
        state: SyncState.error,
        reason: SyncStatusReason.localRepairRequired,
        pendingChanges: 7,
        repairRequiredCount: 3,
      );
      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.ready(),
            ),
            syncStatusProvider.overrideWithValue(AsyncData(status)),
            isSyncInProgressProvider.overrideWithValue(false),
          ],
          child: MaterialApp(
            theme: theme,
            locale: const Locale('ar'),
            localizationsDelegates: AppLocalizations.localizationsDelegates,
            supportedLocales: AppLocalizations.supportedLocales,
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(2),
                disableAnimations: true,
              ),
              child: child!,
            ),
            home: const Scaffold(body: SyncControls()),
          ),
        ),
      );
      await tester.pump();
      final arabic = lookupAppLocalizations(const Locale('ar'));
      expect(find.text(arabic.syncLocalFilesNeedRepair(3)), findsOneWidget);
      expect(find.text(arabic.syncPendingRetry(7)), findsNothing);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('write refusal keeps its priority and shows repair count', (
    tester,
  ) async {
    await pumpControls(
      tester,
      SyncStatus(
        state: SyncState.error,
        reason: SyncStatusReason.serverWriteDenied,
        repairRequiredCount: 2,
      ),
    );
    expect(find.textContaining(l10n.syncServerWriteDenied), findsOneWidget);
    expect(
      find.textContaining(l10n.syncLocalFilesNeedRepair(2)),
      findsOneWidget,
    );
    expect(find.textContaining('retrying automatically'), findsNothing);
  });

  testWidgets(
    'drained non-empty push allows localized structured download counts',
    (tester) async {
      const userId = 'drained-push-download-user';
      final db = createTestDatabase();
      final server = FakeSyncServer.entitled();
      final adapter = FakeSupabaseAdapter(
        server.newClient(userId: userId),
        userEmail: '$userId@test.com',
      );
      final auth = MockSyncAuthService();
      when(() => auth.userId).thenReturn(userId);
      final state = SyncStateMachine(
        SentryService(analytics: AnalyticsService()),
      );
      addTearDown(() async {
        state.dispose();
        await (adapter.auth as dynamic).dispose();
        await db.close();
      });
      final queueManager = SyncQueueManager(db);
      await insertTestSyncQueueItem(db, entityType: 'attachment', entityId: 17);
      state.setStatus(
        SyncStatus(
          state: SyncState.syncing,
          reason: SyncStatusReason.uploadingChanges,
          pendingChanges: 1,
          pendingAttachments: 1,
        ),
      );

      final result = await PushPipeline(
        db: db,
        encryption: MockSyncEncryptionService(),
        auth: auth,
        queueManager: queueManager,
        supabase: adapter,
        state: state,
      ).drain();

      expect(result.success, isTrue, reason: result.error);
      expect(result.pushedCount, 1);
      expect(await queueManager.getPendingCount(), 0);
      expect(state.currentStatus.pendingChanges, 0);
      expect(state.currentStatus.pendingFolders, 0);
      expect(state.currentStatus.pendingConversations, 0);
      expect(state.currentStatus.pendingMessages, 0);
      expect(state.currentStatus.pendingAttachments, 0);

      final downloadStatus = state.currentStatus.copyWith(
        state: SyncState.syncing,
        reason: SyncStatusReason.downloadingChanges,
        downloadingFolders: 2,
        downloadingConversations: 3,
        downloadingMessages: 4,
        totalItems: 9,
      );
      await pumpControls(tester, downloadStatus);

      final details = [
        l10n.syncProgressMessages(4),
        l10n.syncProgressConversations(3),
        l10n.syncProgressFolders(2),
      ].join(', ');
      expect(find.text(l10n.syncProgressDownloading(details)), findsOneWidget);
    },
  );

  test('retry-waiting queue preserves structured pending counts', () async {
    const userId = 'retry-waiting-push-user';
    final db = createTestDatabase();
    final server = FakeSyncServer.entitled();
    final adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@test.com',
    );
    final auth = MockSyncAuthService();
    when(() => auth.userId).thenReturn(userId);
    final state = SyncStateMachine(
      SentryService(analytics: AnalyticsService()),
    );
    addTearDown(() async {
      state.dispose();
      await (adapter.auth as dynamic).dispose();
      await db.close();
    });
    final queueManager = SyncQueueManager(db);
    await insertTestSyncQueueItem(
      db,
      entityType: 'attachment',
      entityId: 18,
      retryCount: 4,
      lastAttempt: DateTime.now(),
    );
    state.setStatus(
      SyncStatus(
        state: SyncState.syncing,
        reason: SyncStatusReason.uploadingChanges,
        pendingChanges: 5,
        pendingFolders: 1,
        pendingConversations: 2,
        pendingMessages: 3,
        pendingAttachments: 4,
      ),
    );

    expect(await queueManager.getPendingCount(), 1);
    expect(await queueManager.getPendingOperations(), isEmpty);

    final result = await PushPipeline(
      db: db,
      encryption: MockSyncEncryptionService(),
      auth: auth,
      queueManager: queueManager,
      supabase: adapter,
      state: state,
    ).drain();

    expect(result.success, isTrue, reason: result.error);
    expect(result.pushedCount, 0);
    expect(await queueManager.getPendingCount(), 1);
    expect(state.currentStatus.pendingChanges, 5);
    expect(state.currentStatus.pendingFolders, 1);
    expect(state.currentStatus.pendingConversations, 2);
    expect(state.currentStatus.pendingMessages, 3);
    expect(state.currentStatus.pendingAttachments, 4);
  });
}
