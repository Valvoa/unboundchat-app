// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart' show AgentRun;
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../agent/data/providers/agent_run_state_provider.dart';
import '../../../agent/presentation/widgets/agent_run_detail_sheet.dart';
import '../../../agent/presentation/widgets/agent_run_timeline.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Collapsible deep-research log on assistant messages.
class ResearchProgressSection extends ConsumerStatefulWidget {
  final String researchLog;
  final int stepCount;
  final int sourceCount;
  final String? agentRunSyncId;

  /// v2 adaptive research fields (all nullable for compat).
  final int? roundCount;
  final int? confidence;
  final List<String>? remainingGaps;
  final bool? earlyExit;

  final void Function(String refinement)? onRefineResearch;

  const ResearchProgressSection({
    super.key,
    this.researchLog = '',
    this.stepCount = 0,
    this.sourceCount = 0,
    this.agentRunSyncId,
    this.roundCount,
    this.confidence,
    this.remainingGaps,
    this.earlyExit,
    this.onRefineResearch,
  });

  @override
  ConsumerState<ResearchProgressSection> createState() =>
      _ResearchProgressSectionState();
}

class _ResearchProgressSectionState
    extends ConsumerState<ResearchProgressSection>
    with SingleTickerProviderStateMixin {
  bool _isExpanded = false;
  late AnimationController _expandController;
  late Animation<double> _expandAnimation;

  @override
  void initState() {
    super.initState();
    _expandController = AnimationController(
      vsync: this,
      duration: AppMotion.med,
    );
    _expandAnimation = CurvedAnimation(
      parent: _expandController,
      curve: AppMotion.easeOut,
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncToggle(context, _expandController, active: _isExpanded);
  }

  @override
  void dispose() {
    _expandController.dispose();
    super.dispose();
  }

  void _toggle() {
    setState(() {
      _isExpanded = !_isExpanded;
      AppMotion.syncToggle(context, _expandController, active: _isExpanded);
    });
  }

  bool get _isV2 => widget.roundCount != null;

  bool get _hasAgentRun =>
      widget.agentRunSyncId != null && widget.agentRunSyncId!.isNotEmpty;

  Color _confidenceColor(int confidence) {
    if (confidence >= 80) return context.chroma.success;
    if (confidence >= 50) return context.chroma.warning;
    return context.chroma.danger;
  }

  void _showRefineDialog() {
    final l10n = AppLocalizations.of(context)!;
    final controller = TextEditingController();
    showDialog(
      context: context,
      builder: (ctx) => AlertDialog(
        scrollable: true,
        backgroundColor: context.chroma.surface,
        surfaceTintColor: Colors.transparent,
        title: Text(
          l10n.deepResearchRefineTitle,
          style: TextStyle(color: context.chroma.textPrimary),
        ),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              l10n.deepResearchRefineCreatesNewRun,
              style: TextStyle(
                color: context.chroma.textSecondary,
                height: 1.35,
              ),
            ),
            const SizedBox(height: AppSpacing.m),
            Semantics(
              textField: true,
              label: l10n.deepResearchRefineInputLabel,
              hint: l10n.deepResearchRefineHint,
              child: TextField(
                controller: controller,
                autofocus: true,
                cursorColor: context.chroma.accent,
                style: TextStyle(color: context.chroma.textPrimary),
                decoration: InputDecoration(
                  hintText: l10n.deepResearchRefineHint,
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
            onPressed: () => Navigator.pop(ctx),
            child: Text(
              l10n.cancel,
              style: TextStyle(color: context.chroma.textSecondary),
            ),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: context.chroma.accent,
            ),
            onPressed: () {
              final text = controller.text.trim();
              Navigator.pop(ctx);
              if (text.isNotEmpty) {
                widget.onRefineResearch?.call(text);
              }
            },
            child: Text(l10n.deepResearchRefineAction),
          ),
        ],
      ),
    );
  }

  Future<void> _openRunDetail(int runId) {
    return AgentRunDetailSheet.show(context: context, runId: runId);
  }

  Future<void> _openChildRun(String syncId) async {
    final child = await runGuardedAction<AgentRun?>(
      context,
      event: LogEvents.agentRunDetailOpenFailed,
      action: () => ref.read(agentRunBySyncIdProvider(syncId).future),
      failureMessage: (l10n) => l10n.unknownError,
    );
    if (child == null || !mounted) return;
    await _openRunDetail(child.id);
  }

  void _openChildRunHandled(String syncId) {
    unawaited(
      _openChildRun(syncId).catchError((Object error, StackTrace stackTrace) {
        AppLogger.instance.event(
          LogEvents.agentRunDetailOpenFailed,
          error: error,
          stackTrace: stackTrace,
        );
      }),
    );
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final runAsync = _hasAgentRun
        ? ref.watch(agentRunBySyncIdProvider(widget.agentRunSyncId!))
        : null;
    final runId = runAsync?.maybeWhen(
      data: (run) => run?.id,
      orElse: () => null,
    );
    final timelineAsync = _hasAgentRun
        ? ref.watch(agentRunTimelineProvider(widget.agentRunSyncId!))
        : null;
    final timeline = timelineAsync?.maybeWhen(
      data: (state) => state,
      orElse: () => null,
    );
    final sourcesAsync = runId == null
        ? null
        : ref.watch(agentRunSourcesProvider(runId));
    final sourceCount = sourcesAsync?.maybeWhen(
      data: (sources) => sources.length,
      orElse: () => widget.sourceCount,
    );
    final stepCount = timeline?.steps.length ?? widget.stepCount;

    return Container(
      margin: const EdgeInsets.only(bottom: AppSpacing.s),
      decoration: BoxDecoration(
        color: context.chroma.surface,
        borderRadius: BorderRadius.circular(AppRadius.m),
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            button: true,
            toggled: _isExpanded,
            label: l10n.research,
            hint: _isExpanded
                ? l10n.researchProgressCollapseHint
                : l10n.researchProgressExpandHint,
            child: Material(
              color: Colors.transparent,
              child: InkWell(
                onTap: _toggle,
                borderRadius: BorderRadius.circular(AppRadius.m),
                hoverColor: context.chroma.surfaceRaised,
                child: Padding(
                  padding: const EdgeInsets.all(AppSpacing.m),
                  child: Row(
                    children: [
                      Container(
                        padding: const EdgeInsets.all(6),
                        decoration: BoxDecoration(
                          color: context.chroma.successContainer,
                          borderRadius: BorderRadius.circular(8),
                          border: Border.all(
                            color: context.chroma.success.withValues(
                              alpha: 0.45,
                            ),
                          ),
                        ),
                        child: Icon(
                          AppIcons.deepResearch,
                          size: 14,
                          color: context.chroma.success,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Row(
                              children: [
                                Text(
                                  l10n.research,
                                  style: TextStyle(
                                    fontFamily: AppTypography.fontFamily,
                                    fontSize: 13,
                                    fontWeight: FontWeight.w600,
                                    color: context.chroma.success,
                                  ),
                                ),
                                if (_isV2 && widget.confidence != null) ...[
                                  const SizedBox(width: AppSpacing.s),
                                  _ConfidenceChip(
                                    confidence: widget.confidence!,
                                    color: _confidenceColor(widget.confidence!),
                                  ),
                                ],
                              ],
                            ),
                            Text(
                              _isV2
                                  ? l10n.researchProgressRoundsSources(
                                      widget.roundCount ?? 0,
                                      sourceCount ?? widget.sourceCount,
                                    )
                                  : l10n.researchProgressStepsSources(
                                      stepCount,
                                      sourceCount ?? widget.sourceCount,
                                    ),
                              style: AppTypography.mono.copyWith(
                                fontSize: 11,
                                color: context.chroma.textTertiary,
                              ),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                            if (_hasAgentRun)
                              Text(
                                l10n.agentResearchLocalRun,
                                style: AppTypography.mono.copyWith(
                                  fontSize: 11,
                                  color: context.chroma.textDisabled,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                          ],
                        ),
                      ),
                      if (_hasAgentRun) ...[
                        const SizedBox(width: AppSpacing.xs),
                        Semantics(
                          button: true,
                          label: l10n.researchProgressOpenRunSemantic,
                          child: IconButton(
                            tooltip: l10n.agentChatRunOpen,
                            onPressed: runId == null
                                ? null
                                : () => _openRunDetail(runId),
                            icon: Icon(
                              AppIcons.openInNew,
                              size: 16,
                              color: runId == null
                                  ? context.chroma.textDisabled
                                  : context.chroma.success,
                            ),
                          ),
                        ),
                      ],
                      RotationTransition(
                        turns: Tween(
                          begin: 0.0,
                          end: 0.5,
                        ).animate(_expandAnimation),
                        child: Icon(
                          AppIcons.expandMore,
                          color: context.chroma.textTertiary,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          SizeTransition(
            sizeFactor: _expandAnimation,
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Divider(height: 1, color: context.chroma.borderSubtle),
                if (_isV2 &&
                    widget.remainingGaps != null &&
                    widget.remainingGaps!.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 12, 12, 0),
                    child: Wrap(
                      spacing: 6,
                      runSpacing: 4,
                      children: [
                        Text(
                          l10n.researchProgressGapsLabel,
                          style: TextStyle(
                            fontFamily: AppTypography.fontFamily,
                            fontSize: 11,
                            color: context.chroma.textTertiary,
                          ),
                        ),
                        for (final gap in widget.remainingGaps!)
                          Container(
                            padding: const EdgeInsets.symmetric(
                              horizontal: 8,
                              vertical: 3,
                            ),
                            decoration: BoxDecoration(
                              color: context.chroma.surfaceRaised,
                              borderRadius: AppRadius.rPill,
                              border: Border.all(
                                color: context.chroma.borderSubtle,
                              ),
                            ),
                            child: Text(
                              gap,
                              style: TextStyle(
                                fontFamily: AppTypography.fontFamily,
                                fontSize: 11,
                                color: context.chroma.textSecondary,
                              ),
                            ),
                          ),
                      ],
                    ),
                  ),
                if (_hasAgentRun)
                  AgentRunTimeline(
                    runSyncId: widget.agentRunSyncId!,
                    compact: true,
                    showFinalResult: false,
                    onOpenChildRun: _openChildRunHandled,
                  ),
                if (widget.researchLog.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.all(AppSpacing.m),
                    child: SelectableText(
                      widget.researchLog,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textSecondary,
                        height: 1.5,
                      ),
                    ),
                  ),
                if (widget.onRefineResearch != null)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                    child: Semantics(
                      button: true,
                      label: l10n.deepResearchRefineSemantic,
                      child: OutlinedButton.icon(
                        key: const ValueKey(
                          ScenarioKeys.deepResearchRefineButton,
                        ),
                        onPressed: _showRefineDialog,
                        icon: Icon(
                          Icons.refresh,
                          size: 14,
                          color: context.chroma.success,
                        ),
                        label: Text(
                          l10n.deepResearchRefineButton,
                          style: TextStyle(color: context.chroma.success),
                        ),
                        style: OutlinedButton.styleFrom(
                          side: BorderSide(
                            color: context.chroma.success.withValues(
                              alpha: 0.45,
                            ),
                          ),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 12,
                            vertical: 6,
                          ),
                          minimumSize: Size.zero,
                          tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                        ),
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

class _ConfidenceChip extends StatelessWidget {
  final int confidence;
  final Color color;

  const _ConfidenceChip({required this.confidence, required this.color});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.15),
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: color.withValues(alpha: 0.45)),
      ),
      child: Text(
        '$confidence%',
        style: TextStyle(
          fontFamily: 'JetBrainsMono',
          fontSize: 10,
          fontWeight: FontWeight.w600,
          color: color,
        ),
      ),
    );
  }
}
