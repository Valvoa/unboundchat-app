// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../core/async/bounded.dart';
import '../../core/config/interaction_budgets.dart';
import '../../core/config/page_transitions.dart';
import '../../core/errors/exceptions.dart';
import '../../core/local_data/local_data_identity.dart';
import '../../features/settings/presentation/screens/anon_account_setup_screen.dart';
import '../../features/settings/presentation/screens/recovery_phrase_entry_screen.dart';
import '../../services/logging/app_logger.dart';
import '../../services/logging/log_events.dart';
import '../../services/logging/log_fields.dart';
import '../../services/subscription/premium_features.dart';
import '../providers/account_checkout_provider.dart';
import '../providers/pending_identity_action.dart';
import '../utils/app_overlays.dart';
import 'account_gate_sheet.dart';

final accountGateAnonymousLauncherProvider = Provider<IdentityDialogLauncher>(
  (_) =>
      (context) => Navigator.of(context).push<bool>(
        platformPageRoute(builder: (_) => const AnonAccountSetupScreen()),
      ),
);
final accountGateRecoveryLauncherProvider = Provider<IdentityDialogLauncher>(
  (_) =>
      (context) => Navigator.of(context).push<bool>(
        platformPageRoute(builder: (_) => const RecoveryPhraseEntryScreen()),
      ),
);

Future<bool> showAccountGate({
  required BuildContext context,
  required WidgetRef ref,
  required String entryPoint,
  required FutureOr<void> Function() continueAction,
  String selectedPlanId = 'yearly',
  bool restoring = false,
  String? storeNotFound,
  PremiumFeature? feature,
}) async {
  final stopwatch = Stopwatch()..start();
  final operationId = identityHashCode(stopwatch);
  final action = PendingIdentityAction(
    kind: restoring
        ? PendingIdentityActionKind.restorePurchases
        : PendingIdentityActionKind.purchase,
    requestedFromIdentity: ref.read(localDataIdentityProvider),
    requestedAt: DateTime.now(),
    packageIdentifier: selectedPlanId,
    feature: feature,
    accountGate: true,
    accountGateFromUpgrade: entryPoint == 'upgradeSheet',
  );
  final notifier = ref.read(pendingIdentityActionProvider.notifier);
  notifier.record(action);
  AppLogger.instance.event(
    LogEvents.subscriptionAccountGateObserved,
    fields: {
      'operationId': LogValue.count(operationId),
      'phase': LogValue.token('shown'),
      'variant': LogValue.token(
        !restoring
            ? 'purchase'
            : storeNotFound == null
            ? 'restore'
            : 'restoreNotFound',
      ),
      'source': LogValue.token(entryPoint),
    },
  );
  try {
    final choice = await showAppSheet<AccountGateChoice>(
      context: context,
      isScrollControlled: true,
      builder: (_) => AccountGateSheet(
        restoring: restoring,
        storeNotFound: storeNotFound,
        selectedPlanId: selectedPlanId,
      ),
    );
    AppLogger.instance.event(
      LogEvents.subscriptionAccountGateObserved,
      fields: {
        'operationId': LogValue.count(operationId),
        'phase': LogValue.token('choice'),
        'result': LogValue.token(choice?.name ?? 'dismissed'),
      },
    );
    if (choice == null || !context.mounted) {
      notifier.clear(action);
      return false;
    }
    // A newer launch recorded its own action while this sheet was open. It
    // owns the account route now; re-recording here would supersede it.
    final pending = ref.read(pendingIdentityActionProvider);
    if (pending != null && !identical(pending, action)) {
      AppLogger.instance.event(
        LogEvents.subscriptionAccountGateObserved,
        fields: {
          'operationId': LogValue.count(operationId),
          'phase': LogValue.token('superseded'),
          'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
        },
      );
      return false;
    }
    final launcher = switch (choice) {
      AccountGateChoice.createAnonymous => ref.read(
        accountGateAnonymousLauncherProvider,
      ),
      AccountGateChoice.signIn => ref.read(identityDialogLauncherProvider),
      AccountGateChoice.recoverPhrase => ref.read(
        accountGateRecoveryLauncherProvider,
      ),
    };
    return await signInThenContinue(
      context: context,
      ref: ref,
      action: action,
      showAuthDialog: (context) async {
        final result = await launcher(context);
        AppLogger.instance.event(
          LogEvents.subscriptionAccountGateObserved,
          fields: {
            'operationId': LogValue.count(operationId),
            'phase': LogValue.token('accountRoute'),
            'result': LogValue.token(
              result == true
                  ? choice == AccountGateChoice.createAnonymous
                        ? 'created'
                        : 'signedIn'
                  : 'cancelled',
            ),
          },
        );
        return result;
      },
      continueAction: continueAction,
    );
  } catch (error) {
    notifier.clear(action);
    AppLogger.instance.event(
      LogEvents.subscriptionAccountGateFailed,
      fields: {
        'operationId': LogValue.count(operationId),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(AppErrorCode.accountGateRouteFailed),
      },
    );
    rethrow;
  }
}

enum AccountCheckoutResult { ready, alreadyPro, unavailable }

Future<AccountCheckoutResult> prepareAccountCheckout(WidgetRef ref) async {
  final stopwatch = Stopwatch()..start();
  final operationId = identityHashCode(stopwatch);
  AppLogger.instance.event(
    LogEvents.subscriptionCheckoutIdentityStarted,
    fields: {'operationId': LogValue.count(operationId)},
  );
  try {
    final hasPro = await bounded<bool>(
      Future<bool>.sync(ref.read(accountCheckoutPreparationProvider)),
      within: InteractionBudgets.network,
      onTimeout: LogEvents.subscriptionCheckoutIdentityTimedOut,
      // This boundary logs the terminal result below, including deadlines.
      reportError: (error, elapsed) => stopwatch.stop(),
    );
    AppLogger.instance.event(
      LogEvents.subscriptionCheckoutIdentityOk,
      fields: {
        'operationId': LogValue.count(operationId),
        'result': LogValue.token(hasPro ? 'alreadyPro' : 'ready'),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
    return hasPro
        ? AccountCheckoutResult.alreadyPro
        : AccountCheckoutResult.ready;
  } catch (error) {
    AppLogger.instance.event(
      error is TimeoutException
          ? LogEvents.subscriptionCheckoutIdentityTimedOut
          : LogEvents.subscriptionCheckoutIdentityFailed,
      fields: {
        'operationId': LogValue.count(operationId),
        'errorRuntimeType': LogValue.errorType(error),
        'errorCode': LogValue.errorCode(
          error is TimeoutException
              ? AppErrorCode.accountCheckoutIdentityTimedOut
              : error is LoggableError
              ? error.errorCode
              : AppErrorCode.accountCheckoutIdentityFailed,
        ),
        'elapsedMs': LogValue.elapsed(stopwatch.elapsed),
      },
    );
    return AccountCheckoutResult.unavailable;
  }
}
