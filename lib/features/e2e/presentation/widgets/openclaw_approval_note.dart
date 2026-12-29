// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../hermes/presentation/widgets/hermes_command_block.dart';

/// Owner-approved guidance, inside the existing agent card.
class OpenClawApprovalNote extends StatelessWidget {
  const OpenClawApprovalNote({super.key, required this.requestId});

  final String requestId;
  String get command => 'openclaw devices approve $requestId';

  Future<void> _copy(BuildContext context) async {
    final watch = Stopwatch()..start();
    AppLogger.instance.event(LogEvents.uiManualPairCopyStarted);
    final copied = await boundedOr<bool>(
      Clipboard.setData(ClipboardData(text: command)).then((_) => true),
      fallback: false,
      within: InteractionBudgets.storage,
      onFailure: LogEvents.uiManualPairCopyTimedOut,
      fields: {
        'operation': LogValue.token('openclaw_approval_command'),
        'errorCode': LogValue.errorCode(AppErrorCode.clipboardWriteFailed),
      },
    );
    if (copied) {
      AppLogger.instance.event(
        LogEvents.uiManualPairCopyOk,
        fields: {'elapsedMs': LogValue.elapsed(watch.elapsed)},
      );
    }
    if (!context.mounted) return;
    final l10n = AppLocalizations.of(context)!;
    if (copied) {
      AppFeedback.success(context, l10n.copiedToClipboard);
    } else {
      AppFeedback.error(context, l10n.failed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text.rich(
            TextSpan(
              children: [
                TextSpan(
                  text: '${l10n.agentApprovePhoneTitle} ',
                  style: AppTypography.controlLabel.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                TextSpan(text: l10n.agentApprovePhoneBody),
              ],
            ),
            style: AppTypography.controlValue,
          ),
          const SizedBox(height: AppSpacing.m),
          HermesCommandBlock(
            label: 'OpenClaw',
            command: command,
            copyLabel: l10n.copy,
            copySemanticLabel: l10n.agentCopyApprovalCommand,
            horizontalScroll: true,
            onCopy: () => _copy(context),
          ),
          const SizedBox(height: AppSpacing.s),
          Text(l10n.agentApprovalAutoUpdates, style: AppTypography.supporting),
        ],
      ),
    );
  }
}
