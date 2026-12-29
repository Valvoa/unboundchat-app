// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../core/local_data/local_data_partition_controller.dart';
import '../../../../core/utils/log_ref.dart';
import '../../agent_rename_diagnostics.dart';
import '../../hermes_management_controller.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../core/local_data/local_data_identity.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/rename_dialog.dart';
import '../../../models/data/providers/model_settings_provider.dart';
import '../../../e2e/data/e2e_gateway_providers.dart';

Future<String?> showAgentRenameDialog(BuildContext context, String current) =>
    showRenameDialog(
      context,
      title: AppLocalizations.of(context)!.renameAgent,
      initial: current,
      maxLength: 60,
    );

Future<void> renameAgent(
  BuildContext context,
  WidgetRef ref,
  String gatewayId,
  String current,
) async {
  final watch = Stopwatch()..start();
  final fields = {
    'operation': LogValue.token('agent_rename'),
    'gatewayRef': LogValue.ref(LogRef.gateway(gatewayId)),
  };
  recordAgentRenameAttempt(gatewayId, AgentRenameOutcome.started);
  // A refresh can dispose the originating row while its dialog remains open.
  // Keep the page lifetime and account authority, not that row's WidgetRef.
  final pageContext = ModalRoute.of(context)?.subtreeContext ?? context;
  final container = ProviderScope.containerOf(context, listen: false);
  final identity = ref.read(localDataIdentityProvider);
  final barrier = ref.read(localDataWorkAdmissionBarrierProvider);
  final generation = barrier.graphGeneration;
  String? name;
  try {
    name = await showAgentRenameDialog(context, current);
  } on Object catch (error, stack) {
    reportActionFailure(
      event: LogEvents.modelAgentRenameFailed,
      errorCode: AppErrorCode.boundedOperationFailed,
      error: error,
      stackTrace: stack,
      fields: {
        ...fields,
        'phase': LogValue.token('dialog'),
        'errorRuntimeType': LogValue.errorType(error),
        'elapsedMs': LogValue.elapsed(watch.elapsed),
      },
    );
    if (context.mounted) {
      final l10n = AppLocalizations.of(context)!;
      AppFeedback.show(
        context,
        message: l10n.failedToSave(l10n.unknownError),
        level: FeedbackLevel.error,
      );
    }
    return;
  }
  if (name == null || !pageContext.mounted) {
    recordAgentRenameAttempt(
      gatewayId,
      AgentRenameOutcome.cancelled,
      reason: name == null ? 'dismissed' : 'page_closed',
      elapsed: watch.elapsed,
    );
    return;
  }
  final ownerChanged =
      container.read(localDataIdentityProvider) != identity ||
      !barrier.isCurrentGeneration(identity, generation);
  final targetExists =
      !ownerChanged &&
      (container
                  .read(hermesE2eGatewaysProvider)
                  .asData
                  ?.value
                  .containsKey(gatewayId) ==
              true ||
          container
              .read(hermesManagementControllerProvider.notifier)
              .containsGateway(gatewayId));
  if (ownerChanged || !targetExists) {
    recordAgentRenameAttempt(
      gatewayId,
      AgentRenameOutcome.cancelled,
      reason: ownerChanged ? 'owner_changed' : 'target_removed',
      elapsed: watch.elapsed,
    );
    final l10n = AppLocalizations.of(pageContext)!;
    AppFeedback.show(
      pageContext,
      message: ownerChanged
          ? l10n.hermesAccountChangeBlocked
          : l10n.hermesActionAlreadyAbsent,
      level: FeedbackLevel.warning,
    );
    return;
  }
  final settings = container.read(modelSettingsProvider.notifier);
  // The guarded boundary reports save failures and unknown timeout outcomes.
  final saved = await runGuardedAction<bool>(
    pageContext,
    event: LogEvents.modelAgentRenameFailed,
    within: InteractionBudgets.storage,
    fields: {...fields, 'phase': LogValue.token('save')},
    failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
    action: () async {
      await settings.updateAgentPreferences(gatewayId, name: name);
      return true;
    },
  );
  if (saved == true) {
    recordAgentRenameAttempt(
      gatewayId,
      AgentRenameOutcome.saved,
      elapsed: watch.elapsed,
    );
  }
}

Future<void> toggleAgentFavorite(
  BuildContext context,
  WidgetRef ref,
  String id,
) => runGuardedAction<bool>(
  context,
  event: LogEvents.modelAgentPrefsTimedOut,
  within: InteractionBudgets.storage,
  failureMessage: (l10n) => l10n.failedToSave(l10n.unknownError),
  action: () async {
    await ref
        .read(modelSettingsProvider.notifier)
        .updateAgentPreferences(id, toggleFavorite: true);
    return true;
  },
).then((_) {});
