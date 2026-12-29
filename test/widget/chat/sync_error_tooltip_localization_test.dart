// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart'
    show chatNowProvider;
import 'package:unboundchat/features/tasks/presentation/providers/tasks_screen_providers.dart'
    show todayTasksCountProvider;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/misc.dart' show Override;
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/shared/widgets/open_rail/sync_dot.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/shared/widgets/logged_detail.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

const _marker = 'RAW_SYNC_TOOLTIP_MARKER_9D4A';

void main() {
  testWidgets('desktop sidebar sync error tooltip is localized', (
    tester,
  ) async {
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        // Tooltip rendering needs snapshots, not live Drift subscriptions.
        // Settled providers keep database I/O out of the fake widget clock.
        overrides: [...fixture.overrides, ..._sidebarSnapshots()],
        child: ProviderScope(
          overrides: _syncErrorOverrides(),
          child: SizedBox(
            width: 280,
            height: 700,
            child: ChatSidebar(
              selectedConversationId: null,
              filter: const SidebarAllChats(),
              onSelectConversation: (_) {},
              onNewChat: () {},
              onOpenSearch: () {},
              onOpenSettings: () {},
              onOpenSyncSettings: () {},
              onFilterChanged: (_) {},
            ),
          ),
        ),
      ),
    );
    await tester.pump();

    final l10n = lookupAppLocalizations(const Locale('de'));
    expect(find.byTooltip(l10n.syncError), findsOneWidget);
    expect(find.textContaining(_marker), findsNothing);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  });

  for (final dark in [false, true]) {
    for (final pending in [0, 1]) {
      testWidgets(
        'quarantine sidebar in ${dark ? 'dark' : 'light'} with $pending uploads',
        (tester) async {
          final fixture = createTestOverrides();
          addTearDown(fixture.db.close);
          await tester.pumpWidget(
            createTestApp(
              theme: dark ? AppTheme.dark : AppTheme.light,
              locale: const Locale('de'),
              // Tooltip rendering needs snapshots, not live Drift subscriptions.
              // Settled providers keep database I/O out of the fake widget clock.
              overrides: [...fixture.overrides, ..._sidebarSnapshots()],
              child: ProviderScope(
                overrides: [
                  syncUnlockStateProvider.overrideWithValue(
                    const SyncUnlockState.ready(),
                  ),
                  isSyncInProgressProvider.overrideWithValue(false),
                  syncStatusProvider.overrideWithValue(
                    AsyncData(
                      SyncStatus(
                        state: SyncState.error,
                        reason: SyncStatusReason.quarantinedItems,
                        errorMessage: 'quarantined_items',
                        pendingChanges: pending,
                      ),
                    ),
                  ),
                ],
                child: SizedBox(
                  width: 280,
                  height: 700,
                  child: ChatSidebar(
                    selectedConversationId: null,
                    filter: const SidebarAllChats(),
                    onSelectConversation: (_) {},
                    onNewChat: () {},
                    onOpenSearch: () {},
                    onOpenSettings: () {},
                    onOpenSyncSettings: () {},
                    onFilterChanged: (_) {},
                  ),
                ),
              ),
            ),
          );
          await tester.pump();
          final l10n = lookupAppLocalizations(const Locale('de'));
          expect(
            find.byTooltip(
              pending == 0 ? l10n.syncQuarantinedItems : l10n.syncError,
            ),
            findsOneWidget,
          );
          expect(find.byTooltip(l10n.allSynced), findsNothing);
          final dot = tester.widget<SyncDot>(find.byType(SyncDot));
          final chroma = tester.element(find.byType(SyncDot)).chroma;
          expect(dot.color, pending == 0 ? chroma.warning : chroma.danger);
          expect(
            find.ancestor(
              of: find.byType(SyncDot),
              matching: find.byType(LoggedDetail),
            ),
            pending == 0 ? findsNothing : findsOneWidget,
            reason: 'Only actual sync errors use the failed-log wrapper.',
          );
          await tester.pumpWidget(const SizedBox.shrink());
          await tester.pump();
        },
      );
      testWidgets(
        'quarantine footer in ${dark ? 'dark' : 'light'} with $pending uploads',
        (tester) async {
          await tester.pumpWidget(
            createTestApp(
              theme: dark ? AppTheme.dark : AppTheme.light,
              locale: const Locale('de'),
              overrides: [
                syncUnlockStateProvider.overrideWithValue(
                  const SyncUnlockState.ready(),
                ),
                isSyncInProgressProvider.overrideWithValue(false),
                currentUserProvider.overrideWithValue(null),
                // The shared status uses the live queue, not the last cycle.
                pendingSyncCountProvider.overrideWithValue(AsyncData(pending)),
                syncStatusProvider.overrideWithValue(
                  AsyncData(
                    SyncStatus(
                      state: SyncState.error,
                      reason: SyncStatusReason.quarantinedItems,
                      errorMessage: 'quarantined_items',
                      pendingChanges: pending,
                    ),
                  ),
                ),
              ],
              child: ConversationsUserFooter(
                onSettings: () {},
                onSyncSettings: () {},
              ),
            ),
          );
          await tester.pump();
          final l10n = lookupAppLocalizations(const Locale('de'));
          expect(
            find.byTooltip(
              pending == 0 ? l10n.syncQuarantinedItems : l10n.syncError,
            ),
            findsOneWidget,
          );
          expect(find.byTooltip(l10n.allSynced), findsNothing);
          expect(find.textContaining('quarantined_items'), findsNothing);
          expect(find.byTooltip('quarantined_items'), findsNothing);
          final dot = tester.widget<SyncDot>(find.byType(SyncDot));
          final chroma = tester.element(find.byType(SyncDot)).chroma;
          expect(dot.color, pending == 0 ? chroma.warning : chroma.danger);
        },
      );
    }
  }

  testWidgets('conversations footer sync error tooltip is localized', (
    tester,
  ) async {
    await tester.pumpWidget(
      createTestApp(
        locale: const Locale('de'),
        overrides: [
          ..._syncErrorOverrides(),
          currentUserProvider.overrideWithValue(null),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
        ],
        child: ConversationsUserFooter(
          onSettings: () {},
          onSyncSettings: () {},
        ),
      ),
    );
    await tester.pump();

    final l10n = lookupAppLocalizations(const Locale('de'));
    expect(find.byTooltip(l10n.syncError), findsOneWidget);
    expect(find.textContaining(_marker), findsNothing);
  });
}

List<Override> _syncErrorOverrides() {
  return [
    syncUnlockStateProvider.overrideWithValue(const SyncUnlockState.ready()),
    isSyncInProgressProvider.overrideWithValue(false),
    syncStatusProvider.overrideWithValue(
      AsyncData(SyncStatus(state: SyncState.error, errorMessage: _marker)),
    ),
  ];
}

List<Override> _sidebarSnapshots() => [
  ...streamOverrides(settled: true),
  // The Tasks nav row shares the sidebar but is unrelated to sync status.
  // Its real query creates lazy SQLite work and deferred stream disposal.
  todayTasksCountProvider.overrideWith((_, _) => Stream.value(0)),
  chatNowProvider.overrideWithValue(DateTime(2026, 11, 9)),
];
