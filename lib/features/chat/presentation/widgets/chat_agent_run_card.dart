// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_event.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../agent/data/providers/agent_run_state_provider.dart';
import '../../../agent/domain/agent_live_trace.dart';
import '../../../agent/domain/agent_run_vitals.dart';
import '../../../agent/domain/agent_run_post_mortem.dart';
import '../../../agent/presentation/agent_l10n_helpers.dart';
import '../../../agent/presentation/widgets/agent_run_detail_sheet.dart';
import '../../../agent/presentation/widgets/agent_run_status_visuals.dart';
import '../../../agent/presentation/widgets/agent_run_controls.dart';
import '../../../agent/presentation/widgets/agent_run_post_mortem_card.dart';
import '../../../agent/presentation/widgets/agent_run_timeline.dart';
import '../../../agent/presentation/widgets/agent_workbench_surface.dart';
import '../../../agent/presentation/widgets/browser_live/agent_browser_live_tile.dart';
import '../../../agent/presentation/widgets/runtime_v2/runtime_activity_section.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '_pulse_halo.dart';

/// Presentation clock for deterministic run durations in visual tests.
final agentRunPresentationNowProvider = Provider<DateTime>(
  (ref) => DateTime.now(),
);

final _chatAgentRunExpandedProvider =
    NotifierProvider.family<_ChatAgentRunExpandedNotifier, bool?, String>(
      _ChatAgentRunExpandedNotifier.new,
    );

/// Expansion override for one run card; null follows its default.
class _ChatAgentRunExpandedNotifier extends Notifier<bool?> {
  _ChatAgentRunExpandedNotifier(String _);

  @override
  bool? build() => null;

  // Preserve the public StateProvider read/write contract for existing callers.
  @override
  bool? get state => super.state;

  @override
  set state(bool? value) => super.state = value;

  @override
  bool updateShouldNotify(bool? previous, bool? next) =>
      !identical(previous, next);
}

class ChatAgentRunCard extends ConsumerStatefulWidget {
  const ChatAgentRunCard({super.key, required this.runSyncId, this.onResume});

  final String runSyncId;
  final Future<void> Function(String parentRunSyncId, String task)? onResume;

  @override
  ConsumerState<ChatAgentRunCard> createState() => _ChatAgentRunCardState();
}

class _ChatAgentRunCardState extends ConsumerState<ChatAgentRunCard> {
  String? _lastAutoRevealKey;

  @override
  void didUpdateWidget(ChatAgentRunCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.runSyncId != widget.runSyncId) {
      _lastAutoRevealKey = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final timeline = ref.watch(agentRunTimelineProvider(widget.runSyncId));
    final l10n = AppLocalizations.of(context)!;
    return timeline.when(
      // Runtime v2 turns are chat-first: compact activity rows instead of
      // the workbench card (§5.4). Legacy runs render exactly as before.
      data: (state) => isRuntimeV2Timeline(state)
          ? RuntimeActivitySection(
              state: state,
              showBudgetStop: false,
              onOpenDetails: state.run == null
                  ? null
                  : () => _openRunDetailHandled(context, state),
            )
          : _buildInlineRun(context, state),
      loading: () => _buildStandaloneStatus(
        context,
        statement: _ActivityStatement(
          text: l10n.loading,
          icon: AppIcons.hourglass,
          active: true,
        ),
      ),
      error: (error, stack) {
        AppLogger.instance.event(
          LogEvents.agentRunTimelineLoadFailed,
          fields: asyncReadFailureFields(error),
          error: error,
          stackTrace: stack,
        );
        return _buildStandaloneStatus(
          context,
          statement: _ActivityStatement(
            text: l10n.agentChatRunMissing,
            icon: AppIcons.errorOutline,
          ),
        );
      },
    );
  }

  Widget _buildInlineRun(BuildContext context, AgentRunTimelineState state) {
    final l10n = AppLocalizations.of(context)!;
    final liveTrace = ref
        .watch(agentRunLiveTraceProvider(widget.runSyncId))
        .maybeWhen(
          data: (snapshot) => snapshot,
          orElse: () => AgentRunLiveTraceSnapshot.empty(widget.runSyncId),
        );
    final currentStatement =
        agentRunCurrentActivityLabel(l10n, state, liveTrace) ??
        _statusFallbackLabel(l10n, state);
    final storedExpansion = ref.watch(
      _chatAgentRunExpandedProvider(widget.runSyncId),
    );
    final terminal = _isTerminalStatus(state.status);
    final isExpanded = storedExpansion ?? !terminal;
    final vitals = state.run == null
        ? null
        : AgentRunVitals.fromRun(state.run!, state.steps);
    final elapsed = state.run == null
        ? null
        : ref
              .watch(agentRunPresentationNowProvider)
              .difference(state.run!.createdAt);
    final canExtend =
        state.canCancel &&
        vitals?.remainingToolIterations != null &&
        vitals!.remainingToolIterations! <= 2;
    final postMortem = state.run == null
        ? null
        : AgentRunPostMortem.fromRun(
            state.run!,
            state.steps,
            connectorRecoveryHandled: state.connectorAuthRecovery != null,
          );
    final hasAttentionRows =
        state.browserRecoveryNeeded ||
        state.connectorAuthRecovery != null ||
        state.permissionState.pendingRequests.isNotEmpty ||
        state.visibleExternalActionDrafts.isNotEmpty;
    // A run blocked on the user keeps the retained neutral surface but is
    // outlined in the attention tone (plus the "Needs you" status chip), so
    // it stays recognisable when scrolled past in a long chat.
    final needsYou = !terminal && agentRunNeedsUser(state);

    _maybeAutoReveal(state);

    return Semantics(
      key: const ValueKey(ScenarioKeys.chatAgentRunCard),
      container: true,
      liveRegion: state.canCancel || state.needsConfirmation,
      label: '${l10n.agentMode}. $currentStatement',
      child: AgentWorkbenchSurface(
        key: ValueKey(
          terminal
              ? 'agent-workbench-terminal'
              : needsYou
              ? 'agent-workbench-attention'
              : 'agent-workbench-live',
        ),
        tone: AgentWorkbenchTone.neutral,
        outlineTone: needsYou ? AgentWorkbenchTone.attention : null,
        emphasized: !terminal,
        margin: const EdgeInsets.only(bottom: AppSpacing.s),
        child: terminal
            ? Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  AgentRunOverview(
                    state: state,
                    compact: true,
                    showResourceActions: isExpanded,
                    progressOverride:
                        safeAgentPostMortemDetail(
                          state.safeMessage ?? state.run?.errorMessage,
                        ) ??
                        _terminalSummary(l10n, state),
                    elapsedOverride: elapsed,
                    headerActions: _TerminalRunActions(
                      isExpanded: isExpanded,
                      onOpen: state.run == null
                          ? null
                          : () => _openRunDetailHandled(context, state),
                      onToggleExpanded: () => _setExpanded(!isExpanded),
                    ),
                  ),
                  _TerminalAgentActivity(
                    recap: _terminalRecapLines(l10n, state),
                    postMortem: postMortem,
                    details: state.run?.errorMessage ?? state.safeMessage,
                    onRetryRequested: widget.onResume == null
                        ? null
                        : () => _requestRetryHandled(context),
                    onContinueMoreSteps: state.run == null
                        ? null
                        : () => _continueWithMoreStepsHandled(
                            context,
                            state.run!,
                          ),
                    actions: _terminalActions(context, state),
                  ),
                  if (isExpanded)
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: hasAttentionRows ? 240 : 320,
                      ),
                      child: AgentRunTimeline(
                        runSyncId: widget.runSyncId,
                        compact: true,
                        showFinalResult: false,
                        showLifecycleControls: false,
                        // Interactive rows render outside the bounded scroll
                        // region (below) so they can never be scrolled away.
                        showPermissionControls: false,
                        showPostMortem: false,
                        showOverview: false,
                        followTail: false,
                        onOpenChildRun: (syncId) =>
                            _openChildRunHandled(context, syncId),
                      ),
                    ),
                  // A connector-auth failure stays actionable after the run
                  // ends: the card deep-links to connector settings and hides
                  // itself once access is granted.
                  if (state.connectorAuthRecovery != null)
                    AgentConnectorAuthRecoveryCard(
                      recovery: state.connectorAuthRecovery!,
                    ),
                ],
              )
            : Padding(
                padding: const EdgeInsets.only(bottom: AppSpacing.xs),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Semantics(
                      key: const ValueKey(ScenarioKeys.chatAgentRunChip),
                      container: true,
                      liveRegion: true,
                      label: currentStatement,
                      child: AgentRunOverview(
                        state: state,
                        compact: true,
                        showResourceActions: isExpanded,
                        progressOverride: currentStatement,
                        elapsedOverride: elapsed,
                        onTap:
                            state.status ==
                                AgentRunFeatureStatus.waitingForFeedback
                            ? () => _observeAction(
                                action: AgentRunControls.steer(
                                  context: context,
                                  ref: ref,
                                  runSyncId: state.syncId,
                                ),
                                event: LogEvents.agentRunControlFailed,
                              )
                            : null,
                        headerActions: _LiveRunActions(
                          isExpanded: isExpanded,
                          onOpen: state.run == null
                              ? null
                              : () => _openRunDetailHandled(context, state),
                          onToggleExpanded: () => _setExpanded(!isExpanded),
                          onSteer:
                              state.canCancel &&
                                  state.status !=
                                      AgentRunFeatureStatus.cancelling
                              ? () => _observeAction(
                                  action: AgentRunControls.steer(
                                    context: context,
                                    ref: ref,
                                    runSyncId: state.syncId,
                                  ),
                                  event: LogEvents.agentRunControlFailed,
                                )
                              : null,
                          onExtend: canExtend
                              ? () => _extendRunHandled(context, state.syncId)
                              : null,
                          onStop:
                              state.canCancel &&
                                  state.status !=
                                      AgentRunFeatureStatus.cancelling
                              ? () => _stopRunHandled(context, state.syncId)
                              : null,
                        ),
                      ),
                    ),
                    // The live browser sits right under the overview so the
                    // user can watch, take control and hand back at a glance.
                    AgentBrowserLiveTile(state: state),
                    if (isExpanded)
                      ConstrainedBox(
                        constraints: BoxConstraints(
                          maxHeight: hasAttentionRows ? 240 : 320,
                        ),
                        child: AgentRunTimeline(
                          runSyncId: widget.runSyncId,
                          compact: true,
                          showFinalResult: false,
                          showLifecycleControls: false,
                          // Interactive rows render outside the bounded scroll
                          // region (below) so followTail can never pin them
                          // out of view while the step list grows.
                          showPermissionControls: false,
                          showOverview: false,
                          followTail: true,
                          onOpenChildRun: (syncId) =>
                              _openChildRunHandled(context, syncId),
                        ),
                      ),
                    if (state.run != null && hasAttentionRows) ...[
                      const SizedBox(height: AppSpacing.s),
                      if (state.browserRecoveryNeeded &&
                          state.browserRecovery != null)
                        AgentBrowserRecoveryCard(
                          runSyncId: state.syncId,
                          recovery: state.browserRecovery!,
                          runId: state.run!.id,
                        ),
                      if (state.connectorAuthRecovery != null)
                        AgentConnectorAuthRecoveryCard(
                          recovery: state.connectorAuthRecovery!,
                        ),
                      for (final request
                          in state.permissionState.pendingRequests)
                        AgentPermissionRequestRow(
                          runId: state.run!.id,
                          request: request,
                          conversationId: state.run!.conversationId,
                        ),
                      for (final draft in state.visibleExternalActionDrafts)
                        AgentExternalActionDraftRow(
                          runId: state.run!.id,
                          draft: draft,
                        ),
                    ],
                  ],
                ),
              ),
      ),
    );
  }

  void _setExpanded(bool value) {
    ref.read(_chatAgentRunExpandedProvider(widget.runSyncId).notifier).state =
        value;
  }

  void _observeAction({required Future<void> action, required LogEvent event}) {
    unawaited(
      action.catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(event, error: error, stackTrace: stackTrace);
      }),
    );
  }

  Future<void> _openChildRun(BuildContext context, String syncId) async {
    final child = await runGuardedAction<AgentRun?>(
      context,
      event: LogEvents.agentRunDetailOpenFailed,
      action: () => ref.read(agentRunBySyncIdProvider(syncId).future),
      failureMessage: (l10n) => l10n.unknownError,
    );
    if (child == null || !context.mounted) return;
    await AgentRunDetailSheet.show(context: context, runId: child.id);
  }

  void _openChildRunHandled(BuildContext context, String syncId) {
    _observeAction(
      action: _openChildRun(context, syncId),
      event: LogEvents.agentRunDetailOpenFailed,
    );
  }

  void _openRunDetailHandled(
    BuildContext context,
    AgentRunTimelineState state,
  ) {
    _observeAction(
      action: _openRunDetail(context, state),
      event: LogEvents.agentRunDetailOpenFailed,
    );
  }

  void _requestRetryHandled(BuildContext context) {
    _observeAction(
      action: _requestRetry(context),
      event: LogEvents.agentRunControlFailed,
    );
  }

  void _continueWithMoreStepsHandled(BuildContext context, AgentRun parentRun) {
    _observeAction(
      action: _continueWithMoreSteps(context, parentRun),
      event: LogEvents.agentRunControlFailed,
    );
  }

  void _extendRunHandled(BuildContext context, String runSyncId) {
    _observeAction(
      action: _extendRun(context, runSyncId),
      event: LogEvents.agentRunControlFailed,
    );
  }

  Future<void> _extendRun(BuildContext context, String runSyncId) async {
    final extended = await runGuardedAction<bool>(
      context,
      event: LogEvents.agentRunControlFailed,
      action: () => ref
          .read(agentRunLifecycleActionsProvider)
          .extendRunIterations(runSyncId),
      failureMessage: (l10n) => l10n.unknownError,
    );
    if (extended == true && context.mounted) {
      AppFeedback.success(
        context,
        AppLocalizations.of(context)!.agentRunExtendedSnackbar,
        placement: ToastPlacement.aboveComposer,
      );
    }
  }

  Future<void> _confirmAndStopGuarded(BuildContext context, String runSyncId) {
    return AgentRunControls.confirmAndStop(
      context: context,
      ref: ref,
      runSyncId: runSyncId,
      onConfirmed: (_) async {
        await runGuardedAction<void>(
          context,
          event: LogEvents.agentRunControlFailed,
          action: () =>
              ref.read(agentRunLifecycleActionsProvider).cancelRun(runSyncId),
          failureMessage: (l10n) => l10n.agentChatRunCancelFailed,
        );
      },
    );
  }

  void _stopRunHandled(BuildContext context, String runSyncId) {
    _observeAction(
      action: _confirmAndStopGuarded(context, runSyncId),
      event: LogEvents.agentRunControlFailed,
    );
  }

  Widget _buildStandaloneStatus(
    BuildContext context, {
    required _ActivityStatement statement,
  }) {
    return Semantics(
      key: const ValueKey(ScenarioKeys.chatAgentRunCard),
      container: true,
      liveRegion: statement.active,
      label: statement.text,
      child: AgentWorkbenchSurface(
        tone: statement.active
            ? AgentWorkbenchTone.live
            : AgentWorkbenchTone.neutral,
        padding: const EdgeInsets.all(AppSpacing.m),
        margin: const EdgeInsets.only(bottom: AppSpacing.s),
        emphasized: statement.active,
        child: _ActivityStatementRow(statement: statement),
      ),
    );
  }

  List<Widget> _terminalActions(
    BuildContext context,
    AgentRunTimelineState state,
  ) {
    if (state.status != AgentRunFeatureStatus.cancelled ||
        widget.onResume == null) {
      return const [];
    }
    final l10n = AppLocalizations.of(context)!;
    return [
      _InlineActionButton(
        keyValue: ScenarioKeys.agentRunRetryButton,
        icon: AppIcons.refresh,
        label: l10n.retry,
        semanticLabel: l10n.agentRunRetrySemantic,
        onPressed: () => _requestRetryHandled(context),
      ),
    ];
  }

  Future<void> _continueWithMoreSteps(
    BuildContext context,
    AgentRun parentRun,
  ) async {
    final l10n = AppLocalizations.of(context)!;
    final result = await runGuardedAction<AgentRunContinuationResult>(
      context,
      event: LogEvents.agentRunControlFailed,
      action: () => ref
          .read(agentRunLifecycleActionsProvider)
          .continueAsNewRun(
            parentRun: parentRun,
            userQuery: 'Continue the previous task with more tool steps.',
          ),
      failureMessage: (l10n) => l10n.agentChatRunStartFailed,
    );
    if (result == null || !context.mounted) return;
    final message = result.started
        ? l10n.agentRunRetryStarted
        : l10n.agentUnsupportedModelTools;
    AppFeedback.show(
      context,
      message: message,
      level: result.started ? FeedbackLevel.success : FeedbackLevel.error,
      placement: ToastPlacement.aboveComposer,
    );
  }

  /// Reveals the card only on a *meaningful* state transition
  /// (needsConfirmation / browserRecoveryNeeded / completed), at most once
  /// per transition.
  ///
  /// This runs on every rebuild of the card, and the card grows continuously
  /// during a run, so an unguarded `ensureVisible` would fire on every token
  /// and fight the reversed list's index-based [ChatScrollController]. The
  /// `_lastAutoRevealKey` guard collapses each transition to a single reveal.
  ///
  /// We deliberately do NOT route this through the shared
  /// [ChatScrollController]: that controller is a plain object owned by the
  /// chat screen state (not exposed via Riverpod), and threading it down
  /// through the message bubble into this deeply nested card would be
  /// invasive. Instead we keep the local `ensureVisible` but make it gentle:
  /// [ScrollPositionAlignmentPolicy.keepVisibleAtEnd] scrolls the minimum
  /// needed to bring the card's trailing edge into view and does nothing when
  /// it is already visible — so it settles the view instead of yanking it,
  /// and no longer competes with the reversed list staying pinned to the
  /// bottom during the run.
  void _maybeAutoReveal(AgentRunTimelineState state) {
    final shouldReveal =
        state.needsConfirmation ||
        state.browserRecoveryNeeded ||
        state.status == AgentRunFeatureStatus.completed;
    if (!shouldReveal) return;

    final pendingKey = state.permissionState.pendingRequests
        .map((request) => request.requestKey)
        .join(',');
    final revealKey =
        '${state.syncId}:${state.status.name}:$pendingKey:'
        '${state.run?.completedAt?.millisecondsSinceEpoch ?? ''}';
    if (_lastAutoRevealKey == revealKey) return;
    _lastAutoRevealKey = revealKey;

    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      Scrollable.ensureVisible(
        context,
        alignmentPolicy: ScrollPositionAlignmentPolicy.keepVisibleAtEnd,
        duration: AppMotion.accessible(context, AppMotion.standard),
        curve: AppMotion.easeOut,
      );
    });
  }

  Future<void> _openRunDetail(
    BuildContext context,
    AgentRunTimelineState state,
  ) async {
    final run = state.run;
    if (run == null || !context.mounted) return;
    late Future<void> detailSheet;
    final launched = await runGuardedAction<bool>(
      context,
      event: LogEvents.agentRunDetailOpenFailed,
      action: () async {
        detailSheet = AgentRunDetailSheet.show(context: context, runId: run.id);
        return true;
      },
      failureMessage: (l10n) => l10n.unknownError,
    );
    if (launched != true) return;
    // The sheet remains intentionally unbounded: user think time must not be
    // classified as an open failure.
    await detailSheet;
  }

  Future<void> _requestRetry(BuildContext context) async {
    final callback = widget.onResume;
    if (callback == null) return;
    final task = await showAppDialog<String>(
      context: context,
      builder: (_) => const _RunRetryDialog(),
    );
    if (task == null || task.isEmpty || !context.mounted) return;
    await runGuardedAction<void>(
      context,
      event: LogEvents.agentRunControlFailed,
      action: () => callback(widget.runSyncId, task),
      failureMessage: (l10n) => l10n.agentChatRunStartFailed,
    );
  }
}

class _RunRetryDialog extends StatefulWidget {
  const _RunRetryDialog();

  @override
  State<_RunRetryDialog> createState() => _RunRetryDialogState();
}

class _RunRetryDialogState extends State<_RunRetryDialog> {
  final controller = TextEditingController();

  @override
  void dispose() {
    controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return AlertDialog(
      scrollable: true,
      backgroundColor: context.chroma.surface,
      surfaceTintColor: Colors.transparent,
      title: Text(
        l10n.agentRunRetryTitle,
        style: TextStyle(color: context.chroma.textPrimary),
      ),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            l10n.agentRunRetryDescription,
            style: TextStyle(color: context.chroma.textSecondary, height: 1.35),
          ),
          const SizedBox(height: AppSpacing.m),
          Semantics(
            textField: true,
            label: l10n.agentRunRetryInputLabel,
            hint: l10n.agentRunRetryHint,
            child: TextField(
              controller: controller,
              autofocus: true,
              cursorColor: context.chroma.accent,
              style: TextStyle(color: context.chroma.textPrimary),
              decoration: InputDecoration(
                hintText: l10n.agentRunRetryHint,
                hintStyle: TextStyle(color: context.chroma.textDisabled),
                border: OutlineInputBorder(
                  borderSide: BorderSide(color: context.chroma.borderSubtle),
                  borderRadius: BorderRadius.circular(AppRadius.s),
                ),
                enabledBorder: OutlineInputBorder(
                  borderSide: BorderSide(color: context.chroma.borderSubtle),
                  borderRadius: BorderRadius.circular(AppRadius.s),
                ),
                focusedBorder: OutlineInputBorder(
                  borderSide: BorderSide(color: context.chroma.accent),
                  borderRadius: BorderRadius.circular(AppRadius.s),
                ),
              ),
              maxLines: 3,
              minLines: 1,
            ),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: Text(
            l10n.cancel,
            style: TextStyle(color: context.chroma.textSecondary),
          ),
        ),
        FilledButton(
          style: FilledButton.styleFrom(
            backgroundColor: context.chroma.accent,
            foregroundColor: context.chroma.onAccent,
          ),
          onPressed: () {
            final text = controller.text.trim();
            if (text.isEmpty) return;
            Navigator.pop(context, text);
          },
          child: Text(l10n.retry),
        ),
      ],
    );
  }
}

class _LiveRunActions extends StatelessWidget {
  const _LiveRunActions({
    required this.isExpanded,
    required this.onToggleExpanded,
    this.onOpen,
    this.onSteer,
    this.onExtend,
    this.onStop,
  });

  final bool isExpanded;
  final VoidCallback onToggleExpanded;
  final VoidCallback? onOpen;
  final VoidCallback? onSteer;
  final VoidCallback? onExtend;
  final VoidCallback? onStop;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tooltip = isExpanded
        ? l10n.agentRunPaneCollapse
        : l10n.agentRunPaneExpand;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (onOpen != null)
          _MiniIconButton(
            keyValue: ScenarioKeys.chatAgentRunOpenButton,
            tooltip: l10n.agentChatRunOpenSemantic,
            semanticLabel: l10n.agentChatRunOpenSemantic,
            icon: AppIcons.openInFull,
            foreground: context.chroma.textTertiary,
            onPressed: onOpen,
          ),
        if (onExtend != null)
          TextButton.icon(
            key: const ValueKey(ScenarioKeys.agentRunExtendButton),
            onPressed: onExtend,
            icon: const Icon(AppIcons.add, size: 14),
            label: Text(l10n.agentRunExtendAction),
            style: TextButton.styleFrom(
              padding: const EdgeInsets.symmetric(horizontal: AppSpacing.s),
              minimumSize: const Size(0, 44),
              visualDensity: VisualDensity.standard,
              textStyle: AppTypography.compactLabel,
            ),
          ),
        if (onSteer != null)
          _MiniIconButton(
            keyValue: ScenarioKeys.agentRunSteerButton,
            tooltip: l10n.agentRunSteerAction,
            semanticLabel: l10n.agentRunSteerAction,
            icon: AppIcons.tune,
            foreground: context.chroma.accentInk,
            onPressed: onSteer,
          ),
        if (onStop != null)
          _MiniIconButton(
            keyValue: ScenarioKeys.chatAgentRunCancelButton,
            tooltip: l10n.agentChatRunCancelSemantic,
            semanticLabel: l10n.agentChatRunCancelSemantic,
            icon: AppIcons.stop,
            foreground: context.chroma.danger,
            onPressed: onStop,
          ),
        _MiniIconButton(
          keyValue: isExpanded
              ? ScenarioKeys.chatAgentRunCollapseButton
              : ScenarioKeys.chatAgentRunExpandButton,
          tooltip: tooltip,
          semanticLabel: tooltip,
          icon: isExpanded ? AppIcons.expandLess : AppIcons.expandMore,
          foreground: context.chroma.textTertiary,
          onPressed: onToggleExpanded,
        ),
      ],
    );
  }
}

class _TerminalRunActions extends StatelessWidget {
  const _TerminalRunActions({
    required this.isExpanded,
    required this.onOpen,
    required this.onToggleExpanded,
  });

  final bool isExpanded;
  final VoidCallback? onOpen;
  final VoidCallback onToggleExpanded;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final toggleLabel = isExpanded
        ? l10n.agentRunPaneCollapse
        : l10n.agentRunPaneExpand;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        _MiniIconButton(
          keyValue: ScenarioKeys.chatAgentRunOpenButton,
          tooltip: l10n.agentChatRunOpenSemantic,
          semanticLabel: l10n.agentChatRunOpenSemantic,
          icon: AppIcons.chevronRight,
          foreground: context.chroma.textTertiary,
          onPressed: onOpen,
        ),
        _MiniIconButton(
          keyValue: isExpanded
              ? ScenarioKeys.chatAgentRunCollapseButton
              : ScenarioKeys.chatAgentRunExpandButton,
          tooltip: toggleLabel,
          semanticLabel: toggleLabel,
          icon: isExpanded ? AppIcons.expandLess : AppIcons.expandMore,
          foreground: context.chroma.textTertiary,
          onPressed: onToggleExpanded,
        ),
      ],
    );
  }
}

class _TerminalAgentActivity extends StatelessWidget {
  const _TerminalAgentActivity({
    required this.actions,
    required this.postMortem,
    this.details,
    this.onRetryRequested,
    this.onContinueMoreSteps,
    this.recap = const [],
  });

  final List<Widget> actions;
  final List<_ActivityStatement> recap;
  final AgentRunPostMortem? postMortem;
  final String? details;
  final VoidCallback? onRetryRequested;
  final VoidCallback? onContinueMoreSteps;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 0, 12, AppSpacing.s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (recap.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.xs),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final statement in recap)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 1.5),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            statement.icon,
                            size: 13,
                            color: context.chroma.textTertiary,
                          ),
                          const SizedBox(width: AppSpacing.s),
                          Flexible(
                            child: Text(
                              statement.text,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.controlValue.copyWith(
                                color: context.chroma.textSecondary,
                              ),
                            ),
                          ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          if (postMortem != null) ...[
            const SizedBox(height: AppSpacing.xs),
            AgentRunPostMortemCard(
              postMortem: postMortem!,
              details: details,
              compact: true,
              onRetryRequested: onRetryRequested,
              onContinueMoreSteps: onContinueMoreSteps,
            ),
          ],
          if (actions.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.xs),
            Padding(
              padding: const EdgeInsets.only(left: 22),
              child: Wrap(
                spacing: AppSpacing.xs,
                runSpacing: AppSpacing.xs,
                children: actions,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _ActivityStatementRow extends StatelessWidget {
  const _ActivityStatementRow({required this.statement});

  final _ActivityStatement statement;

  @override
  Widget build(BuildContext context) {
    final iconColor = statement.active
        ? context.chroma.accent
        : context.chroma.textDisabled;
    final textStyle = TextStyle(
      fontFamily: AppTypography.fontFamily,
      fontSize: 13,
      height: 1.35,
      fontWeight: FontWeight.w500,
      color: statement.active
          ? context.chroma.textSecondary
          : context.chroma.textTertiary,
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 18,
            height: 18,
            child: Stack(
              alignment: Alignment.center,
              children: [
                if (statement.active)
                  PulseHalo(
                    active: true,
                    color: context.chroma.accent,
                    size: 4,
                  ),
                Icon(statement.icon, size: 14, color: iconColor),
              ],
            ),
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: _PulsingText(
              text: statement.text,
              active: statement.active,
              style: textStyle,
            ),
          ),
        ],
      ),
    );
  }
}

class _PulsingText extends StatefulWidget {
  const _PulsingText({
    required this.text,
    required this.style,
    required this.active,
  });

  final String text;
  final TextStyle style;
  final bool active;

  @override
  State<_PulsingText> createState() => _PulsingTextState();
}

class _PulsingTextState extends State<_PulsingText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;
  late final Animation<double> _opacity;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: AppMotion.ambientSlow,
    );
    _opacity = Tween<double>(
      begin: 0.58,
      end: 1,
    ).animate(CurvedAnimation(parent: _controller, curve: AppMotion.easeInOut));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(covariant _PulsingText oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.active != widget.active) _sync();
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _sync() {
    AppMotion.syncRepeating(
      context,
      _controller,
      active: widget.active,
      reverse: true,
      restingValue: 1,
    );
  }

  @override
  Widget build(BuildContext context) {
    final text = Text(
      widget.text,
      maxLines: 2,
      overflow: TextOverflow.ellipsis,
      style: widget.style,
    );
    if (!widget.active || AppMotion.reduce(context)) {
      return text;
    }
    return FadeTransition(opacity: _opacity, child: text);
  }
}

class _MiniIconButton extends StatelessWidget {
  const _MiniIconButton({
    required this.keyValue,
    required this.tooltip,
    required this.semanticLabel,
    required this.icon,
    required this.foreground,
    required this.onPressed,
  });

  final String keyValue;
  final String tooltip;
  final String semanticLabel;
  final IconData icon;
  final Color foreground;
  final VoidCallback? onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      key: ValueKey(keyValue),
      button: true,
      enabled: onPressed != null,
      excludeSemantics: true,
      label: semanticLabel,
      onTap: onPressed,
      child: Tooltip(
        message: tooltip,
        child: SizedBox.square(
          dimension: 44,
          child: IconButton(
            onPressed: onPressed,
            icon: Icon(icon, size: 16),
            color: foreground,
            disabledColor: context.chroma.textDisabled,
            padding: EdgeInsets.zero,
            visualDensity: VisualDensity.compact,
            tooltip: tooltip,
          ),
        ),
      ),
    );
  }
}

class _InlineActionButton extends StatelessWidget {
  const _InlineActionButton({
    required this.keyValue,
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.onPressed,
  });

  final String keyValue;
  final IconData icon;
  final String label;
  final String semanticLabel;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: semanticLabel,
      child: TextButton.icon(
        key: ValueKey(keyValue),
        onPressed: onPressed,
        icon: Icon(icon, size: 14),
        label: Text(label),
        style: TextButton.styleFrom(
          foregroundColor: context.chroma.accent,
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          minimumSize: const Size(0, 44),
          visualDensity: VisualDensity.standard,
          textStyle: AppTypography.compactLabel.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );
  }
}

class _ActivityStatement {
  const _ActivityStatement({
    required this.text,
    required this.icon,
    this.active = false,
  });

  final String text;
  final IconData icon;
  final bool active;
}

/// Compact plain-text recap of what the finished run actually did: one line
/// per capability step (model turns and permission audits are skipped),
/// consecutive duplicates collapsed, most recent lines kept.
List<_ActivityStatement> _terminalRecapLines(
  AppLocalizations l10n,
  AgentRunTimelineState state, {
  int maxCount = 4,
}) {
  final statements = <_ActivityStatement>[
    for (final step in state.steps)
      if (step.status == AgentRunStepStatus.completed &&
          agentActivityFamilyByCapability.containsKey(step.capability))
        _ActivityStatement(
          text:
              agentActivityDoneLabel(l10n, capability: step.capability) ??
              agentActivityLabel(
                l10n,
                action: step.title,
                capability: step.capability,
              ),
          icon: agentActivityIcon(step.title, step.capability),
        ),
  ];
  final deduped = _dedupeStatements(statements);
  if (deduped.length <= maxCount) return deduped;
  return deduped.sublist(deduped.length - maxCount);
}

String _terminalSummary(AppLocalizations l10n, AgentRunTimelineState state) {
  final run = state.run;
  if (state.status == AgentRunFeatureStatus.completed && run != null) {
    final completedAt = run.completedAt ?? run.updatedAt;
    final duration = completedAt.difference(run.createdAt);
    final shown = duration.inSeconds <= 0
        ? const Duration(seconds: 1)
        : duration;
    return l10n.agentRunWorkedFor(
      formatAgentRunDuration(shown),
      state.steps.length,
    );
  }
  return _statusFallbackLabel(l10n, state);
}

String _statusFallbackLabel(
  AppLocalizations l10n,
  AgentRunTimelineState state,
) {
  return agentRunStatusLabel(l10n, state.status);
}

bool _isTerminalStatus(AgentRunFeatureStatus status) {
  return status == AgentRunFeatureStatus.completed ||
      status == AgentRunFeatureStatus.failed ||
      status == AgentRunFeatureStatus.cancelled ||
      status == AgentRunFeatureStatus.interruptedRecoverable ||
      status == AgentRunFeatureStatus.missing;
}

List<_ActivityStatement> _dedupeStatements(
  List<_ActivityStatement> statements,
) {
  final deduped = <_ActivityStatement>[];
  for (final statement in statements) {
    if (deduped.isNotEmpty && deduped.last.text == statement.text) continue;
    deduped.add(statement);
  }
  return deduped;
}
