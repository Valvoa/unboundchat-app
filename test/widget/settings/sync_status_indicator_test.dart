// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_status_indicator.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/l10n/app_localizations_de.dart';

import '../../helpers/test_app.dart';

void main() {
  testWidgets('compact offline icon keeps the network failure visible', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          isSyncInProgressProvider.overrideWithValue(false),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.ready(),
          ),
          syncStatusProvider.overrideWithValue(
            AsyncData(
              SyncStatus(
                state: SyncState.offline,
                reason: SyncStatusReason.networkErrorWillRetry,
              ),
            ),
          ),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
          syncGracePeriodRemainingProvider.overrideWithValue(null),
          syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
        ],
        child: const Scaffold(body: SyncStatusIndicator(asListTile: false)),
      ),
    );
    await tester.pump();
    expect(find.byTooltip('Offline'), findsOneWidget);
  });

  for (final reason in [
    SyncStatusReason.pendingRetry,
    SyncStatusReason.pendingDependencies,
  ]) {
    testWidgets('$reason renders pending, not network trouble', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            isSyncReadyProvider.overrideWithValue(true),
            isSyncInProgressProvider.overrideWithValue(false),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.ready(),
            ),
            syncStatusProvider.overrideWithValue(
              AsyncData(
                SyncStatus(
                  state: SyncState.offline,
                  reason: reason,
                  pendingChanges: 5,
                ),
              ),
            ),
            pendingSyncCountProvider.overrideWithValue(const AsyncData(2)),
            syncGracePeriodRemainingProvider.overrideWithValue(null),
            syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
          ],
          child: const Scaffold(body: SyncStatusIndicator()),
        ),
      );
      await tester.pump();
      expect(find.text('2 pending changes'), findsOneWidget);
      expect(find.textContaining('Network problem'), findsNothing);
    });
  }

  testWidgets(
    'uses live queue count after an earlier sync reported zero pending',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            isSyncReadyProvider.overrideWithValue(true),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.ready(),
            ),
            syncStatusProvider.overrideWithValue(
              AsyncData(
                SyncStatus(
                  state: SyncState.idle,
                  pendingChanges: 0,
                  lastSyncTime: DateTime.now(),
                ),
              ),
            ),
            pendingSyncCountProvider.overrideWithValue(const AsyncData(1)),
            syncGracePeriodRemainingProvider.overrideWithValue(null),
            syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
          ],
          child: const Scaffold(body: SyncStatusIndicator()),
        ),
      );
      await tester.pump();

      expect(find.text('1 pending change'), findsOneWidget);
      expect(find.text('All synced'), findsNothing);
    },
  );

  testWidgets('last-sync time is localized, not hardcoded English', (
    tester,
  ) async {
    final l10n = AppLocalizationsDe();
    final now = DateTime.utc(2026, 3, 4, 12);
    final lastSync = now.subtract(const Duration(minutes: 25));

    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [
          isSyncReadyProvider.overrideWithValue(true),
          syncUnlockStateProvider.overrideWithValue(
            const SyncUnlockState.ready(),
          ),
          syncStatusProvider.overrideWithValue(
            AsyncData(
              SyncStatus(
                state: SyncState.idle,
                pendingChanges: 0,
                lastSyncTime: lastSync,
              ),
            ),
          ),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
          syncGracePeriodRemainingProvider.overrideWithValue(null),
          syncGracePeriodTimeRemainingProvider.overrideWithValue(null),
        ],
        child: Scaffold(body: SyncStatusIndicator(clock: () => now)),
      ),
    );
    await tester.pump();

    expect(find.text(l10n.allSynced), findsOneWidget);
    expect(
      find.text(l10n.lastSync(l10n.syncTimeMinutesAgo(25))),
      findsOneWidget,
    );
    expect(find.textContaining('ago'), findsNothing);
  });
}
