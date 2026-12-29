// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';
import 'package:unboundchat/services/subscription/subscription_status.dart';
import 'package:unboundchat/services/sync/sync_encryption_service.dart';
import 'package:unboundchat/services/sync/sync_auth_service.dart';
import 'package:unboundchat/services/sync/sync_providers.dart';
import 'package:unboundchat/shared/widgets/sync_locked_banner.dart';

import '../../helpers/test_app.dart';
import '../../helpers/test_provider_overrides.dart';

void main() {
  setUp(initTestPreferences);
  for (final initial in ['denied', 'granted', 'unknown', 'failed read']) {
    testWidgets('unlock banner with $initial entitlement', (tester) async {
      final fixture = createTestOverrides();
      addTearDown(fixture.db.close);
      final lines = <String>[];
      AppLogger.instance.installSessionSink(lines.add);
      addTearDown(AppLogger.instance.clearSessionSink);
      var decision = switch (initial) {
        'denied' => EntitlementDecision.denied,
        'granted' => EntitlementDecision.granted,
        _ => EntitlementDecision.unknown,
      };
      await tester.pumpWidget(
        createTestApp(
          overrides: [
            ...fixture.overrides.where(
              (override) =>
                  initial != 'failed read' ||
                  override.origin != subscriptionStatusProvider,
            ),
            entitlementClockProvider.overrideWithValue(
              DateTime.utc(2026, 1, 1),
            ),
            if (initial == 'failed read') ...[
              subscriptionStatusProvider.overrideWithValue(
                AsyncError<SubscriptionStatus>(
                  StateError('synthetic'),
                  StackTrace.current,
                ),
              ),
              debugProHonoredProvider.overrideWithValue(false),
            ] else
              syncAccessDecisionProvider.overrideWith((_) => decision),
            isSyncAuthenticatedProvider.overrideWithValue(true),
            syncEnabledProvider.overrideWith((_) async => true),
            syncUnlockEnablementProvider.overrideWith(
              (_) async => SyncUnlockEnablement.enabled,
            ),
            isSyncEncryptionReadyProvider.overrideWithValue(false),
            syncKeyRestoreOutcomeProvider.overrideWithValue(
              SyncKeyRestoreOutcome.materialAbsent,
            ),
            syncCloudAccountStateProvider.overrideWith(
              (_) async => SyncCloudAccountState.current,
            ),
            hasPendingSyncEncryptionIdentityProvider.overrideWith(
              (_) async => false,
            ),
          ],
          child: Scaffold(body: SyncLockedBanner(onAction: () {})),
        ),
      );
      await tester.pumpAndSettle();
      final container = ProviderScope.containerOf(
        tester.element(find.byType(SyncLockedBanner)),
      );
      final banner = find.byKey(const ValueKey('sync-locked-banner'));
      if (initial == 'denied') {
        expect(
          banner,
          findsNothing,
          reason: 'Confirmed denial must withhold the unlock banner',
        );
        expect(
          container.read(syncUnlockStateProvider).notApplicableReason?.name,
          'syncAccessDenied',
        );
        expect(
          lines.where(
            (line) => line.contains('event=sync.unlock_entitlement.observed'),
          ),
          hasLength(1),
        );
        expect(lines.join('\n'), contains('decision=denied'));
        decision = EntitlementDecision.granted;
        container.invalidate(syncAccessDecisionProvider);
        await tester.pumpAndSettle();
        expect(banner, findsOneWidget);
        expect(
          container.read(syncUnlockStateProvider).reason,
          SyncUnlockReason.keyMaterialAbsent,
        );
      } else {
        expect(banner, findsOneWidget);
        expect(
          container.read(syncUnlockStateProvider).reason,
          SyncUnlockReason.keyMaterialAbsent,
        );
        expect(
          lines.where(
            (line) => line.contains('event=sync.unlock_entitlement.observed'),
          ),
          isEmpty,
        );
        if (initial == 'failed read') {
          expect(
            container.read(syncAccessDecisionProvider),
            EntitlementDecision.unknown,
          );
          expect(
            lines.join('\n'),
            contains('event=subscription.status.degraded'),
          );
        }
      }
      await tester.pumpWidget(const SizedBox());
    });
  }
}
