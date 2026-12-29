// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../../chat/presentation/widgets/lightweight_markdown.dart';
import '../../../../chat/presentation/widgets/message_link_opener.dart';
import '../../../../../shared/widgets/capability_tag.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../data/providers/agent_child_permission_provider.dart';
import '../agent_run_timeline.dart';
import '../agent_log_export_dialog.dart';
import '../workspace_run_revisions.dart';
import '../agent_workbench_surface.dart';
import '../run_timeline/agent_question_row.dart';
import 'runtime_activity_keys.dart';
import 'runtime_activity_labels.dart';
import 'runtime_activity_rows.dart';
import 'runtime_activity_section.dart';
import 'runtime_learning_receipts.dart';
import 'runtime_turn_phase.dart';
import 'runtime_run_problems.dart';
import 'runtime_budget_stop.dart';
import 'runtime_child_permissions.dart';

/// The run detail sheet body for a v2 turn (§5.4): vitals, the plan, every
/// activity row with details, the approval rows, the answer and receipts.
///
/// There is no "N/40 steps" budget and no "add 10 steps": v2 turns run to the
/// iteration cap and stop on the user's Stop.
class RuntimeRunDetailBody extends ConsumerWidget {
  /// Creates the body for the run with [runSyncId].
  const RuntimeRunDetailBody({super.key, required this.runSyncId});

  /// Sync id of the v2 run.
  final String runSyncId;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final timeline = ref.watch(agentRunTimelineProvider(runSyncId));
    final state = timeline.value;
    final run = state?.run;
    if (state == null || run == null) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.m),
        child: Text(
          timeline.hasError
              ? l10n.agentRunTimelineError
              : l10n.agentRunTimelineLoading,
          style: AppTypography.supporting.copyWith(
            color: context.chroma.textTertiary,
          ),
        ),
      );
    }
    final children = RuntimeTurnStatus.fromTimeline(state).isActive
        ? ref.watch(agentChildPermissionProvider(state.syncId)).value ??
              const <AgentRunTimelineState>[]
        : const <AgentRunTimelineState>[];
    final status = RuntimeTurnStatus.fromTimeline(
      state,
      waitingForChild: children.isNotEmpty,
      childWaitKind: children.isEmpty
          ? null
          : RuntimeTurnStatus.fromTimeline(children.first).waitKind,
    );
    final feed = watchRuntimeActivityFeed(ref, state, status);
    final receipts = watchRuntimeTurnReceipts(ref, run.conversationId, run.id);
    final chroma = context.chroma;
    final result = run.resultMarkdown?.trim();
    return Semantics(
      key: const ValueKey(RuntimeActivityKeys.detail),
      container: true,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _Vitals(state: state),
          OutlinedButton.icon(
            icon: const Icon(AppIcons.download),
            label: Text(l10n.agentLogExportRun),
            style: OutlinedButton.styleFrom(minimumSize: const Size(0, 44)),
            onPressed: () => showAgentLogExportDialog(context, runId: run.id),
          ),
          WorkspaceRunRevisionsButton(
            runId: run.id,
            runSyncId: run.syncId ?? run.id.toString(),
          ),
          const SizedBox(height: AppSpacing.s),
          if (status.isActive) ...[
            for (final request in state.permissionState.pendingRequests)
              if (request.capabilityName != 'agent_ask_user')
                AgentPermissionRequestRow(
                  runId: run.id,
                  request: request,
                  conversationId: run.conversationId,
                  onDecision: runtimeDelegatedPermissionDecision(
                    ref,
                    run,
                    request,
                  ),
                ),
            AgentQuestionRow(run: run),
            if (state.browserRecoveryNeeded && state.browserRecovery != null)
              AgentBrowserRecoveryCard(
                runSyncId: state.syncId,
                recovery: state.browserRecovery!,
                runId: run.id,
              ),
            for (final draft in state.visibleExternalActionDrafts)
              AgentExternalActionDraftRow(runId: run.id, draft: draft),
            if (children.isNotEmpty)
              RuntimeChildPermissions(children: children),
          ] else
            for (final draft in state.unansweredEmailSends)
              AgentUnansweredEmailSendCard(runId: run.id, draft: draft),
          if (state.connectorAuthRecovery != null)
            AgentConnectorAuthRecoveryCard(
              recovery: state.connectorAuthRecovery!,
            ),
          if (feed.plan.isNotEmpty) RuntimePlanChecklist(todos: feed.plan),
          if (feed.items.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
              child: Text(
                l10n.agentRunNoSteps,
                style: AppTypography.supporting.copyWith(
                  color: chroma.textTertiary,
                ),
              ),
            )
          else
            RuntimeActivityList(items: feed.items),
          RuntimeRunProblems(
            runId: run.syncId ?? run.id.toString(),
            revision: run.updatedAt.microsecondsSinceEpoch,
            active: status.isActive,
          ),
          if (status.phase != RuntimeTurnPhase.completed &&
              !status.isActive &&
              !status.isBudgetStop)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.s),
              child: Text(
                switch (status.phase) {
                  RuntimeTurnPhase.failed => runtimeFailureExplanationFor(
                    l10n,
                    status,
                  ),
                  RuntimeTurnPhase.timeCapSummary =>
                    l10n.runtimeActivityTimeCapSummary,
                  RuntimeTurnPhase.timeCapNoSummary =>
                    l10n.agentRuntimeTimeCapNoSummary,
                  RuntimeTurnPhase.iterationCapSummary =>
                    l10n.runtimeActivityIterationCapSummary,
                  RuntimeTurnPhase.iterationCapNoSummary =>
                    l10n.agentRuntimeIterationCapNoSummary,
                  RuntimeTurnPhase.interrupted =>
                    l10n.agentRuntimeTurnInterrupted,
                  _ => l10n.agentRuntimeTurnCancelled,
                },
                style: AppTypography.supporting.copyWith(
                  color: chroma.textSecondary,
                ),
              ),
            ),
          if (result != null && result.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.m),
            AgentWorkbenchSectionLabel(
              label: l10n.agentRunFinalResult,
              icon: AppIcons.descriptionOutlined,
            ),
            const SizedBox(height: AppSpacing.xs),
            LightweightMarkdown(
              content: Utf16Sanitizer.prepareForTextLayout(result),
              onLinkTap: (url, _) {
                final conversationId = run.conversationId;
                if (conversationId == null) {
                  openMessageLink(url);
                } else {
                  openConversationMessageLink(
                    url,
                    context: context,
                    ref: ref,
                    conversationId: conversationId,
                  );
                }
              },
              style: AppTypography.controlValue.copyWith(
                color: chroma.textPrimary,
                height: 1.5,
              ),
            ),
          ],
          RuntimeBudgetStop(status: status, conversationId: run.conversationId),
          if (receipts.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.m),
            RuntimeLearningReceiptRows(receipts: receipts),
          ],
        ],
      ),
    );
  }
}

/// Failure sentence for the detail sheet.
String runtimeFailureExplanationFor(
  AppLocalizations l10n,
  RuntimeTurnStatus status,
) => runtimeFailureExplanation(l10n, status.failureReason);

class _Vitals extends StatelessWidget {
  const _Vitals({required this.state});

  final AgentRunTimelineState state;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final run = state.run!;
    final end = run.completedAt ?? run.updatedAt;
    final usage = state.usage;
    final parts = <String>[
      l10n.agentRunDurationLabel(
        runtimeActivityDuration(l10n, end.difference(run.createdAt)),
      ),
      if (usage.hasTokens) l10n.agentRunPaneTokens(usage.totalTokens),
      if (usage.hasCost) '${l10n.responseCost} ${_formatCost(usage.totalCost)}',
    ];
    return Semantics(
      key: const ValueKey(RuntimeActivityKeys.vitals),
      container: true,
      label: parts.join(', '),
      excludeSemantics: true,
      child: Wrap(
        spacing: AppSpacing.m,
        runSpacing: AppSpacing.xs,
        children: [for (final label in parts) CapabilityTag(label: label)],
      ),
    );
  }
}

// Matches the conversation tech-info sheet: provider costs are USD, and
// sub-cent turns need four decimals to be meaningful.
String _formatCost(double cost) =>
    '\$${cost.toStringAsFixed(cost < 0.01 ? 4 : 2)}';
