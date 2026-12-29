// SPDX-License-Identifier: MIT
import 'package:unboundchat/services/sync/sync_unlock_state.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/services/sync/sync_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/features/chat/presentation/providers/chat_providers.dart';
import 'package:unboundchat/features/settings/presentation/widgets/settings_profile_card.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';

import '../../helpers/test_app.dart';

void main() {
  setUp(initTestPreferences);

  for (final (access, label) in [
    (EntitlementDecision.unknown, null),
    (EntitlementDecision.denied, 'FREE PLAN'),
    (EntitlementDecision.granted, 'PRO PLAN'),
  ]) {
    testWidgets('profile plan badge reflects verified access $access', (
      tester,
    ) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            isSyncAuthenticatedProvider.overrideWithValue(false),
            syncUserEmailProvider.overrideWithValue(null),
            userDisplayNameProvider.overrideWith((_) async => null),
            entitlementAccessProvider.overrideWithValue(
              EntitlementAccessState(pro: access, sync: access),
            ),
          ],
          child: const Scaffold(body: SettingsProfileCard()),
        ),
      );
      await tester.pumpAndSettle();
      expect(
        find.text('FREE PLAN'),
        label == 'FREE PLAN' ? findsOneWidget : findsNothing,
      );
      expect(
        find.text('PRO PLAN'),
        label == 'PRO PLAN' ? findsOneWidget : findsNothing,
      );
      expect(find.text('Sign In'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final (encryptionReady, syncReady, label) in [
    (false, false, 'Encryption not set up'),
    (true, false, 'Sync disabled'),
    (true, true, 'All synced'),
  ]) {
    testWidgets('profile shows $label from sync state', (tester) async {
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            syncUnlockStateProvider.overrideWithValue(
              encryptionReady
                  ? const SyncUnlockState.ready()
                  : const SyncUnlockState.setupRequired(),
            ),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            isSyncEncryptionReadyProvider.overrideWithValue(encryptionReady),
            isSyncReadyProvider.overrideWithValue(syncReady),
            isSyncInProgressProvider.overrideWithValue(false),
            pendingSyncCountProvider.overrideWithValue(const AsyncData(0)),
            syncStatusProvider.overrideWithValue(
              AsyncData(
                SyncStatus(
                  state: syncReady ? SyncState.idle : SyncState.disabled,
                ),
              ),
            ),
            syncUserEmailProvider.overrideWithValue('reader@example.com'),
            userDisplayNameProvider.overrideWith((_) async => 'Reader'),
            effectiveProProvider.overrideWithValue(false),
          ],
          child: const Scaffold(body: SettingsProfileCard()),
        ),
      );
      await tester.pump();
      expect(find.text(label), findsOneWidget);
      expect(find.text('Cloud Sync'), findsNothing);
    });
  }
}
