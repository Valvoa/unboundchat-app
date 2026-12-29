// SPDX-License-Identifier: MIT
import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/utils/log_ref.dart';
import '../../../../core/utils/utf16_sanitizer.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/widgets/permission_request_card.dart';
import '../../../../shared/widgets/open_rail/pixel_fx.dart';
import '../../data/providers/agent_artifacts_provider.dart';
import '../../data/providers/agent_browser_live_state_provider.dart';
import '../../data/providers/agent_run_history_provider.dart';
import '../../data/providers/agent_run_state_provider.dart';
import '../../../projects/data/repositories/project_repository.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../connectors/domain/google_connector_scope_registry.dart';
import '../../../connectors/domain/models/connector_models.dart';
import '../../../connectors/presentation/google_connector_settings_controller.dart';
import '../../../connectors/presentation/google_connector_status_l10n.dart';
import '../../../settings/presentation/screens/desktop_settings_shell.dart';
import '../../../settings/presentation/screens/google_connector_settings_screen.dart';
import '../../domain/agent_browser_recovery.dart';
import '../../domain/agent_connector_auth_recovery.dart';
import '../../domain/agent_external_action_draft.dart';
import '../../domain/agent_failure_taxonomy.dart';
import '../../domain/agent_live_trace.dart';
import '../../domain/agent_orchestrator_progress.dart';
import '../../domain/agent_permission.dart';
import '../../domain/agent_run_vitals.dart';
import '../../domain/agent_run_post_mortem.dart';
import '../agent_l10n_helpers.dart';
import 'agent_plan_checklist.dart';
import 'agent_artifact_browser_sheet.dart';
import 'agent_autonomy_sheet.dart';
import 'agent_run_status_visuals.dart';
import 'agent_timeline_node.dart';
import 'agent_run_controls.dart';
import 'run_timeline/agent_question_row.dart';
import 'agent_run_post_mortem_card.dart';
import 'agent_run_progress_bar.dart';
import 'agent_workspace_files_sheet.dart';
import 'workspace_run_revisions.dart';
import '../../data/providers/agent_run_workspace_revisions_provider.dart';
import 'agent_run_resource_sheet.dart';
import 'agent_thinking_strip.dart';
import 'agent_workbench_surface.dart';
import 'browser_live/agent_browser_live_panel.dart';
import '../../../chat/presentation/widgets/bubbles/text_bubble.dart';
import '../../../chat/presentation/widgets/lightweight_markdown.dart';

part 'run_timeline/timeline_action_rows.dart';
part 'run_timeline/timeline_action_previews.dart';
part 'run_timeline/timeline_audit_details.dart';
part 'run_timeline/timeline_step_list.dart';
part 'run_timeline/timeline_step_rows.dart';
part 'agent_run_resource_actions.dart';

class AgentRunTimeline extends ConsumerWidget {
  const AgentRunTimeline({
    super.key,
    required this.runSyncId,
    this.compact = false,
    this.showLifecycleControls = true,
    this.showFinalResult = true,
    this.showPermissionControls = true,
    this.workspaceFilesReadOnly = false,
    this.onRetryRequested,
    this.onCancelRequested,
    this.onOpenSource,
    this.onOpenWorkspaceFile,
    this.onOpenChildRun,
    this.followTail = false,
    this.showPostMortem = true,
    this.showOverview = true,
  });

  final String runSyncId;
  final bool compact;
  final bool showLifecycleControls;
  final bool showFinalResult;
  final bool showPermissionControls;
  final bool workspaceFilesReadOnly;
  final Future<void> Function(AgentRun parentRun)? onRetryRequested;
  final Future<void> Function(String runSyncId)? onCancelRequested;
  final AgentRunSourceAction? onOpenSource;
  final AgentRunWorkspaceFileAction? onOpenWorkspaceFile;
  final void Function(String childRunSyncId)? onOpenChildRun;
  final bool followTail;
  final bool showPostMortem;
  final bool showOverview;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final timeline = ref.watch(agentRunTimelineProvider(runSyncId));
    final liveTrace = ref
        .watch(agentRunLiveTraceProvider(runSyncId))
        .maybeWhen(
          data: (snapshot) => snapshot,
          orElse: () => AgentRunLiveTraceSnapshot.empty(runSyncId),
        );
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentRunTimelineRoot),
      container: true,
      child: timeline.when(
        data: (state) {
          final run = state.run;
          if (run == null) {
            return _TimelineMessage(
              icon: AppIcons.infoOutline,
              message: l10n.agentChatRunMissing,
              compact: compact,
            );
          }
          final sources = ref.watch(agentRunSourcesProvider(run.id));
          final workspaceFiles = ref.watch(
            agentRunWorkspaceFilesProvider(run.id),
          );
          final projectFileRevisions = ref.watch(
            agentRunProjectFileRevisionsProvider(run.id),
          );
          return _TimelineConsole(
            state: state,
            sources: sources,
            workspaceFiles: workspaceFiles,
            projectFileRevisions: projectFileRevisions,
            liveTrace: liveTrace,
            compact: compact,
            showLifecycleControls: showLifecycleControls,
            showFinalResult: showFinalResult,
            showPermissionControls: showPermissionControls,
            workspaceFilesReadOnly: workspaceFilesReadOnly,
            onRetryRequested: onRetryRequested,
            onCancelRequested: onCancelRequested,
            onOpenSource: onOpenSource,
            onOpenWorkspaceFile: onOpenWorkspaceFile,
            onOpenChildRun: onOpenChildRun,
            followTail: followTail,
            showPostMortem: showPostMortem,
            showOverview: showOverview,
          );
        },
        loading: () => _TimelineMessage(
          icon: AppIcons.hourglass,
          message: l10n.agentRunTimelineLoading,
          compact: compact,
        ),
        error: (error, _) {
          AppLogger.instance.event(
            LogEvents.uiSectionUnavailable,
            fields: {
              'entityKind': LogValue.token('agent_run_timeline'),
              'errorRuntimeType': LogValue.errorType(error),
              'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
            },
            error: error,
          );
          return _TimelineMessage(
            icon: AppIcons.errorOutline,
            message: l10n.agentRunTimelineError,
            compact: compact,
          );
        },
      ),
    );
  }
}

class _TimelineConsole extends ConsumerStatefulWidget {
  const _TimelineConsole({
    required this.state,
    required this.sources,
    required this.workspaceFiles,
    required this.projectFileRevisions,
    required this.liveTrace,
    required this.compact,
    required this.showLifecycleControls,
    required this.showFinalResult,
    required this.showPermissionControls,
    required this.workspaceFilesReadOnly,
    this.onRetryRequested,
    this.onCancelRequested,
    this.onOpenSource,
    this.onOpenWorkspaceFile,
    this.onOpenChildRun,
    required this.followTail,
    required this.showPostMortem,
    required this.showOverview,
  });

  final AgentRunTimelineState state;
  final AsyncValue<List<AgentRunSource>> sources;
  final AsyncValue<List<AgentWorkspaceFile>> workspaceFiles;
  final AsyncValue<List<AgentRunProjectFileRevision>> projectFileRevisions;
  final AgentRunLiveTraceSnapshot liveTrace;
  final bool compact;
  final bool showLifecycleControls;
  final bool showFinalResult;
  final bool showPermissionControls;
  final bool workspaceFilesReadOnly;
  final Future<void> Function(AgentRun parentRun)? onRetryRequested;
  final Future<void> Function(String runSyncId)? onCancelRequested;
  final AgentRunSourceAction? onOpenSource;
  final AgentRunWorkspaceFileAction? onOpenWorkspaceFile;
  final void Function(String childRunSyncId)? onOpenChildRun;
  final bool followTail;
  final bool showPostMortem;
  final bool showOverview;

  @override
  ConsumerState<_TimelineConsole> createState() => _TimelineConsoleState();
}

class _TimelineConsoleState extends ConsumerState<_TimelineConsole> {
  final ScrollController _scrollController = ScrollController();
  bool _followingTail = true;

  @override
  void dispose() {
    _scrollController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final state = widget.state;
    final run = state.run;
    if (run == null) return const SizedBox.shrink();
    final workspaceFiles =
        widget.workspaceFiles.value ?? const <AgentWorkspaceFile>[];
    final nonArtifactFiles = workspaceFiles
        .where((file) => file.kind != AgentWorkspaceFileKind.artifact)
        .toList(growable: false);
    final artifacts =
        workspaceFiles
            .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
            .toList()
          ..sort((a, b) {
            final byCreated = a.createdAt.compareTo(b.createdAt);
            return byCreated != 0 ? byCreated : a.id.compareTo(b.id);
          });
    final compact = widget.compact;
    final dense = compact || PlatformUI.isDesktop;
    final verticalGap = dense ? AppSpacing.s : AppSpacing.m;
    final plan = run.runType == 'chat' ? null : AgentPlanView.fromRun(run);
    final postMortem = widget.showPostMortem
        ? AgentRunPostMortem.fromRun(
            run,
            state.steps,
            connectorRecoveryHandled: state.connectorAuthRecovery != null,
          )
        : null;
    final latestTurnIndex = widget.liveTrace.latestModelTurnIndex;
    final reasoningText = widget.liveTrace.modelTextForLatestTurn(
      AgentModelStreamDeltaKind.modelReasoning,
    );
    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (widget.showOverview)
          _RunSummary(
            state: state,
            detailMode: !compact,
            showResourceActions: compact,
            resourceStates: _resourceStates(
              ref,
              run.id,
              widget.sources,
              widget.workspaceFiles,
              widget.projectFileRevisions,
            ),
            sources: widget.sources.value ?? const [],
            files: nonArtifactFiles,
            artifacts: artifacts,
            projectFileRevisions: widget.projectFileRevisions.value ?? const [],
            compact: compact,
            showLifecycleControls: compact && widget.showLifecycleControls,
            workspaceFilesReadOnly: widget.workspaceFilesReadOnly,
            onRetryRequested: widget.onRetryRequested,
            onCancelRequested: widget.onCancelRequested,
            onOpenSource: widget.onOpenSource,
            onOpenWorkspaceFile: widget.onOpenWorkspaceFile,
          ),
        if (plan != null) AgentPlanChecklist(plan: plan, compact: compact),
        if (widget.showPermissionControls && state.needsConfirmation)
          for (final request in state.permissionState.pendingRequests)
            if (request.capabilityName != 'agent_ask_user')
              AgentPermissionRequestRow(
                runId: run.id,
                request: request,
                conversationId: run.conversationId,
              ),
        if (widget.showPermissionControls) AgentQuestionRow(run: run),
        if (widget.showPermissionControls &&
            state.browserRecoveryNeeded &&
            state.browserRecovery != null)
          AgentBrowserRecoveryCard(
            runSyncId: state.syncId,
            recovery: state.browserRecovery!,
            runId: run.id,
          ),
        // Not gated on run status: a connector-auth failure can occur in a
        // run that later completes, and connecting remains useful after it.
        // Gated on showPermissionControls so hosts that render interactive
        // rows outside the pane (chat card) don't show it twice.
        if (widget.showPermissionControls &&
            state.connectorAuthRecovery != null)
          AgentConnectorAuthRecoveryCard(
            recovery: state.connectorAuthRecovery!,
          ),
        if (widget.showPermissionControls && state.canCancel)
          for (final draft in state.visibleExternalActionDrafts)
            AgentExternalActionDraftRow(runId: run.id, draft: draft),
        Padding(
          padding: EdgeInsets.fromLTRB(12, verticalGap, 12, 0),
          child: state.steps.isEmpty
              ? _EmptyStepsRow(compact: compact)
              : _StepList(
                  run: run,
                  steps: state.steps,
                  compact: compact,
                  onOpenChildRun: widget.onOpenChildRun,
                ),
        ),
        if (widget.showOverview && !compact)
          ..._resourceStates(
            ref,
            run.id,
            widget.sources,
            widget.workspaceFiles,
            widget.projectFileRevisions,
          ),
        if (widget.showOverview && !compact)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: _ResourceActions(
              detailMode: true,
              run: run,
              sources: widget.sources.value ?? const [],
              files: nonArtifactFiles,
              artifacts: artifacts,
              projectFileRevisions:
                  widget.projectFileRevisions.value ?? const [],
              workspaceFilesReadOnly: widget.workspaceFilesReadOnly,
              live: state.canCancel,
              onOpenSource: widget.onOpenSource,
              onOpenWorkspaceFile: widget.onOpenWorkspaceFile,
            ),
          ),
        if (widget.showOverview && !compact && widget.showLifecycleControls)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: _LifecycleActions(
              state: state,
              onRetryRequested: widget.onRetryRequested,
              onCancelRequested: widget.onCancelRequested,
            ),
          ),
        // Below the step list so the live reasoning stays visible in
        // followTail (bottom-pinned) hosts while the step list grows.
        if (state.canCancel &&
            latestTurnIndex != null &&
            reasoningText.trim().isNotEmpty)
          AgentThinkingStrip(
            turnIndex: latestTurnIndex,
            reasoningText: reasoningText,
          ),
        if (artifacts.isNotEmpty && state.steps.any(_isArtifactWritingStep))
          _LatestArtifactPreviewCard(run: run, artifact: artifacts.last),
        if (widget.showFinalResult)
          _FinalResultSection(
            state: state,
            liveTrace: widget.liveTrace,
            compact: compact,
            postMortem: postMortem,
            onRetryRequested: postMortem == null
                ? null
                : () => _retryPostMortem(run),
            onContinueMoreSteps: postMortem == null
                ? null
                : () => _continuePostMortem(run),
          ),
        if (!widget.showFinalResult && postMortem != null)
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
            child: AgentRunPostMortemCard(
              postMortem: postMortem,
              details: _safeLine(run.errorMessage ?? state.safeMessage),
              compact: compact,
              onRetryRequested: () => _retryPostMortem(run),
              onContinueMoreSteps: () => _continuePostMortem(run),
            ),
          ),
        if (compact) const SizedBox(height: AppSpacing.s),
      ],
    );
    final workbench = compact
        ? content
        : AgentWorkbenchSurface(
            key: const ValueKey('agent-run-workbench'),
            tone: AgentWorkbenchTone.neutral,
            emphasized: state.canCancel || state.needsConfirmation,
            child: content,
          );
    return LayoutBuilder(
      builder: (context, constraints) {
        if (!constraints.hasBoundedHeight) return workbench;
        _scheduleFollowTail(state);
        return NotificationListener<ScrollNotification>(
          onNotification: _handleScrollNotification,
          child: SingleChildScrollView(
            controller: _scrollController,
            child: ConstrainedBox(
              constraints: BoxConstraints(minHeight: constraints.maxHeight),
              child: workbench,
            ),
          ),
        );
      },
    );
  }

  void _scheduleFollowTail(AgentRunTimelineState state) {
    if (!widget.followTail || !state.canCancel || !_followingTail) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !_scrollController.hasClients || !_followingTail) return;
      _scrollController.jumpTo(_scrollController.position.maxScrollExtent);
    });
  }

  bool _handleScrollNotification(ScrollNotification notification) {
    if (!widget.followTail || notification.metrics.axis != Axis.vertical) {
      return false;
    }
    if (notification is UserScrollNotification ||
        notification is ScrollEndNotification) {
      final distance =
          notification.metrics.maxScrollExtent - notification.metrics.pixels;
      _followingTail = distance <= 48;
    }
    return false;
  }

  Future<void> _retryPostMortem(AgentRun parentRun) async {
    final callback = widget.onRetryRequested;
    if (callback != null) {
      await callback(parentRun);
      return;
    }
    if (!mounted) return;
    final l10n = AppLocalizations.of(context)!;
    await _promptForNewRun(
      context: context,
      ref: ref,
      parentRun: parentRun,
      title: l10n.agentRunRetryTitle,
      description: l10n.agentRunRetryDescription,
      hint: l10n.agentRunRetryHint,
      startedMessage: l10n.agentRunRetryStarted,
    );
  }

  Future<void> _continuePostMortem(AgentRun parentRun) async {
    final l10n = AppLocalizations.of(context)!;
    final result = await ref
        .read(agentRunLifecycleActionsProvider)
        .continueAsNewRun(
          parentRun: parentRun,
          userQuery: 'Continue the previous task with more tool steps.',
        );
    if (!mounted) return;
    final message = result.started
        ? l10n.agentRunRetryStarted
        : _unsupportedMessage(l10n, result.unsupportedReason);
    AppFeedback.show(
      context,
      message: message,
      level: result.started ? FeedbackLevel.success : FeedbackLevel.error,
    );
  }
}

/// Reusable run hierarchy for chat cards and the full timeline console.
///
/// Chat keeps this overview pinned above its bounded scrolling timeline so the
/// run state and controls never disappear while plan and activity rows grow.
class AgentRunOverview extends ConsumerWidget {
  const AgentRunOverview({
    super.key,
    required this.state,
    this.compact = false,
    this.showLifecycleControls = false,
    this.showResourceActions = true,
    this.workspaceFilesReadOnly = false,
    this.progressOverride,
    this.elapsedOverride,
    this.headerActions,
    this.onTap,
    this.onRetryRequested,
    this.onCancelRequested,
    this.onOpenSource,
    this.onOpenWorkspaceFile,
  });

  final AgentRunTimelineState state;
  final bool compact;
  final bool showLifecycleControls;
  final bool showResourceActions;
  final bool workspaceFilesReadOnly;
  final String? progressOverride;
  final Duration? elapsedOverride;
  final Widget? headerActions;
  final VoidCallback? onTap;
  final Future<void> Function(AgentRun parentRun)? onRetryRequested;
  final Future<void> Function(String runSyncId)? onCancelRequested;
  final AgentRunSourceAction? onOpenSource;
  final AgentRunWorkspaceFileAction? onOpenWorkspaceFile;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final run = state.run;
    if (run == null) return const SizedBox.shrink();
    final sources = ref.watch(agentRunSourcesProvider(run.id));
    final workspaceFiles = ref.watch(agentRunWorkspaceFilesProvider(run.id));
    final projectFileRevisions = ref.watch(
      agentRunProjectFileRevisionsProvider(run.id),
    );
    final files = (workspaceFiles.value ?? const <AgentWorkspaceFile>[])
        .where((file) => file.kind != AgentWorkspaceFileKind.artifact)
        .toList(growable: false);
    final artifacts = (workspaceFiles.value ?? const <AgentWorkspaceFile>[])
        .where((file) => file.kind == AgentWorkspaceFileKind.artifact)
        .toList(growable: false);

    return _RunSummary(
      state: state,
      detailMode: false,
      sources: sources.value ?? const [],
      files: files,
      artifacts: artifacts,
      projectFileRevisions: projectFileRevisions.value ?? const [],
      resourceStates: _resourceStates(
        ref,
        run.id,
        sources,
        workspaceFiles,
        projectFileRevisions,
      ),
      compact: compact,
      showLifecycleControls: showLifecycleControls,
      showResourceActions: showResourceActions,
      workspaceFilesReadOnly: workspaceFilesReadOnly,
      progressOverride: progressOverride,
      elapsedOverride: elapsedOverride,
      headerActions: headerActions,
      onTap: onTap,
      onRetryRequested: onRetryRequested,
      onCancelRequested: onCancelRequested,
      onOpenSource: onOpenSource,
      onOpenWorkspaceFile: onOpenWorkspaceFile,
    );
  }
}

class _RunSummary extends ConsumerWidget {
  const _RunSummary({
    required this.state,
    required this.detailMode,
    this.resourceStates = const [],
    required this.sources,
    required this.files,
    required this.artifacts,
    required this.projectFileRevisions,
    required this.compact,
    required this.showLifecycleControls,
    this.showResourceActions = true,
    required this.workspaceFilesReadOnly,
    this.progressOverride,
    this.elapsedOverride,
    this.headerActions,
    this.onTap,
    this.onRetryRequested,
    this.onCancelRequested,
    this.onOpenSource,
    this.onOpenWorkspaceFile,
  });

  final AgentRunTimelineState state;
  final bool detailMode;
  final List<Widget> resourceStates;
  final List<AgentRunSource> sources;
  final List<AgentWorkspaceFile> files;
  final List<AgentWorkspaceFile> artifacts;
  final List<AgentRunProjectFileRevision> projectFileRevisions;
  final bool compact;
  final bool showLifecycleControls;
  final bool showResourceActions;
  final bool workspaceFilesReadOnly;
  final String? progressOverride;
  final Duration? elapsedOverride;
  final Widget? headerActions;
  final VoidCallback? onTap;
  final Future<void> Function(AgentRun parentRun)? onRetryRequested;
  final Future<void> Function(String runSyncId)? onCancelRequested;
  final AgentRunSourceAction? onOpenSource;
  final AgentRunWorkspaceFileAction? onOpenWorkspaceFile;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final run = state.run!;
    final l10n = AppLocalizations.of(context)!;
    final status = _StatusVisual.forStatus(context, state.status);
    final vitals = AgentRunVitals.fromRun(run, state.steps);
    final plan = run.runType == 'chat' ? null : AgentPlanView.fromRun(run);
    final title = _safeLine(run.title, maxChars: 160) ?? l10n.agentRunUntitled;
    final progress =
        _safeLine(progressOverride, maxChars: 220) ??
        _runProgressLabel(l10n, state);
    final progressMode = AgentRunProgressMode.resolve(
      planDone: plan?.doneCount,
      planTotal: plan?.totalCount,
      live: _isWorkingStatus(state.status),
    );
    final needsYou = agentRunNeedsUser(state);
    final statusLabel = needsYou
        ? l10n.agentRunNeedsYou
        : agentRunStatusLabel(l10n, state.status);
    final showProgress = progress != statusLabel;
    final chipVisual = needsYou
        ? _StatusVisual(icon: AppIcons.hourglass, color: context.chroma.warning)
        : status;
    final densityPadding = compact || PlatformUI.isDesktop
        ? const EdgeInsets.fromLTRB(12, 10, 12, 8)
        : const EdgeInsets.fromLTRB(12, 12, 12, 10);
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentRunStatusRow),
      container: true,
      liveRegion: state.canCancel || state.needsConfirmation,
      label: [
        title,
        if (needsYou) l10n.agentRunNeedsYou,
        agentRunStatusLabel(l10n, state.status),
        if (showProgress) progress,
      ].join('. '),
      child: Container(
        width: double.infinity,
        padding: densityPadding,
        decoration: BoxDecoration(
          border: Border(
            bottom: BorderSide(color: context.chroma.borderSubtle),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (compact && title != l10n.agentRunUntitled) ...[
              CapabilityTag(
                label: l10n.agentRunUntitled,
                variant: CapabilityTagVariant.accent,
              ),
              const SizedBox(height: AppSpacing.s),
            ],
            LayoutBuilder(
              builder: (context, constraints) {
                final stackActions =
                    headerActions != null && constraints.maxWidth < 480;
                final heading = Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _StatusDot(visual: status),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Material(
                        color: Colors.transparent,
                        child: InkWell(
                          onTap: onTap,
                          borderRadius: AppRadius.rS,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Wrap(
                                spacing: AppSpacing.s,
                                runSpacing: AppSpacing.xs,
                                crossAxisAlignment: WrapCrossAlignment.center,
                                children: [
                                  if (!detailMode)
                                    Text(
                                      title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontFamily: AppTypography.fontFamily,
                                        fontSize: compact ? 15 : 17,
                                        fontWeight: FontWeight.w700,
                                        color: context.chroma.textPrimary,
                                        height: 1.25,
                                      ),
                                    ),
                                  _StatusChip(
                                    key: needsYou
                                        ? const ValueKey(
                                            'agent-run-needs-you-chip',
                                          )
                                        : null,
                                    label: statusLabel,
                                    visual: chipVisual,
                                  ),
                                ],
                              ),
                              if (showProgress) ...[
                                const SizedBox(height: 4),
                                Text(
                                  progress,
                                  maxLines: compact ? 2 : 3,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontFamily: AppTypography.fontFamily,
                                    fontSize: 13,
                                    color: context.chroma.textSecondary,
                                    height: 1.4,
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ),
                    ),
                    if (!stackActions && headerActions != null) ...[
                      const SizedBox(width: AppSpacing.s),
                      headerActions!,
                    ],
                  ],
                );
                if (!stackActions) return heading;
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    heading,
                    const SizedBox(height: AppSpacing.xs),
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: headerActions!,
                    ),
                  ],
                );
              },
            ),
            if (progressMode is! AgentRunNoProgress) ...[
              const SizedBox(height: AppSpacing.s),
              AgentRunProgressBar(
                key: const ValueKey('agent-run-progress'),
                mode: progressMode,
                color: status.color,
                semanticsLabel: plan != null
                    ? l10n.agentRunPanePlanProgress(
                        plan.doneCount,
                        plan.totalCount,
                      )
                    : agentRunStatusLabel(l10n, state.status),
              ),
            ],
            const SizedBox(height: AppSpacing.s),
            Semantics(
              key: const ValueKey(ScenarioKeys.agentRunVitalsRow),
              container: true,
              child: Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.xs,
                children: [
                  if (plan != null)
                    detailMode
                        ? CapabilityTag(
                            label: l10n.agentRunPanePlanProgress(
                              plan.doneCount,
                              plan.totalCount,
                            ),
                          )
                        : _MetaChip(
                            icon: AppIcons.formatListNumbered,
                            label: l10n.agentRunPanePlanProgress(
                              plan.doneCount,
                              plan.totalCount,
                            ),
                          ),
                  detailMode
                      ? CapabilityTag(
                          label: l10n.agentRunDurationLabel(
                            formatAgentRunDuration(
                              elapsedOverride ?? vitals.elapsed,
                            ),
                          ),
                        )
                      : _MetaChip(
                          icon: AppIcons.timerOutlined,
                          label: l10n.agentRunDurationLabel(
                            formatAgentRunDuration(
                              elapsedOverride ?? vitals.elapsed,
                            ),
                          ),
                        ),
                  detailMode
                      ? CapabilityTag(
                          label: l10n.agentRunPaneSteps(vitals.stepCount),
                        )
                      : _MetaChip(
                          icon: AppIcons.formatListNumbered,
                          label: l10n.agentRunPaneSteps(vitals.stepCount),
                        ),
                  if (state.canCancel &&
                      vitals.toolIterationsUsed != null &&
                      vitals.maxToolIterations != null)
                    detailMode
                        ? CapabilityTag(
                            key: const ValueKey(ScenarioKeys.agentRunStepsChip),
                            label: l10n.agentRunStepsUsed(
                              vitals.toolIterationsUsed!,
                              vitals.maxToolIterations!,
                            ),
                          )
                        : _MetaChip(
                            keyValue: ScenarioKeys.agentRunStepsChip,
                            icon: AppIcons.tune,
                            label: l10n.agentRunStepsUsed(
                              vitals.toolIterationsUsed!,
                              vitals.maxToolIterations!,
                            ),
                          ),
                  if (vitals.totalTokens > 0)
                    detailMode
                        ? CapabilityTag(
                            label: l10n.agentRunPaneTokens(vitals.totalTokens),
                          )
                        : _MetaChip(
                            icon: AppIcons.dataObject,
                            label: l10n.agentRunPaneTokens(vitals.totalTokens),
                          ),
                  if (vitals.selfCheckVerdict == AgentRunSelfCheckVerdict.pass)
                    detailMode
                        ? CapabilityTag(label: l10n.agentRunPaneSelfChecked)
                        : _MetaChip(
                            icon: AppIcons.check,
                            label: l10n.agentRunPaneSelfChecked,
                          ),
                  if (vitals.selfCheckVerdict ==
                      AgentRunSelfCheckVerdict.revise)
                    detailMode
                        ? CapabilityTag(
                            label: l10n.agentRunPaneSelfCheckRevised,
                          )
                        : _MetaChip(
                            icon: AppIcons.refresh,
                            label: l10n.agentRunPaneSelfCheckRevised,
                          ),
                ],
              ),
            ),
            if (showResourceActions) ...[
              ...resourceStates,
              _ResourceActions(
                detailMode: detailMode,
                run: run,
                sources: sources,
                files: files,
                artifacts: artifacts,
                projectFileRevisions: projectFileRevisions,
                workspaceFilesReadOnly: workspaceFilesReadOnly,
                live: state.canCancel,
                onOpenSource: onOpenSource,
                onOpenWorkspaceFile: onOpenWorkspaceFile,
              ),
            ],
            if (showLifecycleControls) ...[
              const SizedBox(height: AppSpacing.s),
              _LifecycleActions(
                state: state,
                onRetryRequested: onRetryRequested,
                onCancelRequested: onCancelRequested,
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Statuses where the agent is actively working (not waiting on the user).
bool _isWorkingStatus(AgentRunFeatureStatus status) {
  return status == AgentRunFeatureStatus.queued ||
      status == AgentRunFeatureStatus.running ||
      status == AgentRunFeatureStatus.retrying;
}

/// Whether a live run is blocked on the user: a permission, browser step,
/// external-action review, connector sign-in, or a steering request.
bool agentRunNeedsUser(AgentRunTimelineState state) {
  if (!state.canCancel || state.status == AgentRunFeatureStatus.cancelling) {
    return false;
  }
  return state.needsConfirmation ||
      state.status == AgentRunFeatureStatus.waitingForFeedback ||
      state.permissionState.pendingRequests.isNotEmpty ||
      state.pendingExternalActionDrafts.isNotEmpty ||
      state.connectorAuthRecovery != null;
}

class _LatestArtifactPreviewCard extends ConsumerStatefulWidget {
  const _LatestArtifactPreviewCard({required this.run, required this.artifact});

  final AgentRun run;
  final AgentWorkspaceFile artifact;

  @override
  ConsumerState<_LatestArtifactPreviewCard> createState() =>
      _LatestArtifactPreviewCardState();
}

class _LatestArtifactPreviewCardState
    extends ConsumerState<_LatestArtifactPreviewCard> {
  late Future<AgentArtifactPreview?> _preview;

  @override
  void initState() {
    super.initState();
    _preview = _loadPreview();
  }

  @override
  void didUpdateWidget(_LatestArtifactPreviewCard oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.artifact.id != widget.artifact.id) {
      _preview = _loadPreview();
    }
  }

  Future<AgentArtifactPreview?> _loadPreview() {
    return ref
        .read(agentArtifactsControllerProvider)
        .preview(
          runId: widget.run.id,
          fileId: widget.artifact.id,
          maxChars: 400,
        );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, AppSpacing.s, 12, 0),
      child: Semantics(
        key: const ValueKey(ScenarioKeys.agentRunArtifactPreviewCard),
        button: true,
        label:
            '${l10n.agentRunPaneLatestArtifact}. ${widget.artifact.fileName}',
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: () => AgentArtifactBrowserSheet.show(
              context: context,
              run: widget.run,
            ),
            borderRadius: AppRadius.rM,
            child: AgentWorkbenchSurface(
              padding: const EdgeInsets.all(AppSpacing.s),
              borderRadius: AppRadius.rM,
              emphasized: true,
              child: FutureBuilder<AgentArtifactPreview?>(
                future: _preview,
                builder: (context, snapshot) {
                  final preview = snapshot.data;
                  final text = preview?.text?.trim();
                  return Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        l10n.agentRunPaneLatestArtifact,
                        style: AppTypography.badge.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.xs),
                      Row(
                        children: [
                          Icon(
                            AppIcons.saveOutlined,
                            size: 16,
                            color: context.chroma.accentInk,
                          ),
                          const SizedBox(width: AppSpacing.s),
                          Expanded(
                            child: Text(
                              widget.artifact.fileName,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: AppTypography.compactLabel.copyWith(
                                fontWeight: FontWeight.w600,
                                color: context.chroma.textSecondary,
                              ),
                            ),
                          ),
                          _PillText(
                            label: [
                              if (widget.artifact.mimeType?.trim().isNotEmpty ==
                                  true)
                                widget.artifact.mimeType!.split('/').last,
                              _formatArtifactBytes(widget.artifact.fileSize),
                            ].join(' · '),
                          ),
                        ],
                      ),
                      if (text != null && text.isNotEmpty) ...[
                        const SizedBox(height: AppSpacing.s),
                        Text(
                          text,
                          maxLines: 6,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.mono.copyWith(
                            color: context.chroma.textTertiary,
                            height: 1.35,
                          ),
                        ),
                      ],
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      ),
    );
  }
}

String _formatArtifactBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
}

class _LifecycleActions extends ConsumerWidget {
  const _LifecycleActions({
    required this.state,
    this.onRetryRequested,
    this.onCancelRequested,
  });

  final AgentRunTimelineState state;
  final Future<void> Function(AgentRun parentRun)? onRetryRequested;
  final Future<void> Function(String runSyncId)? onCancelRequested;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final run = state.run;
    if (run == null) return const SizedBox.shrink();
    final l10n = AppLocalizations.of(context)!;
    final vitals = AgentRunVitals.fromRun(run, state.steps);
    final canExtend =
        state.canCancel &&
        vitals.remainingToolIterations != null &&
        vitals.remainingToolIterations! <= 2;
    final canRetryCancelled = state.status == AgentRunFeatureStatus.cancelled;
    final hasActions = state.canCancel || canRetryCancelled;
    if (!hasActions) return const SizedBox.shrink();

    return Wrap(
      spacing: AppSpacing.s,
      runSpacing: AppSpacing.xs,
      children: [
        if (state.canCancel)
          OutlinedButton.icon(
            key: const ValueKey(ScenarioKeys.agentRunSteerButton),
            onPressed: state.status == AgentRunFeatureStatus.cancelling
                ? null
                : () => AgentRunControls.steer(
                    context: context,
                    ref: ref,
                    runSyncId: state.syncId,
                  ),
            icon: const Icon(AppIcons.tune, size: 14),
            label: Text(l10n.agentRunSteerAction),
            style: _compactButtonStyle(context),
          ),
        if (canExtend)
          OutlinedButton.icon(
            key: const ValueKey(ScenarioKeys.agentRunExtendButton),
            onPressed: () => AgentRunControls.extend(
              context: context,
              ref: ref,
              runSyncId: state.syncId,
            ),
            icon: const Icon(AppIcons.add, size: 14),
            label: Text(l10n.agentRunExtendAction),
            style: _compactButtonStyle(context),
          ),
        if (state.canCancel)
          OutlinedButton.icon(
            key: const ValueKey(ScenarioKeys.agentRunCancelButton),
            onPressed: state.status == AgentRunFeatureStatus.cancelling
                ? null
                : () => _cancelRun(context, ref),
            icon: const Icon(AppIcons.stopCircleOutlined, size: 14),
            label: Text(
              state.status == AgentRunFeatureStatus.cancelling
                  ? l10n.agentRunCancelling
                  : l10n.cancel,
            ),
            style: OutlinedButton.styleFrom(
              foregroundColor: context.chroma.danger,
              side: BorderSide(
                color: context.chroma.danger.withValues(alpha: 0.45),
              ),
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
              minimumSize: const Size(0, 44),
              visualDensity: VisualDensity.standard,
            ),
          ),
        if (canRetryCancelled)
          OutlinedButton.icon(
            key: const ValueKey(ScenarioKeys.agentRunRetryButton),
            onPressed: () => _retryCancelled(context, ref, run),
            icon: const Icon(AppIcons.refresh, size: 14),
            label: Text(l10n.retry),
            style: _compactButtonStyle(context),
          ),
      ],
    );
  }

  Future<void> _cancelRun(BuildContext context, WidgetRef ref) async {
    await AgentRunControls.confirmAndStop(
      context: context,
      ref: ref,
      runSyncId: state.syncId,
      onConfirmed: onCancelRequested,
    );
  }

  Future<void> _retryCancelled(
    BuildContext context,
    WidgetRef ref,
    AgentRun parentRun,
  ) async {
    final callback = onRetryRequested;
    if (callback != null) {
      await callback(parentRun);
      return;
    }
    final l10n = AppLocalizations.of(context)!;
    await _promptForNewRun(
      context: context,
      ref: ref,
      parentRun: parentRun,
      title: l10n.agentRunRetryTitle,
      description: l10n.agentRunRetryDescription,
      hint: l10n.agentRunRetryHint,
      startedMessage: l10n.agentRunRetryStarted,
    );
  }

  ButtonStyle _compactButtonStyle(BuildContext context) {
    return OutlinedButton.styleFrom(
      foregroundColor: context.chroma.accentInk,
      side: BorderSide(color: context.chroma.accentBorder),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
      minimumSize: const Size(0, 44),
      visualDensity: VisualDensity.standard,
    );
  }
}

// Reuse the workspace revision error/retry pattern. Each retry owns only the
// failed subscription; a failed source query cannot reload files or the run.
List<Widget> _resourceStates(
  WidgetRef ref,
  int runId,
  AsyncValue<List<AgentRunSource>> sources,
  AsyncValue<List<AgentWorkspaceFile>> files,
  AsyncValue<List<AgentRunProjectFileRevision>> revisions,
) {
  Widget state<T>(AsyncValue<T> value, String kind, VoidCallback retry) {
    return KeyedSubtree(
      key: ValueKey('agent-run-resource-state.$kind'),
      child: value.unwrapPrevious().view(
        data: (_) => const SizedBox.shrink(),
        event: LogEvents.uiSectionUnavailable,
        fields: {
          'entityKind': LogValue.token(kind),
          'run': LogValue.ref(LogRef.rowId(runId)),
        },
        style: AsyncErrorStyle.panel,
        onRetry: retry,
      ),
    );
  }

  return [
    state(
      sources,
      'agent_run_sources',
      () => ref.invalidate(agentRunSourcesProvider(runId)),
    ),
    state(
      files,
      'agent_run_workspace_files',
      () => ref.invalidate(agentRunWorkspaceFilesProvider(runId)),
    ),
    state(
      revisions,
      'agent_run_project_revisions',
      () => ref.invalidate(agentRunProjectFileRevisionsProvider(runId)),
    ),
  ];
}
