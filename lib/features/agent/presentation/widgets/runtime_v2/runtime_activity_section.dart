// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_riverpod/legacy.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/page_transitions.dart';
import '../../../../settings/presentation/screens/settings_screen.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/local_data/local_data_identity.dart';
import '../../../../../services/logging/app_logger.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../services/logging/log_fields.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../../../shared/widgets/app_feedback.dart';
import '../../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../data/providers/agent_run_state_provider.dart';
import '../../../data/providers/agent_child_permission_provider.dart';
import '../../../data/repositories/agent_run_repository.dart';
import '../../../data/providers/agent_runtime_provider.dart';
import '../../../data/runtime/agent_runtime_api.dart';
import '../../../../chat/presentation/controllers/chat_scroll_controller.dart';
import '../../../../settings/data/providers/ai_transfer_review_provider.dart';
import '../../../../settings/presentation/widgets/privacy/ai_transfer_review.dart';
import '../../../domain/runtime/learning_receipt.dart';
import '../../../domain/runtime/runtime_run_visibility.dart';
import '../../../domain/runtime/session_message.dart';
import '../agent_run_timeline.dart';
import '../browser_live/agent_browser_live_dot.dart';
import '../browser_live/agent_browser_live_tile.dart';
import '../run_timeline/agent_question_row.dart';
import 'runtime_activity_feed.dart';
import 'runtime_activity_keys.dart';
import 'runtime_activity_labels.dart';
import 'runtime_activity_rows.dart';
import 'runtime_learning_receipts.dart';
import 'runtime_turn_phase.dart';
import 'runtime_budget_stop.dart';
import 'runtime_child_permissions.dart';

/// Rows the chat shows before "Show earlier steps"; the latest work matters
/// most while scrolling a conversation.
const _inlineTailCount = 6;

/// Longest activity list rendered inline in the chat. Longer turns open the
/// detail sheet, whose list is lazy.
const _inlineMaxCount = 60;

final _runtimeActivityExpandedProvider = StateProvider.family<bool?, String>(
  (ref, runSyncId) => null,
);

final _runtimeActivityShowAllProvider = StateProvider.family<bool, String>(
  (ref, runSyncId) => false,
);

/// Session rows of one run, or none when the run has no conversation.
List<SessionMessage> _rowsFor(WidgetRef ref, int? conversationId, int runId) {
  if (conversationId == null) return const [];
  return ref
          .watch(
            sessionRunMessagesProvider((
              conversationId: conversationId,
              runId: runId,
            )),
          )
          .value ??
      const [];
}

/// Builds the activity feed of one v2 run from its session rows and the live
/// turn state.
RuntimeActivityFeed watchRuntimeActivityFeed(
  WidgetRef ref,
  AgentRunTimelineState state,
  RuntimeTurnStatus status,
) {
  final run = state.run;
  if (run == null) return RuntimeActivityFeed.empty;
  final conversationId = run.conversationId;
  final turn = conversationId == null
      ? null
      : ref.watch(runtimeTurnStateProvider(conversationId)).value;
  final live = turn != null && turn.active && turn.runId == run.id;
  return RuntimeActivityFeed.build(
    _rowsFor(ref, conversationId, run.id),
    runActive: status.isActive,
    waitingForUser: status.phase == RuntimeTurnPhase.waitingForUser,
    liveServerQueries: live ? turn.serverToolQueries : const [],
  );
}

/// Learning receipts written for one turn.
List<LearningReceipt> watchRuntimeTurnReceipts(
  WidgetRef ref,
  int? conversationId,
  int runId,
) {
  if (conversationId == null) return const [];
  final receipts =
      ref.watch(runtimeLearningReceiptsProvider(conversationId)).value ??
      const <LearningReceipt>[];
  return [
    for (final receipt in receipts)
      if (receipt.turnRunId == runId) receipt,
  ];
}

/// The streamed answer of a live v2 turn, without the interim text the model
/// wrote before calling tools (that text already shows as activity).
///
/// The facade resets text at each model-call boundary. Persisted rows can
/// identify interim text during tool execution, but cannot identify prefixes
/// to remove from a later call, which may legitimately repeat that text.
String? runtimeStreamingAnswer(
  RuntimeTurnState? turn,
  List<SessionMessage> rows, {
  required int runId,
}) {
  if (turn == null || !turn.active || turn.runId != runId) return null;
  final text = turn.streamingText ?? '';
  if (turn.activeToolNames.isNotEmpty &&
      rows.any(
        (row) => row.turnRunId == runId && row.hasToolCalls && row.text == text,
      )) {
    return null;
  }
  final trimmed = text.trim();
  return trimmed.isEmpty ? null : trimmed;
}

/// Streamed answer text of a live v2 run for the message bubble.
final runtimeStreamingAnswerProvider = Provider.autoDispose
    .family<String?, ({int conversationId, int runId})>((ref, key) {
      final turn = ref
          .watch(runtimeTurnStateProvider(key.conversationId))
          .value;
      if (turn == null || !turn.active || turn.runId != key.runId) return null;
      final rows =
          ref
              .watch(
                sessionRunMessagesProvider((
                  conversationId: key.conversationId,
                  runId: key.runId,
                )),
              )
              .value ??
          const <SessionMessage>[];
      return runtimeStreamingAnswer(turn, rows, runId: key.runId);
    });

/// The chat-first activity of one v2 turn: a status line, compact tool rows,
/// the existing approval/question/browser rows, the live browser tile,
/// honest end states and learning receipts.
class RuntimeActivitySection extends ConsumerStatefulWidget {
  /// Creates the section.
  const RuntimeActivitySection({
    super.key,
    required this.state,
    this.onOpenDetails,
    this.showBudgetStop = true,
  });

  /// The run as the chat card watches it (status, permissions, drafts).
  final AgentRunTimelineState state;

  /// False when the transcript places the stop footer after the answer.
  final bool showBudgetStop;

  /// Opens the full run detail sheet.
  final VoidCallback? onOpenDetails;

  @override
  ConsumerState<RuntimeActivitySection> createState() =>
      _RuntimeActivitySectionState();
}

class _RuntimeActivitySectionState
    extends ConsumerState<RuntimeActivitySection> {
  String? _lastRevealKey;

  AgentRunTimelineState get state => widget.state;
  VoidCallback? get onOpenDetails => widget.onOpenDetails;

  /// Brings a new approval, draft, question or recovery row into view once
  /// per request, like the legacy run card: a decision the user cannot see
  /// would leave the turn silently parked.
  void _maybeReveal(bool waiting, List<AgentRunTimelineState> children) {
    if (!waiting) {
      _lastRevealKey = null;
      return;
    }
    final key = [
      for (final request in state.permissionState.pendingRequests)
        request.requestKey,
      for (final draft in state.visibleExternalActionDrafts) draft.id,
      if (state.browserRecoveryNeeded) 'browser',
      for (final child in children)
        for (final request in child.permissionState.pendingRequests)
          '${child.syncId}:${request.requestKey}:${request.requestedAt}',
    ].join(',');
    if (key == _lastRevealKey) return;
    _lastRevealKey = key;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      // A reader who scrolled away keeps their place; the turn's waiting
      // line at the bottom of the chat leads back to this card.
      if (!mounted || chatReaderScrolledAway(context)) return;
      Scrollable.ensureVisible(
        context,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        duration: AppMotion.accessible(context, AppMotion.standard),
        curve: AppMotion.easeOut,
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final run = state.run;
    if (run == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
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
    final active = status.isActive;
    final hasAttention =
        (active &&
            (children.isNotEmpty ||
                state.permissionState.pendingRequests.isNotEmpty ||
                state.visibleExternalActionDrafts.isNotEmpty ||
                state.browserRecoveryNeeded)) ||
        state.unansweredEmailSends.isNotEmpty ||
        state.connectorAuthRecovery != null;
    final showsBanner = switch (status.phase) {
      RuntimeTurnPhase.failed ||
      RuntimeTurnPhase.interrupted ||
      RuntimeTurnPhase.iterationCapSummary => true,
      RuntimeTurnPhase.timeCapSummary ||
      RuntimeTurnPhase.timeCapNoSummary => widget.showBudgetStop,
      RuntimeTurnPhase.iterationCapNoSummary => !feed.isEmpty,
      _ => false,
    };
    // A plain answer (no tools, nothing to decide) gets no activity chrome
    // once it is done, nor while its text is already streaming in: the
    // answer is the whole story.
    final conversationId = run.conversationId;
    final answering =
        active &&
        conversationId != null &&
        ref.watch(
              runtimeStreamingAnswerProvider((
                conversationId: conversationId,
                runId: run.id,
              )),
            ) !=
            null;
    if (status.phase != RuntimeTurnPhase.waitingForUser &&
        (!active || answering) &&
        feed.isEmpty &&
        receipts.isEmpty &&
        !hasAttention &&
        !showsBanner) {
      return const SizedBox.shrink();
    }
    _maybeReveal(status.phase == RuntimeTurnPhase.waitingForUser, children);
    final expanded =
        ref.watch(_runtimeActivityExpandedProvider(state.syncId)) ?? active;
    final showAll = ref.watch(_runtimeActivityShowAllProvider(state.syncId));
    final header = _headerLabel(l10n, status, feed);
    final hasRows = !feed.isEmpty;

    return Semantics(
      key: const ValueKey(RuntimeActivityKeys.section),
      container: true,
      child: Padding(
        padding: const EdgeInsets.only(bottom: AppSpacing.s),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (hasRows || active)
              _Header(
                status: status,
                label: header,
                expandable: hasRows,
                expanded: expanded && hasRows,
                onToggle: () =>
                    ref
                            .read(
                              _runtimeActivityExpandedProvider(
                                state.syncId,
                              ).notifier,
                            )
                            .state =
                        !expanded,
                onOpenDetails: onOpenDetails,
              ),
            RuntimeReveal(
              duration: AppMotion.med,
              child: expanded && hasRows
                  ? _ActivityPanel(
                      feed: feed,
                      showAll: showAll,
                      onShowAll: feed.items.length > _inlineMaxCount
                          ? onOpenDetails
                          : () =>
                                ref
                                        .read(
                                          _runtimeActivityShowAllProvider(
                                            state.syncId,
                                          ).notifier,
                                        )
                                        .state =
                                    true,
                    )
                  : const SizedBox(width: double.infinity),
            ),
            if (active) ...[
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
            AgentBrowserLiveTile(state: state),
            if (status.isBudgetStop && widget.showBudgetStop)
              RuntimeBudgetStop(
                status: status,
                conversationId: run.conversationId,
              ),
            if (showsBanner && !status.isBudgetStop)
              _StateBanner(
                status: status,
                conversationId: run.conversationId,
                runSyncId: run.syncId,
                runMetadata: ref
                    .read(agentRunRepositoryProvider)
                    .decodeMetadata(run.metadata),
              ),
            if (receipts.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: AppSpacing.xs),
                child: RuntimeLearningReceiptRows(receipts: receipts),
              ),
          ],
        ),
      ),
    );
  }

  String _headerLabel(
    AppLocalizations l10n,
    RuntimeTurnStatus status,
    RuntimeActivityFeed feed,
  ) {
    final run = state.run!;
    switch (status.phase) {
      case RuntimeTurnPhase.working:
        final current = feed.currentTool;
        if (current != null) return runtimeToolActivityTitle(l10n, current);
        final last = feed.items.isEmpty ? null : feed.items.last;
        if (last is RuntimeSearchActivityItem && last.live) {
          return runtimeSearchTitle(l10n, last);
        }
        return feed.isEmpty ? l10n.thinking : l10n.agentActivityWorkingGeneric;
      case RuntimeTurnPhase.stopping:
        return l10n.agentRunCancelling;
      case RuntimeTurnPhase.waitingForUser:
        return runtimeUserWaitLabel(l10n, status.waitKind);
      case RuntimeTurnPhase.completed ||
          RuntimeTurnPhase.iterationCapSummary ||
          RuntimeTurnPhase.iterationCapNoSummary ||
          RuntimeTurnPhase.timeCapSummary ||
          RuntimeTurnPhase.timeCapNoSummary ||
          RuntimeTurnPhase.failed ||
          RuntimeTurnPhase.interrupted:
        return runtimeWorkedForLabel(
          l10n,
          elapsed: (run.completedAt ?? run.updatedAt).difference(run.createdAt),
          steps: feed.stepCount,
        );
      case RuntimeTurnPhase.cancelled:
        final worked = runtimeWorkedForLabel(
          l10n,
          elapsed: (run.completedAt ?? run.updatedAt).difference(run.createdAt),
          steps: feed.stepCount,
        );
        return worked;
    }
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.status,
    required this.label,
    required this.expandable,
    required this.expanded,
    required this.onToggle,
    this.onOpenDetails,
  });

  final RuntimeTurnStatus status;
  final String label;
  final bool expandable;
  final bool expanded;
  final VoidCallback onToggle;
  final VoidCallback? onOpenDetails;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final (Widget glyph, Color color) = switch (status.phase) {
      RuntimeTurnPhase.working || RuntimeTurnPhase.stopping => (
        AgentBrowserLiveDot(color: chroma.accent, active: true, size: 6),
        chroma.textSecondary,
      ),
      RuntimeTurnPhase.waitingForUser => (
        Icon(AppIcons.hourglass, size: 15, color: chroma.warning),
        chroma.textPrimary,
      ),
      RuntimeTurnPhase.completed => (
        Icon(AppIcons.checkCircleOutline, size: 15, color: chroma.textTertiary),
        chroma.textTertiary,
      ),
      RuntimeTurnPhase.timeCapSummary || RuntimeTurnPhase.timeCapNoSummary => (
        Icon(AppIcons.schedule, size: 15, color: chroma.warning),
        chroma.textTertiary,
      ),
      RuntimeTurnPhase.iterationCapSummary ||
      RuntimeTurnPhase.iterationCapNoSummary => (
        Icon(AppIcons.warningAmberOutlined, size: 15, color: chroma.warning),
        chroma.textTertiary,
      ),
      RuntimeTurnPhase.cancelled => (
        Icon(AppIcons.schedule, size: 15, color: chroma.textTertiary),
        chroma.textTertiary,
      ),
      RuntimeTurnPhase.interrupted => (
        Icon(AppIcons.pause, size: 15, color: chroma.warning),
        chroma.textTertiary,
      ),
      RuntimeTurnPhase.failed => (
        Icon(AppIcons.errorOutline, size: 15, color: chroma.danger),
        chroma.textTertiary,
      ),
    };
    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: Row(
        children: [
          SizedBox(width: 20, child: Center(child: glyph)),
          const SizedBox(width: AppSpacing.s),
          Flexible(
            child: Text(
              label,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.controlValue.copyWith(
                color: color,
                fontWeight: status.isActive ? FontWeight.w500 : null,
              ),
            ),
          ),
          if (expandable) ...[
            const SizedBox(width: AppSpacing.xs),
            Icon(
              expanded ? AppIcons.expandLess : AppIcons.expandMore,
              size: 16,
              color: chroma.textTertiary,
            ),
          ],
        ],
      ),
    );
    return Row(
      children: [
        Expanded(
          child: Semantics(
            key: const ValueKey(RuntimeActivityKeys.header),
            button: expandable,
            expanded: expandable ? expanded : null,
            liveRegion: status.isActive,
            label: label,
            hint: !expandable
                ? null
                : expanded
                ? l10n.agentRunPaneCollapse
                : l10n.agentRunPaneExpand,
            excludeSemantics: true,
            child: expandable
                ? InkWell(
                    onTap: onToggle,
                    borderRadius: AppRadius.rS,
                    child: row,
                  )
                : row,
          ),
        ),
        if (onOpenDetails != null)
          Semantics(
            key: const ValueKey(RuntimeActivityKeys.openDetails),
            button: true,
            label: l10n.agentChatRunOpenSemantic,
            excludeSemantics: true,
            child: SizedBox.square(
              dimension: 44,
              child: IconButton(
                tooltip: l10n.agentChatRunOpenSemantic,
                onPressed: onOpenDetails,
                icon: const Icon(AppIcons.openInFull, size: 15),
                color: chroma.textTertiary,
                padding: EdgeInsets.zero,
              ),
            ),
          ),
      ],
    );
  }
}

class _ActivityPanel extends StatelessWidget {
  const _ActivityPanel({
    required this.feed,
    required this.showAll,
    required this.onShowAll,
  });

  final RuntimeActivityFeed feed;
  final bool showAll;
  final VoidCallback? onShowAll;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final items = feed.items;
    final truncated =
        (!showAll || items.length > _inlineMaxCount) &&
        items.length > _inlineTailCount;
    final visible = truncated
        ? items.sublist(items.length - _inlineTailCount)
        : items;
    final hidden = items.length - visible.length;
    return Container(
      margin: const EdgeInsets.only(top: AppSpacing.xs),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.s,
        AppSpacing.xs,
        AppSpacing.xs,
        AppSpacing.xs,
      ),
      decoration: BoxDecoration(
        color: chroma.surface,
        borderRadius: AppRadius.rM,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (feed.plan.isNotEmpty) RuntimePlanChecklist(todos: feed.plan),
          if (hidden > 0 && onShowAll != null)
            Align(
              alignment: AlignmentDirectional.centerStart,
              child: TextButton(
                key: const ValueKey(RuntimeActivityKeys.showAll),
                onPressed: onShowAll,
                style: TextButton.styleFrom(
                  minimumSize: const Size(0, 44),
                  foregroundColor: chroma.accentInk,
                  textStyle: AppTypography.compactLabel,
                ),
                child: Text(l10n.runtimeActivityShowEarlier(hidden)),
              ),
            ),
          RuntimeActivityList(items: visible),
        ],
      ),
    );
  }
}

class _StateBanner extends ConsumerStatefulWidget {
  const _StateBanner({
    required this.status,
    required this.conversationId,
    required this.runSyncId,
    required this.runMetadata,
  });

  final RuntimeTurnStatus status;
  final int? conversationId;
  final String? runSyncId;
  final Map<String, dynamic> runMetadata;

  @override
  ConsumerState<_StateBanner> createState() => _StateBannerState();
}

class _StateBannerState extends ConsumerState<_StateBanner> {
  bool _resuming = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final conversationId = widget.conversationId;
    final interrupted = widget.status.phase == RuntimeTurnPhase.interrupted;
    final resumable =
        interrupted &&
        conversationId != null &&
        widget.runSyncId != null &&
        ref.watch(runtimeResumableRunSyncIdProvider(conversationId)).value ==
            widget.runSyncId;
    final (
      IconData icon,
      String title,
      String body,
    ) = switch (widget.status.phase) {
      RuntimeTurnPhase.interrupted => (
        AppIcons.pause,
        l10n.agentRunInterrupted,
        resumable
            ? l10n.runtimeActivityInterruptedResumable
            : l10n.agentRuntimeTurnInterrupted,
      ),
      RuntimeTurnPhase.timeCapSummary => (
        AppIcons.schedule,
        l10n.agentChatRunStatusCompleted,
        l10n.runtimeActivityTimeCapSummary,
      ),
      RuntimeTurnPhase.timeCapNoSummary => (
        AppIcons.schedule,
        l10n.runtimeActivityStatusStopped,
        l10n.agentRuntimeTimeCapNoSummary,
      ),
      RuntimeTurnPhase.iterationCapSummary => (
        AppIcons.warningAmberOutlined,
        l10n.agentChatRunStatusCompleted,
        l10n.runtimeActivityIterationCapSummary,
      ),
      RuntimeTurnPhase.iterationCapNoSummary => (
        AppIcons.warningAmberOutlined,
        l10n.agentChatRunStatusFailed,
        l10n.agentRuntimeIterationCapNoSummary,
      ),
      _ => (
        AppIcons.errorOutline,
        l10n.agentChatRunStatusFailed,
        widget.runMetadata['failureCategory'] == 'network' &&
                widget.status.failureReason != RuntimeFailureReason.auth
            ? l10n.agentFailureCategoryNetwork
            : runtimeFailureExplanation(l10n, widget.status.failureReason),
      ),
    };
    return Semantics(
      key: const ValueKey(RuntimeActivityKeys.banner),
      container: true,
      liveRegion: true,
      label: '$title. $body',
      child: StateCard(
        icon: icon,
        tone: widget.status.phase == RuntimeTurnPhase.failed
            ? StateCardTone.danger
            : StateCardTone.warn,
        title: title,
        subtitle: body,
        margin: const EdgeInsetsDirectional.only(top: AppSpacing.xs),
        // The free-tier refusal also points to adding one's own key.
        trailing:
            const {
              RuntimeFailureReason.auth,
              RuntimeFailureReason.freeTierAppVerification,
            }.contains(widget.status.failureReason)
            ? IconButton(
                tooltip: l10n.openApiKeys,
                onPressed: () => Navigator.of(context).push(
                  platformPageRoute(builder: (_) => const SettingsScreen()),
                ),
                icon: const Icon(AppIcons.settings),
              )
            : resumable
            ? Semantics(
                button: true,
                enabled: !_resuming,
                label: l10n.runtimeActivityResume,
                excludeSemantics: true,
                child: FilledButton.icon(
                  key: const ValueKey(RuntimeActivityKeys.resume),
                  onPressed: _resuming ? null : () => _resume(conversationId),
                  icon: const Icon(AppIcons.playArrow, size: 15),
                  label: Text(l10n.runtimeActivityResume),
                  style: FilledButton.styleFrom(
                    backgroundColor: context.chroma.accent,
                    foregroundColor: context.chroma.onAccent,
                    minimumSize: const Size(0, 44),
                    padding: const EdgeInsets.symmetric(
                      horizontal: AppSpacing.m,
                    ),
                  ),
                ),
              )
            : null,
      ),
    );
  }

  Future<void> _resume(int conversationId) async {
    final facade = ref.read(agentRuntimeFacadeProvider);
    final identity = ref.read(localDataIdentityProvider);
    final runSyncId = widget.runSyncId;
    final container = ProviderScope.containerOf(context, listen: false);
    final transferOperation = tryCaptureAiTransferOperation(
      container,
      expectedIdentity: identity,
    );
    if (container.read(aiTransferConsentApplePlatformProvider)) {
      final provider = widget.runMetadata['modelProvider'];
      final modelId = widget.runMetadata['modelId'];
      if (provider is! String || modelId is! String) {
        AppFeedback.error(
          context,
          AppLocalizations.of(context)!.runtimeActivityResumeFailed,
        );
        return;
      }
      final allowed = await reviewAiTransfers(
        context,
        container,
        [
          AiTransferReviewRequest(
            modelKey: '$provider:$modelId',
            purpose: AiTransferPurpose.agent,
            data: Set.of(AiTransferData.values),
            zdr: widget.runMetadata['zdrEnabled'] == true,
          ),
        ],
        callerIsCurrent: () =>
            mounted &&
            widget.runSyncId == runSyncId &&
            container.read(localDataIdentityProvider) == identity &&
            isAiTransferOperationCurrent(container, transferOperation),
      );
      if (!allowed || !mounted) return;
    }
    final result = await runGuardedAction<RuntimeSendResult>(
      context,
      event: LogEvents.agentRuntimeActivityResumeFailed,
      setBusy: (busy) {
        if (mounted) setState(() => _resuming = busy);
      },
      failureMessage: (l10n) => l10n.runtimeActivityResumeFailed,
      action: () => facade.resumeInterrupted(
        conversationId,
        identity: identity,
        transferOperation: transferOperation,
      ),
    );
    if (result == null || !mounted) return;
    ref.invalidate(runtimeResumableRunSyncIdProvider(conversationId));
    if (result.status == RuntimeSendStatus.started) return;
    // The facade refused (consent, budget, missing model): say so instead of
    // leaving a Resume button that silently did nothing.
    AppLogger.instance.event(
      LogEvents.agentRuntimeActivityResumeBlocked,
      fields: {'status': LogValue.token(result.status.name)},
    );
    AppFeedback.error(
      context,
      AppLocalizations.of(context)!.runtimeActivityResumeFailed,
    );
  }
}

/// Whether the chat card should render this run with the v2 activity UI.
bool isRuntimeV2Timeline(AgentRunTimelineState state) =>
    state.run?.runType == runtimeV2LiveRunType;
