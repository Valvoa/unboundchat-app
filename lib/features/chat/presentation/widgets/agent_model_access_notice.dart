// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/errors/exceptions.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../byoc/data/model_access_evidence_provider.dart';
import '../../../byoc/domain/model_access_choice.dart';
import '../../../e2e/data/agent_credentials_provider.dart';
import '../../../hermes/presentation/screens/hermes_model_access_page.dart';
import '../../../hermes/presentation/widgets/model_access_picker.dart';
import '../../../hermes/presentation/widgets/model_access_problem.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import 'chat_reading_column.dart';

/// Occupies the agent notice slot above the transcript, using its gutters.
class AgentModelAccessNotice extends ConsumerStatefulWidget {
  const AgentModelAccessNotice({required this.gatewayId, super.key});
  final String gatewayId;

  @override
  ConsumerState<AgentModelAccessNotice> createState() =>
      _AgentModelAccessNoticeState();
}

class _AgentModelAccessNoticeState
    extends ConsumerState<AgentModelAccessNotice> {
  bool _verificationScheduled = false;

  Future<void> _verify() async {
    try {
      await ref
          .read(modelAccessEvidenceWriterProvider(widget.gatewayId))
          .verifyOnChatOpen(
            ref.read(agentCredentialsClientProvider(widget.gatewayId)),
          );
    } on Object catch (error) {
      AppLogger.instance.event(
        agentCredentialsFailureEvent(error),
        fields: {
          'operation': LogValue.token('model_warning_verify'),
          ...failureReasonFields(
            error,
            fallbackCode: AppErrorCode.asyncReadFailed,
          ),
        },
      );
    }
  }

  @override
  void didUpdateWidget(AgentModelAccessNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.gatewayId != widget.gatewayId) _verificationScheduled = false;
  }

  @override
  Widget build(BuildContext context) {
    // Evidence reads report errors at their data boundary.
    final choice = ref
        .watch(modelAccessEvidenceProvider(widget.gatewayId))
        .asData
        ?.value;
    if (choice == null || choice.deliveryState == ModelAccessState.verified) {
      return const SizedBox.shrink();
    }
    if (!_verificationScheduled) {
      _verificationScheduled = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_verify());
      });
    }
    final l = AppLocalizations.of(context)!;
    return ChatReadingColumn.measure(
      child: Padding(
        padding: const EdgeInsets.all(AppSpacing.l),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            AppCallout(
              key: const ValueKey('agent-model-warning'),
              tone: CalloutTone.warning,
              icon: AppIcons.warningAmber,
              message: modelVerificationWarningText(
                l,
                reason: choice.verificationReason,
                provider: modelProviderNamed(choice.provider).name,
                restartFailed:
                    choice.deliveryState == ModelAccessState.savedRestartFailed,
              ),
            ),
            TextButton(
              onPressed: () => Navigator.of(context).push<void>(
                MaterialPageRoute(
                  builder: (_) =>
                      HermesModelAccessPage(gatewayId: widget.gatewayId),
                ),
              ),
              child: Text(l.modelVerifyFixAction),
            ),
          ],
        ),
      ),
    );
  }
}
