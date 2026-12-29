// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:go_router/go_router.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:unboundchat/app.dart';
import 'package:unboundchat/core/config/paywall_copy.dart';
import 'package:unboundchat/core/local_data/local_data_identity.dart';
import 'package:unboundchat/core/local_data/local_data_partition_controller.dart';
import 'package:unboundchat/services/logging/app_logger.dart';
import 'package:unboundchat/core/navigation/app_router.dart';
import 'package:unboundchat/core/navigation/navigator_keys.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:unboundchat/services/security/app_lock_service.dart';
import 'package:unboundchat/services/subscription/subscription_providers.dart';

import '../helpers/test_provider_overrides.dart';

void main() {
  for (final boundary in ['ready', 'locked', 'partition']) {
    for (final reminders in [true, false]) {
      testWidgets(
        'production root delivers downgrade: reminders=$reminders, $boundary',
        (tester) async {
          SharedPreferences.setMockInitialValues({});
          PaywallCopy.debugShowPaidFeatureRemindersOverride = reminders;
          addTearDown(
            () => PaywallCopy.debugShowPaidFeatureRemindersOverride = null,
          );
          final setup = createTestOverrides();
          final router = GoRouter(
            navigatorKey: appNavigatorKey,
            routes: [GoRoute(path: '/', builder: (_, _) => const Scaffold())],
          );
          final logs = <String>[];
          AppLogger.instance.installSessionSink(logs.add);
          addTearDown(AppLogger.instance.clearSessionSink);
          var locked = boundary == 'locked';
          final partition = _Partition(boundary == 'partition');
          final container = ProviderContainer(
            overrides: [
              ...setup.overrides,
              localDataPartitionControllerProvider.overrideWith(
                () => partition,
              ),
              appRouterProvider.overrideWithValue(router),
              isAppLockResolvedProvider.overrideWithValue(true),
              isAppLockedProvider.overrideWith((_) => locked),
              proDowngradeListenerProvider.overrideWith((_) {}),
            ],
          );
          await tester.pumpWidget(
            UncontrolledProviderScope(
              container: container,
              child: const ChatApp(),
            ),
          );
          await tester.pump();
          container.read(downgradeNotificationProvider.notifier).state = true;
          await tester.pump();
          if (boundary != 'ready') {
            expect(find.byType(AlertDialog), findsNothing);
            if (reminders) {
              expect(
                container.read(downgradeNotificationProvider),
                isTrue,
                reason: 'a blocked notification must remain pending',
              );
            }
            locked = false;
            container.invalidate(isAppLockedProvider);
            partition.ready();
          }
          await tester.pump();
          await tester.pump();
          if (reminders) {
            expect(find.byType(AlertDialog), findsOneWidget);
            final context = tester.element(find.byType(AlertDialog));
            expect(
              find.text(AppLocalizations.of(context)!.subscriptionExpired),
              findsOneWidget,
            );
            final l10n = AppLocalizations.of(context)!;
            expect(find.text(l10n.premiumFeatureCloudSync), findsOneWidget);
            expect(
              find.text(l10n.serverAlertSettingTitle),
              findsNothing,
              reason: 'server alerts are not live, so they were never lost',
            );
            expect(container.read(downgradeNotificationProvider), isFalse);
            expect(
              logs.join(),
              contains('event=subscription.downgrade.started'),
            );
            expect(logs.join(), contains('event=subscription.downgrade.ok'));
            await tester.tap(
              find.text(MaterialLocalizations.of(context).okButtonLabel),
            );
            await tester.pumpAndSettle();
            expect(find.byType(AlertDialog), findsNothing);
          } else {
            expect(find.byType(AlertDialog), findsNothing);
          }
          await tester.pumpWidget(const SizedBox());
          container.dispose();
          router.dispose();
          await tester.runAsync(setup.db.close);
        },
      );
    }
  }
}

class _Partition extends LocalDataPartitionController {
  _Partition(this.blocked);
  final bool blocked;
  @override
  LocalDataPartitionState build() => blocked
      ? LocalDataPartitionState.switching(
          activeIdentity: const LocalDataIdentity.guest(),
          targetIdentity: const LocalDataIdentity.guest(),
        )
      : LocalDataPartitionState.ready(const LocalDataIdentity.guest());

  void ready() =>
      state = LocalDataPartitionState.ready(const LocalDataIdentity.guest());
}
