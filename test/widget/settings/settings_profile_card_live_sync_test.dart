// SPDX-License-Identifier: MIT
import 'package:unboundchat/shared/providers/connectivity_provider.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_profile_card.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_status_header.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  for (final cold in [false, true]) {
    testWidgets('all three surfaces agree offline and recover, cold=$cold', (
      tester,
    ) async {
      var network = cold ? NetworkStatus.offline : NetworkStatus.online;
      var unlock = cold
          ? const SyncUnlockState.unverified()
          : const SyncUnlockState.ready();
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            networkStatusProvider.overrideWith((_) => network),
            syncUnlockStateProvider.overrideWith((_) => unlock),
            currentUserProvider.overrideWithValue(null),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            isSyncReadyProvider.overrideWithValue(true),
            isSyncInProgressProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('reader@example.com'),
            userDisplayNameProvider.overrideWith((_) async => 'Reader'),
            syncStatusProvider.overrideWithValue(
              AsyncData(
                SyncStatus(
                  state: SyncState.idle,
                  reason: SyncStatusReason.complete,
                ),
              ),
            ),
            pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
          ],
          child: Scaffold(
            body: Column(
              children: [
                const SettingsProfileCard(),
                const SyncControls(),
                ConversationsUserFooter(
                  onSettings: () {},
                  onSyncSettings: () {},
                ),
              ],
            ),
          ),
        ),
      );
      await tester.pump();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SettingsProfileCard)),
      );
      if (!cold) {
        expect(find.text('All synced'), findsNWidgets(2));
        expect(find.byTooltip('All synced'), findsOneWidget);
        network = NetworkStatus.offline;
        container.invalidate(networkStatusProvider);
        await tester.pump();
      }
      expect(find.text('Offline'), findsNWidgets(2));
      expect(find.byTooltip('Offline'), findsOneWidget);
      expect(find.text('All synced'), findsNothing);
      expect(find.byTooltip('Configuring...'), findsNothing);
      network = NetworkStatus.online;
      unlock = const SyncUnlockState.ready();
      container.invalidate(networkStatusProvider);
      container.invalidate(syncUnlockStateProvider);
      await tester.pump();
      expect(find.text('All synced'), findsNWidgets(2));
      expect(find.byTooltip('All synced'), findsOneWidget);
    });
  }
  for (final (state, reason, count, text) in [
    (SyncState.idle, SyncStatusReason.complete, 0, 'All synced'),
    (SyncState.offline, SyncStatusReason.pendingRetry, 2, '2 pending changes'),
    (SyncState.offline, SyncStatusReason.networkErrorWillRetry, 0, 'Offline'),
  ]) {
    testWidgets('profile and Cloud Sync agree: $text', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            networkStatusProvider.overrideWithValue(NetworkStatus.online),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.ready(),
            ),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            isSyncReadyProvider.overrideWithValue(true),
            isSyncInProgressProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue('reader@example.com'),
            userDisplayNameProvider.overrideWith((_) async => 'Reader'),
            syncStatusProvider.overrideWithValue(
              AsyncData(
                SyncStatus(state: state, reason: reason, pendingChanges: count),
              ),
            ),
            pendingSyncCountProvider.overrideWithValue(AsyncData(count)),
          ],
          child: const Scaffold(
            body: Column(children: [SettingsProfileCard(), SyncControls()]),
          ),
        ),
      );
      await tester.pump();
      expect(find.text(text), findsNWidgets(2));
      expect(find.text('Ready to sync'), findsNothing);
    });
  }
}
