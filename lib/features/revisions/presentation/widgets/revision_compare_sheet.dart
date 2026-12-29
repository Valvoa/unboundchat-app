// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../data/providers/revision_compare_provider.dart';

class RevisionCompareSheet extends ConsumerStatefulWidget {
  const RevisionCompareSheet({
    super.key,
    required this.target,
    this.initialBaseRevision,
    this.initialTargetRevision,
  });

  final RevisionCompareTarget target;
  final int? initialBaseRevision;
  final int? initialTargetRevision;

  static Future<void> show({
    required BuildContext context,
    required RevisionCompareTarget target,
    int? initialBaseRevision,
    int? initialTargetRevision,
  }) {
    return showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => SafeArea(
        top: false,
        child: RevisionCompareSheet(
          target: target,
          initialBaseRevision: initialBaseRevision,
          initialTargetRevision: initialTargetRevision,
        ),
      ),
    );
  }

  @override
  ConsumerState<RevisionCompareSheet> createState() =>
      _RevisionCompareSheetState();
}

class _RevisionCompareSheetState extends ConsumerState<RevisionCompareSheet> {
  int? _baseRevision;
  int? _targetRevision;
  bool _comparing = false;
  int _selectionGeneration = 0;
  RevisionCompareResult? _result;
  Object? _error;

  @override
  void initState() {
    super.initState();
    _baseRevision = widget.initialBaseRevision;
    _targetRevision = widget.initialTargetRevision;
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final revisions = ref.watch(revisionSummariesProvider(widget.target));
    return Semantics(
      key: const ValueKey(ScenarioKeys.revisionCompareSheet),
      container: true,
      label: l10n.revisionCompareSheetSemantic,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          minHeight: MediaQuery.sizeOf(context).height * 0.68,
          maxHeight: MediaQuery.sizeOf(context).height * 0.82,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Header(
              title: l10n.revisionCompareTitle,
              subtitle: _subtitle(l10n),
              onClose: () => Navigator.pop(context),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: revisions.when(
                data: (items) => _Body(
                  target: widget.target,
                  revisions: items,
                  baseRevision: _effectiveBase(items),
                  targetRevision: _effectiveTarget(items),
                  comparing: _comparing,
                  result: _result,
                  error: _error,
                  onBaseChanged: (value) {
                    setState(() {
                      _selectionGeneration++;
                      _baseRevision = value;
                      _result = null;
                      _error = null;
                    });
                  },
                  onTargetChanged: (value) {
                    setState(() {
                      _selectionGeneration++;
                      _targetRevision = value;
                      _result = null;
                      _error = null;
                    });
                  },
                  onCompare: items.length < 2 ? null : () => _compare(items),
                ),
                loading: () => const Padding(
                  padding: EdgeInsets.all(AppSpacing.l),
                  child: Center(child: CircularProgressIndicator()),
                ),
                error: (error, _) {
                  AppLogger.instance.event(
                    LogEvents.uiSectionUnavailable,
                    fields: {
                      'entityKind': LogValue.token('revision_compare_sheet'),
                      'errorRuntimeType': LogValue.errorType(error),
                      'errorCode': LogValue.errorCode(
                        AppErrorCode.asyncReadFailed,
                      ),
                    },
                    error: error,
                  );
                  return Padding(
                    padding: const EdgeInsets.all(AppSpacing.l),
                    child: _StatePanel(
                      icon: AppIcons.warningAmberOutlined,
                      color: context.chroma.warning,
                      title: l10n.revisionCompareLoadFailed,
                      message: l10n.revisionCompareUnavailableMessage,
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }

  String _subtitle(AppLocalizations l10n) {
    return switch (widget.target.kind) {
      RevisionCompareTargetKind.workspace =>
        l10n.revisionCompareSubtitleWorkspace,
      RevisionCompareTargetKind.projectFile =>
        l10n.revisionCompareSubtitleProject,
      RevisionCompareTargetKind.agentArtifact =>
        l10n.revisionCompareSubtitleArtifact,
    };
  }

  int? _effectiveBase(List<RevisionSummary> revisions) {
    if (revisions.isEmpty) return null;
    final current = _baseRevision;
    if (current != null &&
        revisions.any((revision) => revision.revisionNumber == current)) {
      return current;
    }
    return revisions.length > 1
        ? revisions[revisions.length - 2].revisionNumber
        : revisions.first.revisionNumber;
  }

  int? _effectiveTarget(List<RevisionSummary> revisions) {
    if (revisions.isEmpty) return null;
    final current = _targetRevision;
    if (current != null &&
        revisions.any((revision) => revision.revisionNumber == current)) {
      return current;
    }
    return revisions.last.revisionNumber;
  }

  Future<void> _compare(List<RevisionSummary> revisions) async {
    final baseRevision = _effectiveBase(revisions);
    final targetRevision = _effectiveTarget(revisions);
    if (baseRevision == null || targetRevision == null) return;
    final generation = _selectionGeneration;
    final target = widget.target;
    bool isCurrent() {
      if (!mounted ||
          generation != _selectionGeneration ||
          target != widget.target) {
        return false;
      }
      final latest = ref.read(revisionSummariesProvider(target)).asData?.value;
      return latest != null &&
          _effectiveBase(latest) == baseRevision &&
          _effectiveTarget(latest) == targetRevision;
    }

    void reportDiscarded() {
      AppLogger.instance.event(
        LogEvents.uiActionAbandoned,
        fields: {
          'action': LogValue.token('revision_compare'),
          'reason': LogValue.token(mounted ? 'selection_changed' : 'disposed'),
          'baseRevision': LogValue.count(baseRevision),
          'targetRevision': LogValue.count(targetRevision),
        },
      );
    }

    setState(() {
      _comparing = true;
      _result = null;
      _error = null;
    });
    final watch = Stopwatch()..start();
    AppLogger.instance.event(
      LogEvents.performanceRenderModeObserved,
      fields: {
        'operation': LogValue.token('revision_compare'),
        'phase': LogValue.token('started'),
        'mode': LogValue.token('lazy_rows'),
        'baseRevision': LogValue.count(baseRevision),
        'targetRevision': LogValue.count(targetRevision),
      },
    );
    try {
      final result = await ref
          .read(revisionCompareControllerProvider)
          .compare(
            target: widget.target,
            baseRevision: baseRevision,
            targetRevision: targetRevision,
          );
      if (!isCurrent()) {
        reportDiscarded();
        return;
      }
      AppLogger.instance.event(
        LogEvents.performanceRenderModeObserved,
        fields: {
          'operation': LogValue.token('revision_compare'),
          'phase': LogValue.token('ok'),
          'mode': LogValue.token('lazy_rows'),
          'baseRevision': LogValue.count(baseRevision),
          'targetRevision': LogValue.count(targetRevision),
          'hunkCount': LogValue.count(result.hunks.length),
          'status': LogValue.token(result.status.name),
          'approximate': LogValue.flag(result.approximate),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
        },
      );
      setState(() => _result = result);
    } catch (error, stackTrace) {
      AppLogger.instance.event(
        LogEvents.uiActionFailed,
        fields: {
          'action': LogValue.token('revision_compare'),
          'baseRevision': LogValue.count(baseRevision),
          'targetRevision': LogValue.count(targetRevision),
          'elapsedMs': LogValue.elapsed(watch.elapsed),
          'errorRuntimeType': LogValue.errorType(error),
          'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
        },
        error: error,
        stackTrace: stackTrace,
      );
      if (!isCurrent()) {
        reportDiscarded();
        return;
      }
      setState(() => _error = error);
    } finally {
      if (mounted) setState(() => _comparing = false);
    }
  }
}

class _Header extends StatelessWidget {
  const _Header({
    required this.title,
    required this.subtitle,
    required this.onClose,
  });

  final String title;
  final String subtitle;
  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
      child: Row(
        children: [
          Icon(AppIcons.history, size: 18, color: context.chroma.accent),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.sheetTitle.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                Text(
                  subtitle,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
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

class _Body extends StatelessWidget {
  const _Body({
    required this.target,
    required this.revisions,
    required this.baseRevision,
    required this.targetRevision,
    required this.comparing,
    required this.result,
    required this.error,
    required this.onBaseChanged,
    required this.onTargetChanged,
    required this.onCompare,
  });

  final RevisionCompareTarget target;
  final List<RevisionSummary> revisions;
  final int? baseRevision;
  final int? targetRevision;
  final bool comparing;
  final RevisionCompareResult? result;
  final Object? error;
  final ValueChanged<int?> onBaseChanged;
  final ValueChanged<int?> onTargetChanged;
  final VoidCallback? onCompare;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return CustomScrollView(
      shrinkWrap: true,
      slivers: [
        SliverPadding(
          padding: const EdgeInsets.all(AppSpacing.l),
          sliver: SliverMainAxisGroup(
            slivers: [
              SliverToBoxAdapter(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    if (target.displayName != null) ...[
                      Text(
                        target.displayName!,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.rowTitle.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                      ),
                      const SizedBox(height: AppSpacing.m),
                    ],
                    if (revisions.length < 2)
                      _StatePanel(
                        icon: AppIcons.infoOutline,
                        color: context.chroma.textTertiary,
                        title: l10n.revisionCompareNotEnoughTitle,
                        message: l10n.revisionCompareNotEnoughMessage,
                      )
                    else ...[
                      _RevisionSelectors(
                        revisions: revisions,
                        baseRevision: baseRevision,
                        targetRevision: targetRevision,
                        onBaseChanged: onBaseChanged,
                        onTargetChanged: onTargetChanged,
                      ),
                      const SizedBox(height: AppSpacing.m),
                      Align(
                        alignment: AlignmentDirectional.centerStart,
                        child: Semantics(
                          button: true,
                          label: l10n.revisionCompareRunButton,
                          child: FilledButton.icon(
                            key: const ValueKey(
                              ScenarioKeys.revisionCompareRunButton,
                            ),
                            onPressed: comparing ? null : onCompare,
                            icon: Icon(
                              comparing ? AppIcons.hourglass : AppIcons.history,
                              size: 16,
                            ),
                            label: Text(
                              comparing
                                  ? l10n.revisionCompareLoading
                                  : l10n.revisionCompareRunButton,
                            ),
                          ),
                        ),
                      ),
                      const SizedBox(height: AppSpacing.l),
                      if (error != null)
                        _StatePanel(
                          icon: AppIcons.warningAmberOutlined,
                          color: context.chroma.warning,
                          title: l10n.revisionCompareLoadFailed,
                          message: l10n.revisionCompareUnavailableMessage,
                        ),
                    ],
                  ],
                ),
              ),
              if (revisions.length >= 2 && error == null && result != null)
                _CompareResultView(result: result!),
            ],
          ),
        ),
      ],
    );
  }
}

class _RevisionSelectors extends StatelessWidget {
  const _RevisionSelectors({
    required this.revisions,
    required this.baseRevision,
    required this.targetRevision,
    required this.onBaseChanged,
    required this.onTargetChanged,
  });

  final List<RevisionSummary> revisions;
  final int? baseRevision;
  final int? targetRevision;
  final ValueChanged<int?> onBaseChanged;
  final ValueChanged<int?> onTargetChanged;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Row(
      children: [
        Expanded(
          child: Semantics(
            label: l10n.revisionCompareBaseRevision,
            child: DropdownButtonFormField<int>(
              key: const ValueKey(ScenarioKeys.revisionCompareBaseDropdown),
              isExpanded: true,
              initialValue: baseRevision,
              decoration: InputDecoration(
                labelText: l10n.revisionCompareBaseRevision,
              ),
              items: [
                for (final revision in revisions)
                  DropdownMenuItem<int>(
                    value: revision.revisionNumber,
                    child: Text(_revisionLabel(l10n, revision)),
                  ),
              ],
              onChanged: onBaseChanged,
            ),
          ),
        ),
        const SizedBox(width: AppSpacing.m),
        Expanded(
          child: Semantics(
            label: l10n.revisionCompareTargetRevision,
            child: DropdownButtonFormField<int>(
              key: const ValueKey(ScenarioKeys.revisionCompareTargetDropdown),
              isExpanded: true,
              initialValue: targetRevision,
              decoration: InputDecoration(
                labelText: l10n.revisionCompareTargetRevision,
              ),
              items: [
                for (final revision in revisions)
                  DropdownMenuItem<int>(
                    value: revision.revisionNumber,
                    child: Text(_revisionLabel(l10n, revision)),
                  ),
              ],
              onChanged: onTargetChanged,
            ),
          ),
        ),
      ],
    );
  }

  String _revisionLabel(AppLocalizations l10n, RevisionSummary revision) {
    return '${l10n.agentFileOperationRevision(revision.revisionNumber.toString())} - ${_formatBytes(revision.fileSize)}';
  }
}

class _CompareResultView extends StatelessWidget {
  const _CompareResultView({required this.result});

  final RevisionCompareResult result;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final tone = _toneFor(context, result.status);

    final base = _DiffColumn(
      title: l10n.agentFileOperationRevision(result.baseRevision.toString()),
      hunks: result.hunks,
      side: _DiffSide.base,
    );
    final target = _DiffColumn(
      title: l10n.agentFileOperationRevision(result.targetRevision.toString()),
      hunks: result.hunks,
      side: _DiffSide.target,
    );
    return SliverMainAxisGroup(
      slivers: [
        SliverToBoxAdapter(
          child: Semantics(
            key: const ValueKey(ScenarioKeys.revisionCompareResult),
            container: true,
            label: _titleFor(l10n, result.status),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _StatePanel(
                  icon: tone.icon,
                  color: tone.color,
                  title: _titleFor(l10n, result.status),
                  message: _messageFor(l10n, result.status),
                ),
                const SizedBox(height: AppSpacing.m),
                Wrap(
                  spacing: AppSpacing.s,
                  runSpacing: AppSpacing.xs,
                  children: [
                    _CountPill(
                      label: l10n.revisionCompareInsertedCount(
                        result.insertedLineCount,
                      ),
                      color: context.chroma.success,
                    ),
                    _CountPill(
                      label: l10n.revisionCompareDeletedCount(
                        result.deletedLineCount,
                      ),
                      color: context.chroma.danger,
                    ),
                    _CountPill(
                      label: l10n.revisionCompareChangedCount(
                        result.changedLineCount,
                      ),
                      color: context.chroma.warning,
                    ),
                  ],
                ),
                const SizedBox(height: AppSpacing.l),
                Text(
                  l10n.revisionCompareExcerptsTitle,
                  style: AppTypography.sectionHeader.copyWith(
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                if (result.approximate) ...[
                  Text(
                    l10n.revisionCompareApproximateNote,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  ),
                  const SizedBox(height: AppSpacing.s),
                ],
                if (result.excerpts.isEmpty)
                  Text(
                    l10n.revisionCompareNoExcerpts,
                    style: AppTypography.supporting.copyWith(
                      color: context.chroma.textTertiary,
                    ),
                  )
                else if (result.approximate || result.hunks.isEmpty)
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(AppSpacing.m),
                    decoration: BoxDecoration(
                      color: context.chroma.chrome,
                      borderRadius: BorderRadius.circular(AppRadius.s),
                      border: Border.all(color: context.chroma.borderSubtle),
                    ),
                    child: SelectableText(
                      result.excerpts.join('\n'),
                      key: const ValueKey(ScenarioKeys.revisionCompareExcerpts),
                      style: AppTypography.mono.copyWith(
                        fontSize: 12,
                        color: context.chroma.textSecondary,
                        height: 1.35,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ),
        if (!result.approximate && result.hunks.isNotEmpty)
          SliverLayoutBuilder(
            builder: (context, constraints) {
              if (constraints.crossAxisExtent < 600) {
                return SliverMainAxisGroup(
                  slivers: [
                    base,
                    const SliverToBoxAdapter(
                      child: SizedBox(height: AppSpacing.s),
                    ),
                    target,
                  ],
                );
              }
              return SliverCrossAxisGroup(
                slivers: [
                  SliverPadding(
                    padding: const EdgeInsetsDirectional.only(
                      end: AppSpacing.s / 2,
                    ),
                    sliver: base,
                  ),
                  SliverPadding(
                    padding: const EdgeInsetsDirectional.only(
                      start: AppSpacing.s / 2,
                    ),
                    sliver: target,
                  ),
                ],
              );
            },
          ),
      ],
    );
  }
}

enum _DiffSide { base, target }

class _DiffColumn extends StatelessWidget {
  const _DiffColumn({
    required this.title,
    required this.hunks,
    required this.side,
  });

  final String title;
  final List<RevisionDiffHunk> hunks;
  final _DiffSide side;

  @override
  Widget build(BuildContext context) {
    // Flatten data, not widgets: even one large hunk must stay lazy.
    final rows = <Object>[
      for (var index = 0; index < hunks.length; index++) ...[
        index,
        for (final line in hunks[index].lines)
          if (line.operation == RevisionDiffOperation.context ||
              (side == _DiffSide.base &&
                  line.operation == RevisionDiffOperation.delete) ||
              (side == _DiffSide.target &&
                  line.operation == RevisionDiffOperation.insert))
            line,
      ],
    ];
    return DecoratedSliver(
      decoration: BoxDecoration(
        color: context.chroma.chrome,
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: context.chroma.borderSubtle),
      ),
      sliver: SliverPadding(
        // Match Container's inset for the existing one-pixel border.
        padding: const EdgeInsets.all(1),
        sliver: SliverMainAxisGroup(
          slivers: [
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsetsDirectional.fromSTEB(12, 10, 12, 8),
                child: Text(
                  title.toUpperCase(),
                  style: AppTypography.kicker.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ),
            SliverList.builder(
              itemCount: rows.length,
              itemBuilder: (context, index) {
                final row = rows[index];
                if (row is RevisionDiffLine) {
                  return _RevisionDiffLineView(line: row);
                }
                final hunkIndex = row as int;
                final hunk = hunks[hunkIndex];
                return Semantics(
                  key: side == _DiffSide.base
                      ? ValueKey(
                          '${ScenarioKeys.revisionCompareHunkPrefix}.$hunkIndex',
                        )
                      : null,
                  container: true,
                  label: hunk.header,
                  child: Padding(
                    padding: const EdgeInsetsDirectional.fromSTEB(12, 8, 12, 4),
                    child: Text(
                      hunk.header,
                      style: AppTypography.metaMono.copyWith(
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ),
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

class _RevisionDiffLineView extends StatelessWidget {
  const _RevisionDiffLineView({required this.line});

  final RevisionDiffLine line;

  @override
  Widget build(BuildContext context) {
    final (prefix, background) = switch (line.operation) {
      RevisionDiffOperation.insert => ('+', context.chroma.successContainer),
      RevisionDiffOperation.delete => ('-', context.chroma.dangerContainer),
      RevisionDiffOperation.context => (' ', context.chroma.chrome),
    };
    return Container(
      color: background,
      padding: const EdgeInsetsDirectional.symmetric(
        horizontal: AppSpacing.m,
        vertical: 3,
      ),
      child: SelectableText(
        '$prefix ${line.text}',
        style: AppTypography.mono.copyWith(
          color: context.chroma.textSecondary,
          decoration: line.operation == RevisionDiffOperation.delete
              ? TextDecoration.lineThrough
              : null,
        ),
      ),
    );
  }
}

class _StatePanel extends StatelessWidget {
  const _StatePanel({
    required this.icon,
    required this.color,
    required this.title,
    required this.message,
  });

  final IconData icon;
  final Color color;
  final String title;
  final String message;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(AppSpacing.m),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: color.withValues(alpha: 0.30)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(icon, size: 18, color: color),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    fontWeight: FontWeight.w700,
                    color: context.chroma.textPrimary,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  message,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12,
                    color: context.chroma.textTertiary,
                    height: 1.35,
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

class _CountPill extends StatelessWidget {
  const _CountPill({required this.label, required this.color});

  final String label;
  final Color color;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: color.withValues(alpha: 0.28)),
      ),
      child: Text(
        label,
        style: TextStyle(
          fontFamily: AppTypography.fontFamily,
          fontSize: 12,
          fontWeight: FontWeight.w700,
          color: color,
        ),
      ),
    );
  }
}

class _StatusTone {
  const _StatusTone({required this.icon, required this.color});

  final IconData icon;
  final Color color;
}

_StatusTone _toneFor(BuildContext context, RevisionCompareStatus status) {
  return switch (status) {
    RevisionCompareStatus.changed => _StatusTone(
      icon: AppIcons.history,
      color: context.chroma.accent,
    ),
    RevisionCompareStatus.unchanged => _StatusTone(
      icon: AppIcons.checkCircleOutline,
      color: context.chroma.success,
    ),
    RevisionCompareStatus.empty => _StatusTone(
      icon: AppIcons.infoOutline,
      color: context.chroma.textTertiary,
    ),
    RevisionCompareStatus.unsupported ||
    RevisionCompareStatus.unavailable => _StatusTone(
      icon: AppIcons.warningAmberOutlined,
      color: context.chroma.warning,
    ),
  };
}

String _titleFor(AppLocalizations l10n, RevisionCompareStatus status) {
  return switch (status) {
    RevisionCompareStatus.changed => l10n.revisionCompareChangedTitle,
    RevisionCompareStatus.unchanged => l10n.revisionCompareUnchangedTitle,
    RevisionCompareStatus.empty => l10n.revisionCompareEmptyTitle,
    RevisionCompareStatus.unsupported => l10n.revisionCompareUnsupportedTitle,
    RevisionCompareStatus.unavailable => l10n.revisionCompareUnavailableTitle,
  };
}

String _messageFor(AppLocalizations l10n, RevisionCompareStatus status) {
  return switch (status) {
    RevisionCompareStatus.changed => l10n.revisionCompareChangedMessage,
    RevisionCompareStatus.unchanged => l10n.revisionCompareUnchangedMessage,
    RevisionCompareStatus.empty => l10n.revisionCompareEmptyMessage,
    RevisionCompareStatus.unsupported => l10n.revisionCompareUnsupportedMessage,
    RevisionCompareStatus.unavailable => l10n.revisionCompareUnavailableMessage,
  };
}

String _formatBytes(int bytes) {
  if (bytes < 1024) return '$bytes B';
  final kb = bytes / 1024;
  if (kb < 1024) return '${kb.toStringAsFixed(kb < 10 ? 1 : 0)} KB';
  final mb = kb / 1024;
  if (mb < 1024) return '${mb.toStringAsFixed(mb < 10 ? 1 : 0)} MB';
  final gb = mb / 1024;
  return '${gb.toStringAsFixed(gb < 10 ? 1 : 0)} GB';
}
