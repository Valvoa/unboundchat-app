// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:unboundchat/core/errors/exceptions.dart';
import 'package:unboundchat/features/settings/presentation/widgets/sync_sections/sync_status_header.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/analytics/analytics_service.dart';
import 'package:unboundchat/services/analytics/sentry_service.dart';
import 'package:unboundchat/services/sync/sync_health_monitor.dart';
import 'package:unboundchat/services/sync/sync_pipeline/post_sync_hooks.dart';
import 'package:unboundchat/services/sync/sync_pipeline/sync_state_machine.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/services/sync/sync_queue_manager.dart';
import 'package:unboundchat/services/sync/sync_service.dart';

import '../../helpers/fake_supabase_adapter.dart';
import '../../helpers/fake_sync_server.dart';
import '../../helpers/mock_services.dart';
import '../../helpers/test_database.dart';

const _rawMarker = 'sk-live-DEADBEEF-RAW_SYNC_REASON';
const _technicalMarker = 'TECHNICAL_SYNC_REASON_DETAIL';

final class _SecretCodedError with LoggableError implements Exception {
  @override
  String get errorCode => 'test_sync_coded_failure';

  @override
  String toString() => _rawMarker;
}

Future<void> _pumpStatus(WidgetTester tester, SyncStatus status) async {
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

void main() {
  final l10n = lookupAppLocalizations(const Locale('en'));

  testWidgets('terminal reasons render exact localized copy', (tester) async {
    final cases = <({SyncStatusReason reason, List<String> expected})>[
      (
        reason: SyncStatusReason.aadUpgradePreparing,
        expected: [l10n.syncAadUpgradePreparing],
      ),
      (
        reason: SyncStatusReason.encryptionUpgradePreparing,
        expected: [l10n.syncEncryptionUpgradePreparing],
      ),
      (
        reason: SyncStatusReason.quarantinedItems,
        expected: [l10n.syncQuarantinedItems],
      ),
      (
        reason: SyncStatusReason.reauthenticationRequired,
        expected: [l10n.syncReauthenticationRequired],
      ),
      (
        reason: SyncStatusReason.accountWiped,
        expected: [l10n.syncAccountWiped, l10n.syncAccountWipedDescription],
      ),
      (
        reason: SyncStatusReason.accountWipeHandlingFailed,
        expected: [l10n.syncAccountWipeHandlingFailed],
      ),
      (
        reason: SyncStatusReason.aadUpgradeBlocked,
        expected: [l10n.syncAadUpgradeBlocked],
      ),
      (
        reason: SyncStatusReason.encryptionUpgradeBlocked,
        expected: [l10n.syncEncryptionUpgradeBlocked],
      ),
      (
        reason: SyncStatusReason.accountValidityCheckFailed,
        expected: [l10n.syncAccountCheckUnavailable],
      ),
      (
        reason: SyncStatusReason.syncCapabilityBootstrapFailed,
        expected: [l10n.syncAccountCheckUnavailable],
      ),
      (
        reason: SyncStatusReason.serverWriteDenied,
        expected: [l10n.syncServerWriteDenied],
      ),
      (
        reason: SyncStatusReason.subscriptionRequired,
        expected: [l10n.syncSubscriptionRequired],
      ),
    ];

    for (final testCase in cases) {
      await _pumpStatus(
        tester,
        SyncStatus(
          state: SyncState.error,
          reason: testCase.reason,
          errorMessage: _technicalMarker,
        ),
      );

      for (final expected in testCase.expected) {
        expect(find.text(expected), findsOneWidget);
      }
      expect(find.textContaining(_technicalMarker), findsNothing);
      if (testCase.reason == SyncStatusReason.accountValidityCheckFailed ||
          testCase.reason == SyncStatusReason.syncCapabilityBootstrapFailed) {
        // Neither reason comes from a network failure, so the notice must not
        // send the user to check their connection.
        expect(find.textContaining('connection'), findsNothing);
      }
    }
  });

  testWidgets('raw full-sync exception detail never reaches rendered copy', (
    tester,
  ) async {
    const userId = 'sync-reason-privacy-user';
    final db = createTestDatabase();
    final server = FakeSyncServer.entitled();
    final adapter = FakeSupabaseAdapter(
      server.newClient(userId: userId),
      userEmail: '$userId@example.test',
    );
    final state = SyncStateMachine(
      SentryService(analytics: AnalyticsService()),
    );
    final hooks = PostSyncHooks(
      db: db,
      supabase: adapter,
      state: state,
      queueManager: SyncQueueManager(db),
      auth: MockSyncAuthService(),
      healthMonitor: SyncHealthMonitor(),
    );
    addTearDown(() async {
      state.dispose();
      await (adapter.auth as dynamic).dispose();
      await db.close();
    });

    final result = hooks.finalizeError(_SecretCodedError(), StackTrace.current);

    await _pumpStatus(tester, state.currentStatus);

    expect(find.textContaining(_rawMarker), findsNothing);
    expect(find.text(l10n.syncError), findsOneWidget);
    expect(result.reason, SyncStatusReason.fullSyncFailed);
    expect(result.error, 'test_sync_coded_failure');
    expect(state.currentStatus.errorMessage, isNot(contains(_rawMarker)));
  });
}
