// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:supabase_flutter/supabase_flutter.dart';
import 'package:unboundchat/core/config/supabase_providers.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/features/chat/presentation/widgets/conversations_user_footer.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:unboundchat/shared/providers/connectivity_provider.dart';

import '../../helpers/test_app.dart';
import '../../helpers/design_golden_harness.dart';

const _fullIdentifier =
    '78c9e007-9ecd-5481-b585-3c10a0f90d5b-extra-long-identifier'
    '@anon.unboundchat.app';

void main() {
  setUpAll(loadDesignGoldenFonts);
  setUp(() async {
    await initTestPreferences();
  });

  for (final (reason, expected) in [
    (SyncStatusReason.pendingRetry, '2 pending changes'),
    (SyncStatusReason.pendingDependencies, '2 pending changes'),
    (SyncStatusReason.networkErrorWillRetry, 'Offline · 2 pending changes'),
  ]) {
    testWidgets('footer uses live count and reason $reason', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            currentUserProvider.overrideWithValue(null),
            syncUnlockStateProvider.overrideWithValue(
              const SyncUnlockState.ready(),
            ),
            isSyncInProgressProvider.overrideWithValue(false),
            syncStatusProvider.overrideWithValue(
              AsyncData(
                SyncStatus(
                  state: SyncState.offline,
                  reason: reason,
                  pendingChanges: 0,
                  lastSyncTime: DateTime.utc(2026),
                ),
              ),
            ),
            pendingSyncCountProvider.overrideWithValue(const AsyncData(2)),
          ],
          child: Scaffold(
            body: ConversationsUserFooter(
              onSettings: () {},
              onSyncSettings: () {},
            ),
          ),
        ),
      );
      await tester.pump();
      expect(find.byTooltip(expected), findsOneWidget);
      if (reason != SyncStatusReason.networkErrorWillRetry) {
        expect(find.byTooltip('Offline'), findsNothing);
      }
    });
  }

  testWidgets(
    'footer copy action copies the full ellipsized identifier accessibly',
    (tester) async {
      final semantics = tester.ensureSemantics();
      final platformCalls = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          platformCalls.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      await tester.pumpWidget(
        createTestApp(
          overrides: [
            currentUserProvider.overrideWithValue(
              const User(
                id: 'anonymous-account',
                appMetadata: {},
                userMetadata: {'full_name': 'Anonymous account'},
                aud: 'authenticated',
                email: _fullIdentifier,
                createdAt: '2026-07-30T12:00:00Z',
              ),
            ),
            isSyncReadyProvider.overrideWithValue(false),
            isSyncInProgressProvider.overrideWithValue(false),
            syncStatusProvider.overrideWithValue(
              AsyncData(SyncStatus(state: SyncState.disabled)),
            ),
            pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
          ],
          child: Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: ConversationsUserFooter(
                  onSettings: () {},
                  onSyncSettings: () {},
                ),
              ),
            ),
          ),
        ),
      );
      await tester.pump();

      final l10n = lookupAppLocalizations(const Locale('en'));
      final identifierText = tester.widget<Text>(find.text(_fullIdentifier));
      expect(identifierText.maxLines, 1);
      expect(identifierText.overflow, TextOverflow.ellipsis);

      final copyAction = find.byKey(
        const ValueKey('conversations-account-email-copy'),
      );
      expect(copyAction, findsOneWidget);
      expect(tester.getSize(copyAction), const Size(44, 44));
      final semanticsData = tester.getSemantics(copyAction).getSemanticsData();
      expect(semanticsData.label, l10n.anonEmailCopyButton);
      expect(semanticsData.hasAction(SemanticsAction.tap), isTrue);

      await tester.tap(copyAction);
      await tester.pump();

      final clipboardCall = platformCalls.singleWhere(
        (call) => call.method == 'Clipboard.setData',
      );
      expect(clipboardCall.arguments, {'text': _fullIdentifier});
      expect(find.text(l10n.anonEmailCopiedSnackbar), findsOneWidget);
      expect(
        (tester.widget<SnackBar>(find.byType(SnackBar)).margin! as EdgeInsets)
            .bottom,
        AppLayout.toastBottom,
      );
      await tester.pumpAndSettle();
      semantics.dispose();
    },
  );

  testWidgets('a signed-in footer at 2.0x text grows to show the name and '
      'email', (tester) async {
    prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
    await pumpDesignGolden(
      tester,
      brightness: Brightness.light,
      formFactor: DesignGoldenFormFactor.mobile,
      textScale: 2,
      overrides: [
        networkStatusProvider.overrideWithValue(NetworkStatus.online),
        currentUserProvider.overrideWithValue(
          const User(
            id: 'signed-in-account',
            appMetadata: {},
            userMetadata: {'full_name': 'Alex Morgan'},
            aud: 'authenticated',
            email: 'alex@example.com',
            createdAt: '2026-07-30T12:00:00Z',
          ),
        ),
        isSyncReadyProvider.overrideWithValue(false),
        isSyncInProgressProvider.overrideWithValue(false),
        syncStatusProvider.overrideWithValue(
          AsyncData(SyncStatus(state: SyncState.disabled)),
        ),
        pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
      ],
      home: Scaffold(
        body: Align(
          alignment: Alignment.topLeft,
          child: ConversationsUserFooter(
            onSettings: () {},
            onSyncSettings: () {},
          ),
        ),
      ),
    );
    expect(tester.takeException(), isNull, reason: 'no overflow');
    final footer = tester.getRect(find.byType(ConversationsUserFooter));
    for (final text in ['Alex Morgan', 'alex@example.com']) {
      final rect = tester.getRect(find.text(text));
      expect(rect.top, greaterThanOrEqualTo(footer.top), reason: text);
      expect(rect.bottom, lessThanOrEqualTo(footer.bottom), reason: text);
    }
  });

  for (final brightness in Brightness.values) {
    testWidgets('signed-in footer avatar ${brightness.name} golden', (
      tester,
    ) async {
      prepareDesignGoldenViewport(tester, DesignGoldenFormFactor.mobile);
      await pumpDesignGolden(
        tester,
        brightness: brightness,
        formFactor: DesignGoldenFormFactor.mobile,
        overrides: [
          networkStatusProvider.overrideWithValue(NetworkStatus.online),
          currentUserProvider.overrideWithValue(
            const User(
              id: 'signed-in-account',
              appMetadata: {},
              userMetadata: {'full_name': 'Marko Horvat'},
              aud: 'authenticated',
              email: 'marko@example.test',
              createdAt: '2026-07-30T12:00:00Z',
            ),
          ),
          isSyncReadyProvider.overrideWithValue(false),
          isSyncInProgressProvider.overrideWithValue(false),
          syncStatusProvider.overrideWithValue(
            AsyncData(SyncStatus(state: SyncState.disabled)),
          ),
          pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
        ],
        home: Builder(
          builder: (context) => Scaffold(
            body: Align(
              alignment: Alignment.topLeft,
              child: SizedBox(
                width: 320,
                child: RepaintBoundary(
                  key: const ValueKey('signed-in-footer-golden'),
                  child: ColoredBox(
                    color: context.chroma.canvas,
                    child: ConversationsUserFooter(
                      onSettings: () {},
                      onSyncSettings: () {},
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      );
      expect(find.text('Marko Horvat'), findsOneWidget);
      await expectLater(
        find.byKey(const ValueKey('signed-in-footer-golden')),
        matchesGoldenFile(
          'goldens/conversations_user_footer_${brightness.name}.png',
        ),
      );
    });
  }
}
