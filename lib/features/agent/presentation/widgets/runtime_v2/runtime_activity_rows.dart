// SPDX-License-Identifier: MIT
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'package:url_launcher/url_launcher.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/app_icons.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/spacing.dart';
import '../../../../../core/config/typography.dart';
import '../../../../../core/utils/utf16_sanitizer.dart';
import '../../../../../services/logging/log_events.dart';
import '../../../../../shared/utils/guarded_action.dart';
import '../../../domain/runtime/session_message.dart';
import '../../../domain/runtime/todo_item.dart';
import '../agent_timeline_node.dart';
import '../browser_live/agent_browser_live_dot.dart';
import 'runtime_activity_feed.dart';
import 'runtime_activity_keys.dart';
import 'runtime_activity_labels.dart';
import 'runtime_tool_result_preview.dart';

/// Longest result excerpt rendered inline; the model saw the whole thing.
const _maxResultChars = 1600;

/// Longest single argument value rendered inline.
const _maxArgumentChars = 280;

/// The activity rows of one turn, oldest first.
class RuntimeActivityList extends StatelessWidget {
  /// Creates the list.
  const RuntimeActivityList({super.key, required this.items});

  /// Rows to render.
  final List<RuntimeActivityItem> items;

  @override
  Widget build(BuildContext context) {
    final nodeIndices = [
      for (var i = 0; i < items.length; i++)
        if (items[i] is RuntimeToolActivityItem ||
            items[i] is RuntimeSearchActivityItem)
          i,
    ];
    final firstNode = nodeIndices.isEmpty ? -1 : nodeIndices.first;
    final lastNode = nodeIndices.isEmpty ? -1 : nodeIndices.last;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (var i = 0; i < items.length; i++)
          _RuntimeRailRow(
            connected:
                firstNode >= 0 &&
                firstNode != lastNode &&
                i >= firstNode &&
                i <= lastNode,
            first: i == firstNode,
            last: i == lastNode,
            child: switch (items[i]) {
              RuntimeToolActivityItem() => RuntimeToolActivityRow(
                key: ValueKey(RuntimeActivityKeys.row(items[i].key)),
                item: items[i] as RuntimeToolActivityItem,
              ),
              RuntimeSearchActivityItem() => RuntimeSearchActivityRow(
                key: ValueKey(RuntimeActivityKeys.row(items[i].key)),
                item: items[i] as RuntimeSearchActivityItem,
              ),
              RuntimeNarrationItem() => _NarrationRow(
                key: ValueKey(RuntimeActivityKeys.row(items[i].key)),
                text: (items[i] as RuntimeNarrationItem).text,
              ),
              RuntimeSteerItem() => _NoteRow(
                key: ValueKey(RuntimeActivityKeys.row(items[i].key)),
                icon: AppIcons.chatBubbleOutline,
                label: AppLocalizations.of(context)!.runtimeActivitySteer,
                detail: (items[i] as RuntimeSteerItem).text,
              ),
              RuntimeCompactionItem() => _NoteRow(
                key: ValueKey(RuntimeActivityKeys.row(items[i].key)),
                icon: AppIcons.layers,
                label: AppLocalizations.of(context)!.runtimeActivityCompacted,
              ),
            },
          ),
      ],
    );
  }
}

class _RuntimeRailRow extends StatelessWidget {
  const _RuntimeRailRow({
    required this.connected,
    required this.first,
    required this.last,
    required this.child,
  });

  final bool connected;
  final bool first;
  final bool last;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (!connected) return child;
    return Stack(
      children: [
        PositionedDirectional(
          start: 8.5,
          top: first ? 22 : 0,
          bottom: last ? null : 0,
          height: last ? 22 : null,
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

/// One tool row: a human title, a status, and expandable details.
class RuntimeToolActivityRow extends StatefulWidget {
  /// Creates the row.
  const RuntimeToolActivityRow({super.key, required this.item});

  /// The calls this row summarizes.
  final RuntimeToolActivityItem item;

  @override
  State<RuntimeToolActivityRow> createState() => _RuntimeToolActivityRowState();
}

class _RuntimeToolActivityRowState extends State<RuntimeToolActivityRow> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final item = widget.item;
    final title = runtimeToolActivityTitle(l10n, item);
    final status = item.status;
    final grouped = item.calls.length > 1;
    final cellStopped =
        status == RuntimeActivityStatus.unknown &&
        item.calls.every(
          (call) => call.codeTimedOut && call.effect == SessionEffect.none,
        );
    return _ExpandableRow(
      expanded: _expanded,
      onToggle: () => setState(() => _expanded = !_expanded),
      title: title,
      status: status,
      cellStopped: cellStopped,
      toolName: item.toolName,
      trailing: _StatusTrail(
        status: status,
        duration: item.duration,
        count: grouped ? item.calls.length : null,
        cellStopped: cellStopped,
      ),
      semanticsValue: cellStopped
          ? title
          : runtimeActivityStatusLabel(l10n, status),
      details: grouped
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (final call in item.calls)
                  _GroupedCallEntry(key: ValueKey(call.toolCallId), call: call),
              ],
            )
          : _CallDetails(call: item.calls.single),
    );
  }
}

/// A provider web-search row: the queries, then the sources the answer cited.
class RuntimeSearchActivityRow extends StatefulWidget {
  /// Creates the row.
  const RuntimeSearchActivityRow({super.key, required this.item});

  /// The search to render.
  final RuntimeSearchActivityItem item;

  @override
  State<RuntimeSearchActivityRow> createState() =>
      _RuntimeSearchActivityRowState();
}

class _RuntimeSearchActivityRowState extends State<RuntimeSearchActivityRow> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final item = widget.item;
    final status = item.live
        ? RuntimeActivityStatus.running
        : RuntimeActivityStatus.done;
    return _ExpandableRow(
      expanded: _expanded,
      onToggle: () => setState(() => _expanded = !_expanded),
      title: runtimeSearchTitle(l10n, item),
      status: status,
      trailing: _StatusTrail(
        status: status,
        count: item.sources.isEmpty ? null : item.sources.length,
        countIcon: AppIcons.link,
      ),
      semanticsValue: runtimeActivityStatusLabel(l10n, status),
      details: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (final query in item.queries)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Padding(
                    padding: const EdgeInsets.only(top: 2),
                    child: Icon(
                      AppIcons.search,
                      size: 12,
                      color: chroma.textTertiary,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: SelectableText(
                      query,
                      style: AppTypography.supporting.copyWith(
                        color: chroma.textSecondary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
          if (item.sources.isNotEmpty) ...[
            const SizedBox(height: AppSpacing.s),
            _DetailLabel(l10n.sources),
            for (final source in item.sources) _SourceLink(source: source),
          ],
        ],
      ),
    );
  }
}

class _ExpandableRow extends StatelessWidget {
  const _ExpandableRow({
    required this.expanded,
    required this.onToggle,
    required this.title,
    required this.status,
    required this.trailing,
    required this.semanticsValue,
    required this.details,
    this.toolName,
    this.cellStopped = false,
  });

  final bool expanded;
  final VoidCallback onToggle;
  final String title;
  final String? toolName;
  final bool cellStopped;
  final RuntimeActivityStatus status;
  final Widget trailing;
  final String semanticsValue;
  final Widget details;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          button: true,
          expanded: expanded,
          label: title,
          value: semanticsValue,
          hint: expanded ? l10n.agentRunPaneCollapse : l10n.agentRunPaneExpand,
          excludeSemantics: true,
          child: InkWell(
            onTap: onToggle,
            borderRadius: AppRadius.rS,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 44),
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
                child: Row(
                  children: [
                    AgentTimelineNode(
                      color: cellStopped
                          ? chroma.textTertiary
                          : switch (status) {
                              RuntimeActivityStatus.running => chroma.accent,
                              RuntimeActivityStatus.done => chroma.success,
                              RuntimeActivityStatus.waiting ||
                              RuntimeActivityStatus.denied ||
                              RuntimeActivityStatus.unknown => chroma.warning,
                              RuntimeActivityStatus.failed => chroma.danger,
                              RuntimeActivityStatus.stopped =>
                                chroma.textTertiary,
                            },
                      running: status == RuntimeActivityStatus.running,
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Wrap(
                        spacing: AppSpacing.s,
                        runSpacing: AppSpacing.xs,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          if (toolName != null)
                            Text(
                              toolName!,
                              style: AppTypography.mono.copyWith(
                                color: chroma.textPrimary,
                              ),
                            ),
                          Text(
                            Utf16Sanitizer.prepareForTextLayout(title),
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.controlValue.copyWith(
                              color: chroma.textSecondary,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    trailing,
                    Icon(
                      expanded ? AppIcons.expandLess : AppIcons.expandMore,
                      size: 16,
                      color: chroma.textTertiary,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
        RuntimeReveal(
          duration: AppMotion.fast,
          child: expanded
              ? Padding(
                  padding: const EdgeInsets.only(
                    left: 28,
                    bottom: AppSpacing.s,
                  ),
                  child: details,
                )
              : const SizedBox(width: double.infinity),
        ),
      ],
    );
  }
}

/// A bounded height reveal that becomes an instant switch under reduced
/// motion, so expanding never depends on an animation running.
class RuntimeReveal extends StatelessWidget {
  /// Creates the reveal.
  const RuntimeReveal({super.key, required this.duration, required this.child});

  /// Full-motion duration (an [AppMotion] token).
  final Duration duration;

  /// The content whose size changes.
  final Widget child;

  @override
  Widget build(BuildContext context) {
    if (AppMotion.reduce(context)) return child;
    return AnimatedSize(
      duration: duration,
      curve: AppMotion.easeOut,
      alignment: Alignment.topCenter,
      child: child,
    );
  }
}

class _StatusTrail extends StatelessWidget {
  const _StatusTrail({
    required this.status,
    this.duration,
    this.count,
    this.countIcon,
    this.cellStopped = false,
  });

  final RuntimeActivityStatus status;
  final Duration? duration;
  final int? count;
  final IconData? countIcon;
  final bool cellStopped;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final meta = AppTypography.supporting.copyWith(color: chroma.textTertiary);
    final Widget status = switch (this.status) {
      RuntimeActivityStatus.running => const SizedBox.shrink(),
      RuntimeActivityStatus.waiting => Icon(
        AppIcons.hourglass,
        size: 14,
        color: chroma.warning,
      ),
      RuntimeActivityStatus.done =>
        duration == null
            ? Icon(AppIcons.check, size: 14, color: chroma.textTertiary)
            : Text(runtimeActivityDuration(l10n, duration!), style: meta),
      RuntimeActivityStatus.failed => _StatusWord(
        text: l10n.agentRunStepStatusFailed,
        color: chroma.danger,
      ),
      RuntimeActivityStatus.denied => _StatusWord(
        text: l10n.runtimeActivityStatusDenied,
        color: chroma.warning,
      ),
      RuntimeActivityStatus.stopped => _StatusWord(
        text: l10n.runtimeActivityStatusStopped,
        color: chroma.textTertiary,
      ),
      RuntimeActivityStatus.unknown when cellStopped =>
        duration == null
            ? const SizedBox.shrink()
            : Text(runtimeActivityDuration(l10n, duration!), style: meta),
      RuntimeActivityStatus.unknown => _StatusWord(
        text: l10n.runtimeActivityStatusUnknown,
        color: chroma.warning,
      ),
    };
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        if (count != null) ...[
          if (countIcon != null) ...[
            Icon(countIcon, size: 12, color: chroma.textTertiary),
            const SizedBox(width: 2),
          ],
          Text(countIcon == null ? '×$count' : '$count', style: meta),
          const SizedBox(width: AppSpacing.s),
        ],
        status,
        const SizedBox(width: AppSpacing.xs),
      ],
    );
  }
}

class _StatusWord extends StatelessWidget {
  const _StatusWord({required this.text, required this.color});

  final String text;
  final Color color;

  @override
  Widget build(BuildContext context) => ConstrainedBox(
    constraints: const BoxConstraints(maxWidth: 120),
    child: Text(
      text,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: AppTypography.supporting.copyWith(
        color: color,
        fontWeight: FontWeight.w600,
      ),
    ),
  );
}

class _GroupedCallEntry extends StatefulWidget {
  const _GroupedCallEntry({super.key, required this.call});

  final RuntimeToolCallView call;

  @override
  State<_GroupedCallEntry> createState() => _GroupedCallEntryState();
}

class _GroupedCallEntryState extends State<_GroupedCallEntry> {
  bool _expanded = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final call = widget.call;
    final cellStopped =
        call.status == RuntimeActivityStatus.unknown &&
        call.codeTimedOut &&
        call.effect == SessionEffect.none;
    return _ExpandableRow(
      expanded: _expanded,
      onToggle: () => setState(() => _expanded = !_expanded),
      title: runtimeToolCallTitle(l10n, call),
      status: call.status,
      cellStopped: cellStopped,
      toolName: call.toolName,
      trailing: _StatusTrail(
        status: call.status,
        duration: call.duration,
        cellStopped: cellStopped,
      ),
      semanticsValue: cellStopped
          ? runtimeToolCallTitle(l10n, call)
          : runtimeActivityStatusLabel(l10n, call.status),
      details: _CallDetails(call: call),
    );
  }
}

class _CallDetails extends StatelessWidget {
  const _CallDetails({required this.call});

  final RuntimeToolCallView call;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final input = _argumentsPreview(call);
    final result = call.resultText == null
        ? null
        : runtimeToolResultPreview(call.resultText!, maxChars: _maxResultChars);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (input.isNotEmpty) ...[
          _DetailLabel(l10n.runtimeActivityDetailInput),
          _CodeBlock(text: input),
          const SizedBox(height: AppSpacing.s),
        ],
        _DetailLabel(l10n.runtimeActivityDetailResult),
        if (result == null || result.trim().isEmpty)
          Text(
            call.status == RuntimeActivityStatus.running ||
                    call.status == RuntimeActivityStatus.waiting
                ? l10n.runtimeActivityDetailNoResult
                : runtimeActivityStatusLabel(l10n, call.status),
            style: AppTypography.supporting.copyWith(
              color: chroma.textTertiary,
            ),
          )
        else
          _CodeBlock(text: result),
        if (call.imageCount > 0)
          Padding(
            padding: const EdgeInsets.only(top: AppSpacing.xs),
            child: Text(
              l10n.runtimeActivityImagesAttached(call.imageCount),
              style: AppTypography.supporting.copyWith(
                color: chroma.textTertiary,
              ),
            ),
          ),
        if (call.rpcCalls.isNotEmpty) ...[
          const SizedBox(height: AppSpacing.s),
          _DetailLabel(l10n.runtimeActivityCodeToolCalls(call.rpcCalls.length)),
          for (final rpc in call.rpcCalls)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 1),
              child: Text(
                [
                  rpc['tool']?.toString() ?? '?',
                  if (rpc['outcome'] is String && rpc['outcome'] != 'ok')
                    rpc['outcome'].toString(),
                  if (rpc['durationMs'] is int)
                    runtimeActivityDuration(
                      l10n,
                      Duration(milliseconds: rpc['durationMs'] as int),
                    ),
                ].join(' · '),
                style: AppTypography.mono.copyWith(
                  fontSize: 11.5,
                  letterSpacing: 0,
                  color: chroma.textSecondary,
                ),
              ),
            ),
        ],
      ],
    );
  }
}

class _DetailLabel extends StatelessWidget {
  const _DetailLabel(this.text);

  final String text;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.only(bottom: AppSpacing.xs),
    child: Text(
      text.toUpperCase(),
      style: AppTypography.badge.copyWith(color: context.chroma.textTertiary),
    ),
  );
}

class _CodeBlock extends StatelessWidget {
  const _CodeBlock({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.s),
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: SelectableText(
        Utf16Sanitizer.prepareForTextLayout(text),
        maxLines: 14,
        minLines: 1,
        style: AppTypography.mono.copyWith(
          fontSize: 11.5,
          height: 1.4,
          letterSpacing: 0,
          color: chroma.textSecondary,
        ),
      ),
    );
  }
}

class _SourceLink extends StatelessWidget {
  const _SourceLink({required this.source});

  final SessionCitation source;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final host = runtimeDisplayHost(source.url);
    final title = source.title?.trim();
    final label = title == null || title.isEmpty ? host : title;
    return Semantics(
      link: true,
      label: '$label, $host',
      excludeSemantics: true,
      child: InkWell(
        borderRadius: AppRadius.rS,
        onTap: () => _open(context),
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: 44),
          child: Row(
            children: [
              Icon(AppIcons.language, size: 13, color: chroma.textTertiary),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(
                        text: Utf16Sanitizer.prepareForTextLayout(label),
                        style: TextStyle(color: chroma.accentInk),
                      ),
                      if (label != host)
                        TextSpan(
                          text: '  $host',
                          style: TextStyle(color: chroma.textTertiary),
                        ),
                    ],
                  ),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting,
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context) async {
    final uri = Uri.tryParse(source.url);
    if (uri == null || (uri.scheme != 'https' && uri.scheme != 'http')) return;
    await runGuardedAction<bool>(
      context,
      event: LogEvents.chatCitationOpenFailed,
      failureMessage: (l10n) => l10n.couldNotOpenUrl(l10n.unknownError),
      action: () => launchUrl(uri, mode: LaunchMode.externalApplication),
    );
  }
}

class _NarrationRow extends StatelessWidget {
  const _NarrationRow({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Padding(
      padding: const EdgeInsets.only(
        left: 28,
        top: AppSpacing.xs,
        bottom: AppSpacing.xs,
      ),
      child: Text(
        Utf16Sanitizer.prepareForTextLayout(text),
        maxLines: 6,
        overflow: TextOverflow.ellipsis,
        style: AppTypography.controlValue.copyWith(
          color: chroma.textTertiary,
          fontStyle: FontStyle.italic,
        ),
      ),
    );
  }
}

class _NoteRow extends StatelessWidget {
  const _NoteRow({
    super.key,
    required this.icon,
    required this.label,
    this.detail,
  });

  final IconData icon;
  final String label;
  final String? detail;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Semantics(
      container: true,
      label: detail == null ? label : '$label. $detail',
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: const BoxConstraints(minHeight: 36),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 20,
                child: Padding(
                  padding: const EdgeInsets.only(top: 1),
                  child: Icon(icon, size: 14, color: chroma.textTertiary),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(
                child: Text.rich(
                  TextSpan(
                    children: [
                      TextSpan(text: label),
                      if (detail != null && detail!.isNotEmpty)
                        TextSpan(
                          text:
                              ' — ${Utf16Sanitizer.prepareForTextLayout(detail!)}',
                          style: TextStyle(color: chroma.textSecondary),
                        ),
                    ],
                  ),
                  maxLines: 3,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// The turn's `todo_list` as a compact checklist.
class RuntimePlanChecklist extends StatelessWidget {
  /// Creates the checklist.
  const RuntimePlanChecklist({super.key, required this.todos});

  /// The latest plan items.
  final List<TodoItem> todos;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final done = todos.where((t) => t.status == TodoStatus.completed).length;
    return Semantics(
      key: const ValueKey(RuntimeActivityKeys.plan),
      container: true,
      label:
          '${l10n.agentPlanTitle}. '
          '${l10n.agentRunPanePlanProgress(done, todos.length)}',
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                SizedBox(
                  width: 20,
                  child: Icon(
                    AppIcons.listChecks,
                    size: 15,
                    color: chroma.textTertiary,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Text(
                  l10n.agentPlanTitle.toUpperCase(),
                  style: AppTypography.badge.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                Text(
                  l10n.agentRunPanePlanProgress(done, todos.length),
                  style: AppTypography.supporting.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ],
            ),
            const SizedBox(height: AppSpacing.xs),
            for (final todo in todos)
              Padding(
                padding: EdgeInsets.only(
                  left: todo.parent == null ? 28 : 44,
                  top: 2,
                  bottom: 2,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: _TodoGlyph(status: todo.status),
                    ),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: Text(
                        Utf16Sanitizer.prepareForTextLayout(todo.content),
                        style: AppTypography.supporting.copyWith(
                          color: switch (todo.status) {
                            TodoStatus.inProgress => chroma.textPrimary,
                            TodoStatus.pending => chroma.textSecondary,
                            TodoStatus.completed ||
                            TodoStatus.cancelled => chroma.textTertiary,
                          },
                          fontWeight: todo.status == TodoStatus.inProgress
                              ? FontWeight.w600
                              : null,
                          decoration: todo.status == TodoStatus.cancelled
                              ? TextDecoration.lineThrough
                              : null,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _TodoGlyph extends StatelessWidget {
  const _TodoGlyph({required this.status});

  final TodoStatus status;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return switch (status) {
      TodoStatus.completed => Icon(
        AppIcons.checkCircle,
        size: 14,
        color: chroma.success,
      ),
      TodoStatus.inProgress => SizedBox.square(
        dimension: 14,
        child: Center(
          child: AgentBrowserLiveDot(
            color: chroma.accent,
            active: true,
            size: 5,
          ),
        ),
      ),
      TodoStatus.cancelled => Icon(
        AppIcons.removeCircleOutline,
        size: 14,
        color: chroma.textDisabled,
      ),
      TodoStatus.pending => Icon(
        AppIcons.radioButtonUnchecked,
        size: 14,
        color: chroma.textTertiary,
      ),
    };
  }
}

String _argumentsPreview(RuntimeToolCallView call) {
  if (call.arguments.isEmpty) {
    return _truncate(call.argumentsJson.trim(), _maxArgumentChars * 2);
  }
  final lines = <String>[];
  for (final entry in call.arguments.entries.take(10)) {
    final value = entry.value;
    final text = value is String ? value : const JsonEncoder().convert(value);
    lines.add('${entry.key}: ${_truncate(text, _maxArgumentChars)}');
  }
  return lines.join('\n');
}

String _truncate(String value, int max) =>
    value.length <= max ? value : '${value.substring(0, max)}…';
