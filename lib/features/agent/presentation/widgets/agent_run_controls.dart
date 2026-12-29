// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/theme.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/spacing.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../data/providers/agent_run_state_provider.dart';

/// Shared presentation-layer run controls used by the chat card and run pane.
class AgentRunControls {
  const AgentRunControls._();

  static Future<void> steer({
    required BuildContext context,
    required WidgetRef ref,
    required String runSyncId,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final actions = ref.read(agentRunLifecycleActionsProvider);
    var pauseArmed = false;
    var pauseReleased = false;
    try {
      final paused = await actions.requestFeedbackPause(runSyncId);
      if (!paused) return;
      pauseArmed = true;
      final feedback = context.mounted
          ? await showAppSheet<String>(
              context: context,
              isScrollControlled: true,
              builder: (_) => const AgentRunSteerSheet(),
            )
          : null;
      // Empty feedback is the lifecycle token's explicit resume signal. This
      // also releases the pause when the sheet is dragged away or dismissed.
      pauseReleased = await actions.submitFeedback(
        runSyncId,
        feedback?.trim() ?? '',
      );
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunFeedbackSubmissionDegraded,
        fields: {
          'run': LogValue.ref(LogRef.agentRun(runSyncId)),
          'phase': LogValue.token('steer'),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (!context.mounted) return;
      AppFeedback.error(context, l10n.agentChatRunCancelFailed);
    } finally {
      if (pauseArmed && !pauseReleased) {
        try {
          await actions.submitFeedback(runSyncId, '');
        } catch (error, stackTrace) {
          AppLogger.instance.event(
            LogEvents.agentRunFeedbackReleaseDegraded,
            fields: {'run': LogValue.ref(LogRef.agentRun(runSyncId))},
            error: error,
            stackTrace: stackTrace,
          );
        }
      }
    }
  }

  static Future<void> confirmAndStop({
    required BuildContext context,
    required WidgetRef ref,
    required String runSyncId,
    Future<void> Function(String runSyncId)? onConfirmed,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final confirmed = await showAppDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        key: const ValueKey(ScenarioKeys.agentRunStopConfirmDialog),
        backgroundColor: context.chroma.surface,
        surfaceTintColor: Colors.transparent,
        title: Text(l10n.agentChatRunCancelSemantic),
        content: Text(l10n.agentRunStopConfirmBody),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: Text(l10n.cancel),
          ),
          FilledButton(
            style: AppButtonStyles.danger(context.chroma),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: Text(l10n.agenticChatsEndRun),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    try {
      final callback = onConfirmed;
      if (callback != null) {
        await callback(runSyncId);
      } else {
        await ref.read(agentRunLifecycleActionsProvider).cancelRun(runSyncId);
      }
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.agentRunCancellationFailed,
        fields: {'run': LogValue.ref(LogRef.agentRun(runSyncId))},
        error: error,
        stackTrace: stackTrace,
      );
      if (!context.mounted) return;
      AppFeedback.error(context, l10n.agentChatRunCancelFailed);
    }
  }

  static Future<void> extend({
    required BuildContext context,
    required WidgetRef ref,
    required String runSyncId,
  }) async {
    final l10n = AppLocalizations.of(context)!;
    final extended = await ref
        .read(agentRunLifecycleActionsProvider)
        .extendRunIterations(runSyncId);
    if (!extended || !context.mounted) return;
    AppFeedback.success(context, l10n.agentRunExtendedSnackbar);
  }
}

class AgentRunSteerSheet extends StatefulWidget {
  const AgentRunSteerSheet({super.key});

  @override
  State<AgentRunSteerSheet> createState() => _AgentRunSteerSheetState();
}

class _AgentRunSteerSheetState extends State<AgentRunSteerSheet> {
  final _controller = TextEditingController();

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      key: const ValueKey(ScenarioKeys.agentRunSteerSheet),
      padding: EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l + MediaQuery.viewInsetsOf(context).bottom,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(
            l10n.agenticChatsStopTitle,
            style: Theme.of(context).textTheme.titleLarge?.copyWith(
              color: context.chroma.textPrimary,
              fontWeight: FontWeight.w700,
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          Semantics(
            textField: true,
            label: l10n.agenticChatsStopTitle,
            hint: l10n.agenticChatsStopHint,
            child: TextField(
              controller: _controller,
              autofocus: true,
              minLines: 3,
              maxLines: 6,
              decoration: InputDecoration(hintText: l10n.agenticChatsStopHint),
            ),
          ),
          const SizedBox(height: AppSpacing.m),
          FilledButton(
            key: const ValueKey(ScenarioKeys.agentRunSteerSendButton),
            onPressed: () {
              final feedback = _controller.text.trim();
              if (feedback.isEmpty) return;
              Navigator.pop(context, feedback);
            },
            child: Text(l10n.agentRunSteerSend),
          ),
          TextButton(
            key: const ValueKey(ScenarioKeys.agentRunSteerResumeButton),
            onPressed: () => Navigator.pop(context, ''),
            child: Text(l10n.agentRunSteerResume),
          ),
        ],
      ),
    );
  }
}
