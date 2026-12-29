// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_status_header.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

void main() {
  Future<void> pumpStatus(
    WidgetTester tester,
    SyncStatus status, {
    bool engineBusy = false,
  }) async {
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.ready(),
          ),
          syncStatusProvider.overrideWithValue(AsyncData(status)),
          pendingSyncCountProvider.overrideWithValue(
            AsyncData(status.pendingChanges),
          ),
          isSyncInProgressProvider.overrideWithValue(engineBusy),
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

  for (final reason in [
    SyncStatusReason.pendingRetry,
    SyncStatusReason.pendingDependencies,
  ]) {
    testWidgets('$reason is waiting work, not offline', (tester) async {
      await pumpStatus(
        tester,
        SyncStatus(state: SyncState.offline, reason: reason, pendingChanges: 2),
      );
      final l10n = lookupAppLocalizations(const Locale('en'));
      expect(find.text(l10n.pendingChanges(2)), findsOneWidget);
      expect(find.text(l10n.syncNetworkErrorWillRetry), findsNothing);
    });
  }

  testWidgets('actual connectivity failure still shows network trouble', (
    tester,
  ) async {
    await pumpStatus(
      tester,
      SyncStatus(
        state: SyncState.offline,
        reason: SyncStatusReason.networkErrorWillRetry,
        pendingChanges: 2,
      ),
    );
    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(
      find.text('${l10n.syncOffline} · ${l10n.pendingChanges(2)}'),
      findsOneWidget,
    );
  });

  testWidgets(
    'attachment phase shows attachment progress instead of stale download data',
    (tester) async {
      await pumpStatus(
        tester,
        SyncStatus(
          state: SyncState.syncing,
          reason: SyncStatusReason.syncingAttachments,
          downloadingMessages: 8,
          isSyncingAttachments: true,
          syncingAttachmentsTotal: 5,
          syncedAttachments: 2,
          totalItems: 13,
          completedItems: 10,
        ),
      );

      final l10n = lookupAppLocalizations(const Locale('en'));
      expect(find.text(l10n.syncingAttachments), findsOneWidget);
      expect(find.text('2/5'), findsOneWidget);
      expect(find.textContaining('8 messages'), findsNothing);
      expect(find.text('10/13'), findsNothing);
    },
  );

  testWidgets('empty attachment phase does not show a misleading counter', (
    tester,
  ) async {
    await pumpStatus(
      tester,
      SyncStatus(
        state: SyncState.syncing,
        reason: SyncStatusReason.syncingAttachments,
        isSyncingAttachments: true,
        totalItems: 8,
        completedItems: 3,
      ),
    );

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.syncingAttachments), findsOneWidget);
    expect(find.text('0/0'), findsNothing);
    expect(find.text('3/8'), findsNothing);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(
      tester
          .widget<LinearProgressIndicator>(find.byType(LinearProgressIndicator))
          .value,
      isNull,
    );
  });

  testWidgets('message download count remains visible', (tester) async {
    await pumpStatus(
      tester,
      SyncStatus(
        state: SyncState.syncing,
        reason: SyncStatusReason.downloadingChanges,
        downloadingMessages: 8,
        totalItems: 8,
        completedItems: 3,
      ),
    );

    expect(find.textContaining('8 messages'), findsOneWidget);
    expect(find.text('3/8'), findsOneWidget);
  });

  testWidgets(
    'idle status with engine activity shows indeterminate syncing state',
    (tester) async {
      await pumpStatus(
        tester,
        SyncStatus(state: SyncState.idle),
        engineBusy: true,
      );

      expect(find.text('Syncing...'), findsOneWidget);
      expect(find.text('0/0'), findsNothing);
      expect(find.byType(LinearProgressIndicator), findsOneWidget);
      expect(
        tester
            .widget<LinearProgressIndicator>(
              find.byType(LinearProgressIndicator),
            )
            .value,
        isNull,
      );
    },
  );

  // 1.5.156 phone check: after Back-exit the new engine's sync status starts
  // idle without a time, so the row read "Never synced" over "All synced".
  testWidgets('a synced state with no known time shows only the state', (
    tester,
  ) async {
    await pumpStatus(
      tester,
      SyncStatus(state: SyncState.idle, reason: SyncStatusReason.complete),
    );

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.allSynced), findsOneWidget);
    expect(find.text(l10n.neverSynced), findsNothing);
    expect(find.textContaining('Last sync'), findsNothing);
  });

  testWidgets('pending work with no known time shows only the work', (
    tester,
  ) async {
    await pumpStatus(
      tester,
      SyncStatus(state: SyncState.idle, pendingChanges: 3),
    );

    final l10n = lookupAppLocalizations(const Locale('en'));
    expect(find.text(l10n.pendingChanges(3)), findsOneWidget);
    expect(find.text(l10n.neverSynced), findsNothing);
  });

  testWidgets('a known last sync time is shown above the state', (
    tester,
  ) async {
    final syncedAt = DateTime(2026, 10, 11, 16, 30);
    await pumpStatus(
      tester,
      SyncStatus(
        state: SyncState.idle,
        reason: SyncStatusReason.complete,
        lastSyncTime: syncedAt,
      ),
    );

    final l10n = lookupAppLocalizations(const Locale('en'));
    final lastSync = find.text(l10n.lastSync('2026-10-11 16:30'));
    final synced = find.text(l10n.allSynced);
    expect(lastSync, findsOneWidget);
    expect(synced, findsOneWidget);
    expect(find.text(l10n.neverSynced), findsNothing);
    expect(
      tester.getTopLeft(lastSync).dy,
      lessThan(tester.getTopLeft(synced).dy),
    );
  });
}
