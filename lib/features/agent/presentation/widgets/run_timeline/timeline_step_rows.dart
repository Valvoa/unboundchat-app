// SPDX-License-Identifier: MIT
part of '../agent_run_timeline.dart';

// Step rows for the run timeline: consecutive same-activity steps collapse
// into one counted, expandable group, and each row expands to the sanitized
// audit details it already holds.

class _StepList extends StatelessWidget {
  const _StepList({
    required this.run,
    required this.steps,
    required this.compact,
    this.onOpenChildRun,
  });

  final AgentRun run;
  final List<AgentRunStep> steps;
  final bool compact;
  final void Function(String childRunSyncId)? onOpenChildRun;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final groups = _StepGroup.build(l10n, steps);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        AgentWorkbenchSectionLabel(
          label: l10n.agentTimelineTitle,
          icon: AppIcons.history,
        ),
        const SizedBox(height: 6),
        if (groups.isNotEmpty)
          Column(
            children: [
              for (var index = 0; index < groups.length; index++)
                _StepRailRow(
                  first: index == 0,
                  last: index == groups.length - 1,
                  child: groups[index].entries.length == 1
                      ? _StepRow(
                          key: ValueKey(
                            'step-row-${groups[index].entries.single.step.id}',
                          ),
                          run: run,
                          step: groups[index].entries.single.step,
                          display: groups[index].entries.single.display,
                          compact: compact,
                          onOpenChildRun: onOpenChildRun,
                        )
                      : _StepGroupRow(
                          key: ValueKey(
                            'step-group-${groups[index].entries.first.step.id}',
                          ),
                          run: run,
                          group: groups[index],
                          compact: compact,
                          onOpenChildRun: onOpenChildRun,
                        ),
                ),
            ],
          ),
      ],
    );
  }
}

class _StepRailRow extends StatelessWidget {
  const _StepRailRow({
    required this.first,
    required this.last,
    required this.child,
  });

  final bool first;
  final bool last;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (first && last) return child;
    return Stack(
      children: [
        PositionedDirectional(
          start: 8.5,
          top: first ? 13 : 0,
          bottom: last ? null : 0,
          height: last ? 13 : null,
          child: SizedBox(
            width: 1,
            child: ColoredBox(color: context.chroma.borderStrong),
          ),
        ),
        child,
      ],
    );
  }
}

/// One step with its display model, decoded once per build.
class _StepEntry {
  const _StepEntry(this.step, this.display);

  final AgentRunStep step;
  final _StepDisplay display;
}

/// Consecutive steps of the same activity kind, shown as one row.
///
/// Only friendly capability families and repeated orchestrator actions
/// group. Permission waits/denials, delegated subtasks, and unknown steps
/// always stay on their own row so a decision or a child run never hides
/// inside a collapsed group.
class _StepGroup {
  _StepGroup(this.key, this.entries);

  final String? key;
  final List<_StepEntry> entries;

  static List<_StepGroup> build(
    AppLocalizations l10n,
    List<AgentRunStep> steps,
  ) {
    final groups = <_StepGroup>[];
    for (final step in steps) {
      final display = _StepDisplay.from(l10n, step);
      final key = _delegationChildRunSyncId(step) == null
          ? display.groupKey
          : null;
      final previous = groups.isEmpty ? null : groups.last;
      if (key != null && previous != null && previous.key == key) {
        previous.entries.add(_StepEntry(step, display));
      } else {
        groups.add(_StepGroup(key, [_StepEntry(step, display)]));
      }
    }
    return groups;
  }

  AgentRunStep get last => entries.last.step;

  int get failedCount => entries
      .where((entry) => entry.step.status == AgentRunStepStatus.failed)
      .length;

  /// Running wins so a live group reads as live; otherwise the latest
  /// attempt decides (a failure followed by a successful retry is complete).
  AgentRunStepStatus get status {
    if (entries.any((e) => e.step.status == AgentRunStepStatus.running)) {
      return AgentRunStepStatus.running;
    }
    if (entries.any((e) => e.step.status == AgentRunStepStatus.queued)) {
      return AgentRunStepStatus.queued;
    }
    return last.status;
  }

  String title(AppLocalizations l10n) {
    final family = entries.last.display.family;
    final capability = last.capability;
    if (family != null) {
      if (status == AgentRunStepStatus.completed) {
        return agentActivityDoneLabel(l10n, capability: capability) ??
            entries.last.display.title;
      }
      return agentActivityLabel(l10n, action: '', capability: capability);
    }
    return entries.last.display.title;
  }

  Duration? get totalDuration {
    var total = Duration.zero;
    var any = false;
    for (final entry in entries) {
      final started = entry.step.startedAt;
      final completed = entry.step.completedAt;
      if (started == null || completed == null) continue;
      if (completed.isBefore(started)) continue;
      total += completed.difference(started);
      any = true;
    }
    return any ? total : null;
  }
}

class _StepGroupRow extends StatefulWidget {
  const _StepGroupRow({
    super.key,
    required this.run,
    required this.group,
    required this.compact,
    this.onOpenChildRun,
  });

  final AgentRun run;
  final _StepGroup group;
  final bool compact;
  final void Function(String childRunSyncId)? onOpenChildRun;

  @override
  State<_StepGroupRow> createState() => _StepGroupRowState();
}

class _StepGroupRowState extends State<_StepGroupRow> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final group = widget.group;
    final status = group.status;
    final visual = _StatusVisual.forStep(
      context,
      status,
      group.entries.last.display,
    );
    final title = group.title(l10n);
    final count = group.entries.length;
    final countLabel = l10n.agentRunPaneSteps(count);
    final failed = group.failedCount;
    final failedLabel = failed == 0
        ? null
        : l10n.agentRunStepGroupFailed(failed);
    final duration = group.totalDuration;
    final timing = duration == null
        ? null
        : l10n.agentRunStepDuration(_formatDuration(duration));
    final statusLabel = _stepStatusLabel(l10n, status);
    final toggleLabel = _expanded
        ? l10n.agentRunPaneCollapse
        : l10n.agentRunPaneExpand;
    return Padding(
      padding: EdgeInsets.only(bottom: widget.compact ? 4 : 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Semantics(
            key: ValueKey(
              '${ScenarioKeys.agentRunStepRowPrefix}.group.${group.entries.first.step.id}',
            ),
            container: true,
            button: true,
            expanded: _expanded,
            excludeSemantics: true,
            label: [title, countLabel, statusLabel, ?failedLabel].join('. '),
            hint: toggleLabel,
            onTap: _toggle,
            child: InkWell(
              onTap: _toggle,
              borderRadius: AppRadius.rS,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Padding(
                        padding: const EdgeInsets.only(top: 2),
                        child: _StatusDot(visual: visual, small: true),
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Wrap(
                              spacing: AppSpacing.s,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                if (group.entries.first.step.capability
                                    case final capability?)
                                  Text(
                                    capability,
                                    style: AppTypography.mono.copyWith(
                                      fontSize: 11.5,
                                      color: context.chroma.textPrimary,
                                    ),
                                  ),
                                Text(
                                  title,
                                  maxLines: widget.compact ? 1 : 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: _stepTitleStyle(context),
                                ),
                                _CountBadge(count: count),
                                _StatusChip(
                                  label: statusLabel,
                                  visual: visual,
                                  compact: true,
                                ),
                              ],
                            ),
                            if (failedLabel != null) ...[
                              const SizedBox(height: 3),
                              Text(
                                failedLabel,
                                style: AppTypography.supporting.copyWith(
                                  color: context.chroma.danger,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ),
                      if (timing != null)
                        Text(
                          timing,
                          style: AppTypography.mono.copyWith(
                            fontSize: 11.5,
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      const SizedBox(width: AppSpacing.xs),
                      Icon(
                        _expanded ? AppIcons.expandLess : AppIcons.expandMore,
                        size: 16,
                        color: context.chroma.textTertiary,
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
          if (_expanded)
            Padding(
              padding: const EdgeInsetsDirectional.only(start: 26, top: 2),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  for (final entry in group.entries)
                    _StepRow(
                      key: ValueKey('step-row-${entry.step.id}'),
                      run: widget.run,
                      step: entry.step,
                      display: entry.display,
                      compact: widget.compact,
                      onOpenChildRun: widget.onOpenChildRun,
                    ),
                ],
              ),
            ),
        ],
      ),
    );
  }

  void _toggle() => setState(() => _expanded = !_expanded);
}

class _CountBadge extends StatelessWidget {
  const _CountBadge({required this.count});

  final int count;

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
        decoration: BoxDecoration(
          color: context.chroma.surfaceRaised,
          borderRadius: AppRadius.rPill,
          border: Border.all(color: context.chroma.borderStrong),
        ),
        child: Text(
          '$count',
          style: AppTypography.compactLabel.copyWith(
            fontWeight: FontWeight.w600,
            color: context.chroma.textSecondary,
          ),
        ),
      ),
    );
  }
}

TextStyle _stepTitleStyle(BuildContext context) {
  return AppTypography.controlValue.copyWith(
    color: context.chroma.textSecondary,
    height: 1.3,
  );
}

class _StepRow extends ConsumerStatefulWidget {
  const _StepRow({
    super.key,
    required this.run,
    required this.step,
    required this.display,
    required this.compact,
    this.onOpenChildRun,
  });

  final AgentRun run;
  final AgentRunStep step;
  final _StepDisplay display;
  final bool compact;
  final void Function(String childRunSyncId)? onOpenChildRun;

  @override
  ConsumerState<_StepRow> createState() => _StepRowState();
}

class _StepRowState extends ConsumerState<_StepRow> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final step = widget.step;
    final display = widget.display;
    final compact = widget.compact;
    final visual = _StatusVisual.forStep(context, step.status, display);
    final timing = _stepTimingLabel(l10n, step);
    final childRunSyncId = _delegationChildRunSyncId(step);
    final childTimeline = childRunSyncId == null
        ? null
        : ref
              .watch(agentRunTimelineProvider(childRunSyncId))
              .maybeWhen(data: (value) => value, orElse: () => null);
    final childRun = childTimeline?.run;
    final childStatus = childRun == null
        ? null
        : agentRunFeatureStatusFromRaw(childRun.status);
    final extraDetails = display.expandedLines(l10n);
    final expandable = extraDetails.isNotEmpty;
    final expanded = expandable && _expanded;
    final statusLabel = _stepStatusLabel(l10n, step.status);
    final summary = Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: _StatusDot(visual: visual, small: true),
        ),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Wrap(
                spacing: AppSpacing.s,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  if (step.capability case final capability?)
                    Text(
                      capability,
                      style: AppTypography.mono.copyWith(
                        fontSize: 11.5,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  Text(
                    display.title,
                    maxLines: compact ? 1 : 2,
                    overflow: TextOverflow.ellipsis,
                    style: _stepTitleStyle(context),
                  ),
                  _StatusChip(
                    label: statusLabel,
                    visual: visual,
                    compact: true,
                  ),
                ],
              ),
              if (display.detail != null) ...[
                const SizedBox(height: 3),
                Text(
                  display.detail!,
                  maxLines: expanded ? null : (compact ? 1 : 2),
                  overflow: expanded ? null : TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ],
              if (display.recoveryHint != null) ...[
                const SizedBox(height: 4),
                Text(
                  display.recoveryHint!,
                  maxLines: expanded ? null : (compact ? 1 : 2),
                  overflow: expanded ? null : TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: step.status == AgentRunStepStatus.failed
                        ? context.chroma.danger
                        : context.chroma.warning,
                  ),
                ),
              ],
            ],
          ),
        ),
        if (timing != null)
          Text(
            timing,
            style: AppTypography.mono.copyWith(
              fontSize: 11.5,
              color: context.chroma.textTertiary,
            ),
          ),
        if (expandable) ...[
          const SizedBox(width: AppSpacing.xs),
          Padding(
            padding: const EdgeInsets.only(top: 2),
            child: Icon(
              expanded ? AppIcons.expandLess : AppIcons.expandMore,
              size: 16,
              color: context.chroma.textTertiary,
            ),
          ),
        ],
      ],
    );
    final semanticsLabel =
        '${display.title}. $statusLabel'
        '${display.detail == null ? '' : '. ${display.detail}'}'
        '${display.recoveryHint == null ? '' : '. ${display.recoveryHint}'}';
    return Semantics(
      key: ValueKey('${ScenarioKeys.agentRunStepRowPrefix}.${step.id}'),
      container: true,
      child: Padding(
        padding: EdgeInsets.only(bottom: compact ? 4 : 6),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  if (expandable)
                    Semantics(
                      button: true,
                      expanded: expanded,
                      excludeSemantics: true,
                      label: semanticsLabel,
                      hint: expanded
                          ? l10n.agentRunPaneCollapse
                          : l10n.agentRunPaneExpand,
                      onTap: _toggle,
                      child: InkWell(
                        key: ValueKey('step-row-toggle-${step.id}'),
                        onTap: _toggle,
                        borderRadius: AppRadius.rS,
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 44),
                          child: Padding(
                            padding: const EdgeInsets.symmetric(vertical: 4),
                            child: summary,
                          ),
                        ),
                      ),
                    )
                  else
                    Semantics(
                      label: semanticsLabel,
                      excludeSemantics: true,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 4),
                        child: summary,
                      ),
                    ),
                  if (expanded)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(
                        start: 26,
                        top: 2,
                        bottom: 4,
                      ),
                      child: _StepDetails(lines: extraDetails),
                    ),
                  if (childRunSyncId != null) ...[
                    const SizedBox(height: AppSpacing.xs),
                    Padding(
                      padding: const EdgeInsetsDirectional.only(start: 26),
                      child: _SubagentLane(
                        childRunSyncId: childRunSyncId,
                        childState: childTimeline,
                        childStatus: childStatus,
                        onOpenChildRun: widget.onOpenChildRun,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            if (_isArtifactWritingStep(step)) ...[
              const SizedBox(width: AppSpacing.xs),
              Semantics(
                button: true,
                label: l10n.agentRunOpenArtifact,
                child: IconButton(
                  key: ValueKey(
                    '${ScenarioKeys.agentRunArtifactStepOpenPrefix}.${step.id}',
                  ),
                  tooltip: l10n.agentRunOpenArtifact,
                  onPressed: () => AgentArtifactBrowserSheet.show(
                    context: context,
                    run: widget.run,
                  ),
                  icon: Icon(
                    AppIcons.openInFull,
                    size: 18,
                    color: context.chroma.accent,
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  void _toggle() => setState(() => _expanded = !_expanded);
}

/// A labelled line in an expanded step. Every value already exists in the
/// step's sanitized audit metadata; nothing new is decoded or persisted.
class _StepDetailLine {
  const _StepDetailLine({required this.icon, required this.text});

  final IconData icon;
  final String text;
}

class _StepDetails extends StatelessWidget {
  const _StepDetails({required this.lines});

  final List<_StepDetailLine> lines;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s,
        vertical: 6,
      ),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final line in lines)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      line.icon,
                      size: 13,
                      color: context.chroma.textTertiary,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      line.text,
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textSecondary,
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
