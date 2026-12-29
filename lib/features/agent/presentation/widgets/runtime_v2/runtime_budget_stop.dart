// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../data/providers/agent_run_state_provider.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import 'runtime_turn_phase.dart';

/// Connects a run's Continue action to the current chat's normal sender.
class RuntimeContinuationScope extends InheritedWidget {
  /// The callback must recheck chat and input ownership before sending.
  const RuntimeContinuationScope({
    super.key,
    required this.send,
    required super.child,
  });

  /// Sends a user turn in the identified chat and reports admission.
  final Future<bool> Function(int conversationId, String text) send;

  /// The nearest chat sender, if this surface lives inside a chat.
  static RuntimeContinuationScope? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<RuntimeContinuationScope>();

  @override
  bool updateShouldNotify(RuntimeContinuationScope oldWidget) =>
      send != oldWidget.send;
}

/// Honest stop copy and a continuation through the same composer as a new turn.
class RuntimeBudgetStop extends StatefulWidget {
  /// Creates the footer; non-budget outcomes render nothing.
  const RuntimeBudgetStop({
    super.key,
    required this.status,
    required this.conversationId,
  });

  /// The persisted terminal outcome.
  final RuntimeTurnStatus status;

  /// The chat to continue, never a global or currently selected chat id.
  final int? conversationId;

  @override
  State<RuntimeBudgetStop> createState() => _RuntimeBudgetStopState();
}

class _RuntimeBudgetStopState extends State<RuntimeBudgetStop> {
  bool _sending = false;

  @override
  Widget build(BuildContext context) {
    if (!widget.status.isBudgetStop) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final sender = RuntimeContinuationScope.of(context);
    final conversationId = widget.conversationId;
    return Semantics(
      container: true,
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              widget.status.phase == RuntimeTurnPhase.timeCapNoSummary
                  ? l10n.agentRuntimeTimeCapNoSummary
                  : l10n.runtimeBudgetPartial,
              style: AppTypography.supporting.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
            if (sender != null && conversationId != null)
              TextButton(
                onPressed: _sending
                    ? null
                    : () async {
                        setState(() => _sending = true);
                        try {
                          // A slow save is still pending. Only the real sender
                          // settlement releases the duplicate-send guard.
                          await sender.send(
                            conversationId,
                            l10n.continueButton,
                          );
                        } catch (error) {
                          AppLogger.instance.event(
                            LogEvents.agentRuntimeActivityResumeFailed,
                            fields: {'causeType': LogValue.errorType(error)},
                          );
                          if (context.mounted) {
                            AppFeedback.error(context, l10n.failedToSend);
                          }
                        } finally {
                          if (mounted) setState(() => _sending = false);
                        }
                      },
                style: TextButton.styleFrom(minimumSize: const Size(0, 44)),
                child: Text(l10n.continueButton),
              ),
          ],
        ),
      ),
    );
  }
}

/// Projects a saved run's stop after its answer in the chat transcript.
class RuntimeBudgetStopFooter extends ConsumerWidget {
  /// Creates a footer for the exact run attached to an assistant message.
  const RuntimeBudgetStopFooter({super.key, required this.runSyncId});

  /// The persisted run linked by the message, including after app restart.
  final String runSyncId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final state = ref.watch(agentRunTimelineProvider(runSyncId)).value;
    if (state == null) return const SizedBox.shrink();
    return RuntimeBudgetStop(
      status: RuntimeTurnStatus.fromTimeline(state),
      conversationId: state.run?.conversationId,
    );
  }
}
