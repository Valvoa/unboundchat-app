// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../data/providers/agent_memory_provider.dart';
import '../../data/providers/agent_run_history_provider.dart';
import '../../data/providers/agent_run_state_provider.dart';
import '../../domain/agent_memory.dart';
import '../../domain/runtime/runtime_run_visibility.dart';
import '../../../chat/presentation/providers/chat_providers.dart'
    show liveConversationProvider;
import '../../../assistant_hub/presentation/screens/assistant_hub_screen.dart';
import 'agent_run_status_visuals.dart';
import 'agent_run_timeline.dart';
import 'runtime_v2/runtime_run_detail.dart';

class AgentRunDetailSheet extends ConsumerWidget {
  const AgentRunDetailSheet({super.key, required this.runId});

  final int runId;

  static Future<void> show({
    required BuildContext context,
    required int runId,
  }) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) =>
          SafeArea(top: false, child: AgentRunDetailSheet(runId: runId)),
    );
  }

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final detail = ref.watch(agentRunDetailProvider(runId));
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentRunDetailSheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.88,
        ),
        child: detail.when(
          data: (state) => state == null
              ? _SheetMessage(message: l10n.agentChatRunMissing)
              : _DetailBody(state: state),
          loading: () => _SheetMessage(message: l10n.agentRunTimelineLoading),
          error: (error, stack) {
            AppLogger.instance.event(
              LogEvents.agentRunDetailLoadFailed,
              fields: asyncReadFailureFields(error),
              error: error,
              stackTrace: stack,
            );
            return _SheetMessage(message: l10n.agentRunTimelineError);
          },
        ),
      ),
    );
  }
}

class _DetailBody extends ConsumerWidget {
  const _DetailBody({required this.state});

  final AgentRunDetailState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _Header(state: state, onClose: () => Navigator.pop(context)),
        Divider(height: 1, color: context.chroma.borderSubtle),
        Flexible(
          child: ListView(
            shrinkWrap: true,
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.m,
              AppSpacing.l,
              AppSpacing.l,
            ),
            children: [
              _MetaLine(state: state),
              // Child, review and curator runs keep the kernel-step
              // timeline: their transcripts live in their own sessions.
              if (state.run.runType == runtimeV2LiveRunType)
                RuntimeRunDetailBody(runSyncId: state.syncId)
              else
                AgentRunTimeline(
                  runSyncId: state.syncId,
                  compact: false,
                  showFinalResult: true,
                  showLifecycleControls: true,
                  showPermissionControls: true,
                  // The detail sheet is a review surface: workspace files stay
                  // read-only here, matching the pre-pane sheet's behavior.
                  workspaceFilesReadOnly: true,
                  onOpenChildRun: (syncId) =>
                      _openChildRun(context, ref, syncId),
                ),
              // Older AgentMemory rows were moved to the archive. The v2
              // memory tab cannot filter that archive by run.
              if (state.run.runType == runtimeV2LiveRunType)
                _RunMemoryLink(state: state),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _openChildRun(
    BuildContext context,
    WidgetRef ref,
    String syncId,
  ) async {
    final child = await ref.read(agentRunBySyncIdProvider(syncId).future);
    if (child == null || !context.mounted) return;
    await AgentRunDetailSheet.show(context: context, runId: child.id);
  }
}

class _Header extends ConsumerWidget {
  const _Header({required this.state, required this.onClose});

  final AgentRunDetailState state;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final conversationId = state.run.conversationId;
    final conversation = conversationId == null
        ? null
        : ref.watch(liveConversationProvider(conversationId)).value;
    final currentTitle = conversation?.isDeleted == false
        ? conversation!.title.trim()
        : '';
    final title = currentTitle.isNotEmpty
        ? currentTitle
        : state.run.title.trim().isNotEmpty
        ? state.run.title.trim()
        : l10n.agentRunUntitled;
    // Agrees with the run banner below: no answer at the limit is "Stopped".
    final timeLimitStop = agentRunStoppedAtTimeLimit(
      state.run.status,
      agentRunStatusReasonFromPersistedRun(state.run),
    );
    final color = agentRunStatusColor(
      context,
      state.status,
      timeLimitStop: timeLimitStop,
    );
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  l10n.agentRunDetailTitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.screenTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  title,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.controlValue.copyWith(
                    color: context.chroma.textSecondary,
                  ),
                ),
                const SizedBox(height: 3),
                Row(
                  children: [
                    Container(
                      width: 6,
                      height: 6,
                      decoration: BoxDecoration(
                        color: color,
                        borderRadius: AppRadius.rXS,
                      ),
                    ),
                    const SizedBox(width: 6),
                    Flexible(
                      child: Text(
                        agentRunStatusLabel(
                          l10n,
                          state.status,
                          timeLimitStop: timeLimitStop,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
          IconButton(
            tooltip: MaterialLocalizations.of(context).closeButtonTooltip,
            onPressed: onClose,
            icon: Icon(AppIcons.close, color: context.chroma.textTertiary),
          ),
        ],
      ),
    );
  }
}

class _MetaLine extends StatelessWidget {
  const _MetaLine({required this.state});

  final AgentRunDetailState state;

  @override
  Widget build(BuildContext context) {
    final completedAt = state.completedAt;
    final parts = <String>[
      if (completedAt != null)
        formatAgentRunDuration(completedAt.difference(state.createdAt)),
      '${AppLocalizations.of(context)!.agentRunStepStarted}: '
          '${_formatDateTime(context, state.createdAt)}',
    ];
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Text(
        parts.join(' · '),
        style: AppTypography.supporting.copyWith(
          color: context.chroma.textDisabled,
        ),
      ),
    );
  }
}

class _RunMemoryLink extends ConsumerWidget {
  const _RunMemoryLink({required this.state});

  final AgentRunDetailState state;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final filter = AgentMemoryFilter(sourceAgentRunId: state.id);
    return ref
        .watch(agentMemoriesProvider(filter))
        .view(
          data: (rows) {
            if (rows.isEmpty) return const SizedBox.shrink();
            return Align(
              alignment: Alignment.centerLeft,
              child: Semantics(
                button: true,
                label: l10n.agentMemoryRunLink(rows.length),
                child: TextButton.icon(
                  key: const ValueKey(ScenarioKeys.agentRunMemoryButton),
                  onPressed: () => context.pushRoute(
                    AssistantHubRoute(
                      tab: AssistantHubTab.memories.name,
                      sourceAgentRunId: state.id,
                    ),
                  ),
                  icon: const Icon(AppIcons.memory, size: 14),
                  label: Text(l10n.agentMemoryRunLink(rows.length)),
                ),
              ),
            );
          },
          loading: () => const SizedBox.shrink(),
          event: LogEvents.uiSectionUnavailable,
          fields: {'section': LogValue.token('agent_run_memory_link')},
          invisibleBecause:
              'optional_link_memories_hub_reports_its_own_failure',
        );
  }
}

class _SheetMessage extends StatelessWidget {
  const _SheetMessage({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Row(
        children: [
          Icon(
            AppIcons.infoOutline,
            size: 18,
            color: context.chroma.textTertiary,
          ),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              message,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.textSecondary,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

String _formatDateTime(BuildContext context, DateTime value) {
  final local = value.toLocal();
  final material = MaterialLocalizations.of(context);
  final media = MediaQuery.maybeOf(context);
  final time = material.formatTimeOfDay(
    TimeOfDay.fromDateTime(local),
    alwaysUse24HourFormat: media?.alwaysUse24HourFormat ?? false,
  );
  return '${material.formatShortDate(local)} $time';
}
