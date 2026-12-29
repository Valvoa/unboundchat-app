// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/features/chat/presentation/desktop/chat_sidebar.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/shared/widgets/sync_locked_banner.dart';

import '../helpers/test_app.dart';
import '../helpers/test_provider_overrides.dart';

void main() {
  void testSyncWidgets(String description, WidgetTesterCallback callback) {
    testWidgets(description, (tester) async {
      try {
        await callback(tester);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump(const Duration(milliseconds: 1));
      }
    });
  }

  Widget syncDots() {
    return Row(
      children: [
        SizedBox(
          width: 300,
          child: ConversationsUserFooter(
            onSettings: () {},
            onSyncSettings: () {},
          ),
        ),
        SizedBox(
          width: 280,
          height: 600,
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
      ],
    );
  }

  testSyncWidgets(
    'locked banner uses reauthentication copy for generation drift',
    (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.unlockRequired(
                SyncUnlockReason.remoteGenerationReauthenticationRequired,
              ),
            ),
          ],
          child: Scaffold(body: SyncLockedBanner(onAction: () {})),
        ),
      );

      expect(find.text('Sign in again to resume cloud sync.'), findsOneWidget);
      expect(
        find.text('Unlock to restore your synced data and settings.'),
        findsNothing,
      );
    },
  );

  testSyncWidgets('mobile and desktop dots distinguish locked from disabled', (
    tester,
  ) async {
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);

    Future<void> pumpSurface({required SyncUnlockState state}) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides,
            ...streamOverrides(),
            currentUserProvider.overrideWithValue(null),
            syncUnlockStateProvider.overrideWithValue(state),
          ],
          child: Row(
            children: [
              SizedBox(
                width: 300,
                child: ConversationsUserFooter(
                  onSettings: () {},
                  onSyncSettings: () {},
                ),
              ),
              SizedBox(
                width: 280,
                height: 600,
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
            ],
          ),
        ),
      );
      await tester.pump(const Duration(milliseconds: 300));
    }

    await pumpSurface(
      state: const SyncUnlockState.unlockRequired(
        SyncUnlockReason.keyMaterialAbsent,
      ),
    );
    expect(find.byTooltip('Sync locked'), findsNWidgets(2));
    expect(find.byTooltip('Sync disabled'), findsNothing);

    await pumpSurface(
      state: const SyncUnlockState.notApplicable(
        SyncUnlockNotApplicableReason.syncDisabled,
      ),
    );
    expect(find.byTooltip('Sync disabled'), findsNWidgets(2));
    expect(find.byTooltip('Sync locked'), findsNothing);
  });

  testSyncWidgets('new-account setup projects as encryption not set up', (
    tester,
  ) async {
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides,
          ...streamOverrides(),
          currentUserProvider.overrideWithValue(null),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          syncEnabledProvider.overrideWith((_) async => false),
          syncUnlockEnablementProvider.overrideWith(
            (_) async => SyncUnlockEnablement.unset,
          ),
          isSyncEncryptionReadyProvider.overrideWithValue(false),
          syncKeyRestoreOutcomeProvider.overrideWithValue(
            SyncKeyRestoreOutcome.materialAbsent,
          ),
          syncCloudAccountStateProvider.overrideWith(
            (_) async => SyncCloudAccountState.setupRequired,
          ),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => false,
          ),
        ],
        child: Row(
          children: [
            SyncLockedBanner(onAction: () {}),
            SizedBox(
              width: 300,
              child: ConversationsUserFooter(
                onSettings: () {},
                onSyncSettings: () {},
              ),
            ),
            SizedBox(
              width: 280,
              height: 600,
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
          ],
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('sync-locked-banner')), findsNothing);
    // A signed-in account mid-setup keeps the specific, actionable label.
    expect(find.byTooltip('Encryption not set up'), findsNWidgets(2));
    expect(find.byTooltip('Sync locked'), findsNothing);
  });

  testSyncWidgets('canonical state gates legacy-ready sync dots', (
    tester,
  ) async {
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final baseOverrides = fixture.overrides
        .where((override) => override.origin != isSyncReadyProvider)
        .toList();

    Future<ProviderContainer> pumpFor(SyncCloudAccountState cloudState) async {
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...baseOverrides,
            ...streamOverrides(),
            currentUserProvider.overrideWithValue(null),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            syncEnabledProvider.overrideWith((_) async => true),
            syncUnlockEnablementProvider.overrideWith(
              (_) async => SyncUnlockEnablement.enabled,
            ),
            isSyncEncryptionReadyProvider.overrideWithValue(true),
            syncKeyRestoreOutcomeProvider.overrideWithValue(
              SyncKeyRestoreOutcome.alreadyLoaded,
            ),
            syncCloudAccountStateProvider.overrideWith((_) async => cloudState),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
          child: ProviderScope(
            overrides: [
              syncStatusProvider.overrideWithValue(
                AsyncData(SyncStatus(state: SyncState.idle)),
              ),
            ],
            child: syncDots(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      return ProviderScope.containerOf(
        tester.element(find.byType(ConversationsUserFooter)),
      );
    }

    var container = await pumpFor(SyncCloudAccountState.setupRequired);
    expect(container.read(isSyncReadyProvider), isTrue);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.unverified(),
    );
    expect(find.byTooltip('Configuring...'), findsNWidgets(2));
    expect(find.byTooltip('All synced'), findsNothing);
    expect(tester.takeException(), isNull);

    container = await pumpFor(SyncCloudAccountState.current);
    expect(container.read(isSyncReadyProvider), isTrue);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.ready(),
    );
    expect(find.byTooltip('All synced'), findsNWidgets(2));
    expect(find.byTooltip('Configuring...'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testSyncWidgets('sync dots fail closed during authoritative refresh', (
    tester,
  ) async {
    final fixture = createTestOverrides();
    addTearDown(fixture.db.close);
    final refreshed = Completer<SyncCloudAccountState>();
    var lookupCount = 0;

    await tester.pumpWidget(
      createTestApp(
        overrides: [
          ...fixture.overrides.where(
            (override) => override.origin != isSyncReadyProvider,
          ),
          ...streamOverrides(),
          currentUserProvider.overrideWithValue(null),
          isSyncAuthenticatedProvider.overrideWithValue(true),
          syncEnabledProvider.overrideWith((_) async => true),
          syncUnlockEnablementProvider.overrideWith(
            (_) async => SyncUnlockEnablement.enabled,
          ),
          isSyncEncryptionReadyProvider.overrideWithValue(true),
          syncKeyRestoreOutcomeProvider.overrideWithValue(
            SyncKeyRestoreOutcome.alreadyLoaded,
          ),
          syncCloudAccountStateProvider.overrideWith((_) {
            lookupCount++;
            return lookupCount == 1
                ? Future.value(SyncCloudAccountState.current)
                : refreshed.future;
          }),
          hasPendingSyncEncryptionIdentityProvider.overrideWith(
            (_) async => false,
          ),
        ],
        child: ProviderScope(
          overrides: [
            syncStatusProvider.overrideWithValue(
              AsyncData(SyncStatus(state: SyncState.idle)),
            ),
          ],
          child: syncDots(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final container = ProviderScope.containerOf(
      tester.element(find.byType(ConversationsUserFooter)),
    );
    expect(find.byTooltip('All synced'), findsNWidgets(2));
    expect(tester.takeException(), isNull);

    container.invalidate(syncCloudAccountStateProvider);
    await tester.pump();

    final loading = container.read(syncCloudAccountStateProvider);
    expect(loading.isLoading, isTrue);
    expect(loading.hasValue, isTrue);
    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.resolving(),
    );
    expect(find.byTooltip('Configuring...'), findsNWidgets(2));
    expect(find.byTooltip('All synced'), findsNothing);
    expect(tester.takeException(), isNull);

    refreshed.complete(SyncCloudAccountState.current);
    await tester.pumpAndSettle();

    expect(
      container.read(syncUnlockStateProvider),
      const SyncUnlockState.ready(),
    );
    expect(find.byTooltip('All synced'), findsNWidgets(2));
    expect(find.byTooltip('Configuring...'), findsNothing);
    expect(tester.takeException(), isNull);
  });
}
