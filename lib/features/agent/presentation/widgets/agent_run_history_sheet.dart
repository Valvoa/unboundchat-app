// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/errors/exceptions.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/scenario_keys.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../shared/widgets/open_rail/kit/pill_segmented.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../data/providers/agent_run_history_provider.dart';
import '../../data/providers/agent_run_state_provider.dart';
import '../../data/providers/agent_schedule_provider.dart';
import '../../data/providers/agent_schedule_rule_formatter.dart';
import '../../data/repositories/agent_run_repository.dart';
import '../../domain/runtime/runtime_run_visibility.dart';
import '../agent_l10n_helpers.dart';
import 'agent_run_detail_sheet.dart';
import 'agent_run_status_visuals.dart';

enum _InboxSegment { thisChat, allRuns, scheduled }

class AgentRunHistorySheet extends ConsumerStatefulWidget {
  const AgentRunHistorySheet({super.key, required this.conversationId});

  final int conversationId;

  @override
  ConsumerState<AgentRunHistorySheet> createState() =>
      _AgentRunHistorySheetState();

  static Future<void> show({
    required BuildContext context,
    required int conversationId,
  }) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: context.chroma.surface,
      barrierColor: Colors.black.withValues(alpha: 0.42),
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(AppRadius.m)),
      ),
      builder: (_) => SafeArea(
        top: false,
        child: AgentRunHistorySheet(conversationId: conversationId),
      ),
    );
  }
}

class _AgentRunHistorySheetState extends ConsumerState<AgentRunHistorySheet> {
  _InboxSegment _segment = _InboxSegment.thisChat;
  final Set<String> _cancellingRunSyncIds = <String>{};
  Timer? _elapsedTimer;

  @override
  void dispose() {
    _elapsedTimer?.cancel();
    super.dispose();
  }

  void _setSegment(_InboxSegment segment) {
    if (_segment == segment) return;
    setState(() => _segment = segment);
    if (segment == _InboxSegment.allRuns) {
      _elapsedTimer ??= Timer.periodic(const Duration(seconds: 1), (_) {
        if (mounted && _segment == _InboxSegment.allRuns) setState(() {});
      });
    } else {
      _elapsedTimer?.cancel();
      _elapsedTimer = null;
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Semantics(
      key: const ValueKey(ScenarioKeys.agentRunHistorySheet),
      container: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxHeight: MediaQuery.sizeOf(context).height * 0.84,
        ),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _Header(onClose: () => Navigator.pop(context)),
            Padding(
              padding: const EdgeInsets.fromLTRB(
                AppSpacing.l,
                0,
                AppSpacing.l,
                AppSpacing.m,
              ),
              child: SizedBox(
                width: double.infinity,
                child: PillSegmented<_InboxSegment>(
                  segments: [
                    PillSegment(
                      value: _InboxSegment.thisChat,
                      label: l10n.agentRunInboxThisChat,
                      key: const ValueKey(
                        ScenarioKeys.agentRunInboxThisChatTab,
                      ),
                    ),
                    PillSegment(
                      value: _InboxSegment.allRuns,
                      label: l10n.agentRunInboxAllRuns,
                      key: const ValueKey(ScenarioKeys.agentRunInboxAllTab),
                    ),
                    PillSegment(
                      value: _InboxSegment.scheduled,
                      label: l10n.agentScheduleTab,
                    ),
                  ],
                  value: _segment,
                  onChanged: _setSegment,
                ),
              ),
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
            Flexible(
              child: switch (_segment) {
                _InboxSegment.thisChat => _buildConversationRuns(context, l10n),
                _InboxSegment.allRuns => _AllRunsList(now: DateTime.now()),
                _InboxSegment.scheduled => const _ScheduledTasksList(),
              },
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildConversationRuns(BuildContext context, AppLocalizations l10n) {
    final runs = ref.watch(
      agentConversationRunHistoryProvider(widget.conversationId),
    );
    final repository = ref.read(agentRunRepositoryProvider);
    return runs.when(
      data: (all) {
        // D15: v2 plain answers are runs too, but not inbox entries.
        final items = [
          for (final entry in all)
            if (_inboxVisibility(repository, entry.run) !=
                RuntimeV2RunVisibility.hidden)
              entry,
        ];
        if (items.isEmpty) return const _EmptyState();
        return ListView.builder(
          shrinkWrap: true,
          padding: const EdgeInsets.symmetric(vertical: AppSpacing.s),
          itemCount: items.length,
          itemBuilder: (_, index) {
            final entry = items[index];
            final cancelling = _cancellingRunSyncIds.contains(entry.syncId);
            final row = _HistoryRow(
              entry: entry,
              cancelling: cancelling,
              onOpen: () => _openDetail(context, entry),
              onCancel: cancelling
                  ? null
                  : () async {
                      await runGuardedAction<void>(
                        context,
                        event: LogEvents.agentRunControlFailed,
                        setBusy: (busy) {
                          setState(() {
                            if (busy) {
                              _cancellingRunSyncIds.add(entry.syncId);
                            } else {
                              _cancellingRunSyncIds.remove(entry.syncId);
                            }
                          });
                        },
                        failureMessage: (l10n) => l10n.agentChatRunCancelFailed,
                        action: () => ref
                            .read(agentRunLifecycleActionsProvider)
                            .cancelRun(entry.syncId),
                      );
                    },
            );
            final separated = index == 0
                ? row
                : Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Divider(height: 1, color: context.chroma.borderSubtle),
                      row,
                    ],
                  );
            return _inboxVisibility(repository, entry.run) ==
                    RuntimeV2RunVisibility.shownWhenStepsExist
                ? _RunStepsGate(runId: entry.id, child: separated)
                : separated;
          },
        );
      },
      loading: () => const Padding(
        padding: EdgeInsets.all(AppSpacing.l),
        child: Center(child: CircularProgressIndicator()),
      ),
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('agent_run_history_sheet'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Text(
            l10n.agentRunHistoryLoadFailed,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
        );
      },
    );
  }

  Future<void> _openDetail(BuildContext context, AgentRunHistoryEntry entry) {
    return AgentRunDetailSheet.show(context: context, runId: entry.id);
  }
}

class _ScheduledTasksList extends ConsumerWidget {
  const _ScheduledTasksList();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final schedules = ref.watch(agentScheduleJobsProvider);
    return schedules.when(
      loading: () => const Center(child: CircularProgressIndicator()),
      error: (error, _) {
        AppLogger.instance.event(
          LogEvents.uiSectionUnavailable,
          fields: {
            'entityKind': LogValue.token('agent_run_history_sheet'),
            'errorRuntimeType': LogValue.errorType(error),
            'errorCode': LogValue.errorCode(AppErrorCode.asyncReadFailed),
          },
          error: error,
        );
        return _InboxEmpty(message: l10n.agentRunHistoryLoadFailed);
      },
      data: (items) => ListView(
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.m),
        children: [
          if (items.isEmpty) _InboxEmpty(message: l10n.agentScheduleEmpty),
          for (final job in items) _ScheduleRow(job: job),
        ],
      ),
    );
  }
}

class _ScheduleRow extends ConsumerWidget {
  const _ScheduleRow({required this.job});

  final AgentScheduleJob job;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final next = job.nextDueAt;
    final rule = formatAgentScheduleRule(job, l10n, locale);
    final nextText = next == null
        ? l10n.none
        : DateFormat.yMMMd(locale).add_jm().format(next.toLocal());
    final outcome = job.lastOutcome;
    final outcomeText = switch (outcome) {
      'started' => l10n.agentScheduleOutcomeStarted,
      'skipped:active' => l10n.agentScheduleOutcomeSkipped,
      'unknown:timeout' => l10n.unknown,
      String value when value.startsWith('blocked:') =>
        l10n.agentScheduleOutcomeBlocked,
      _ => null,
    };
    Future<void> change({bool? paused, bool delete = false}) async {
      await runGuardedAction<void>(
        context,
        event: LogEvents.agentRunControlFailed,
        failureMessage: (l10n) => l10n.agentRunHistoryLoadFailed,
        action: () async {
          final controls = ref.read(agentScheduleJobControlsProvider);
          if (delete) {
            await controls.remove(job);
          } else {
            await controls.setPaused(job, paused!);
          }
        },
      );
    }

    return Semantics(
      container: true,
      label: job.name ?? rule,
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.s,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    job.name ?? rule,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: AppTypography.controlLabel.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                Semantics(
                  label: l10n.enabled,
                  child: Switch(
                    value: !job.paused,
                    onChanged: (value) => change(paused: !value),
                  ),
                ),
              ],
            ),
            Text('$rule · ${l10n.next}: $nextText'),
            if (outcomeText != null)
              Text(l10n.agentScheduleLastOutcome(outcomeText)),
            Row(
              children: [
                const Spacer(),
                IconButton(
                  tooltip: l10n.delete,
                  onPressed: () => change(delete: true),
                  icon: const Icon(Icons.delete_outline),
                ),
              ],
            ),
            Divider(height: 1, color: context.chroma.borderSubtle),
          ],
        ),
      ),
    );
  }
}

class _AllRunsList extends ConsumerWidget {
  const _AllRunsList({required this.now});

  final DateTime now;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final active = ref.watch(agentActiveRunsProvider);
    final recent = ref.watch(agentRecentRunsProvider);
    final repository = ref.read(agentRunRepositoryProvider);
    bool listed(AgentRun run) =>
        _inboxVisibility(repository, run) != RuntimeV2RunVisibility.hidden;
    final activeItems = (active.value ?? const <AgentRun>[])
        .where(listed)
        .toList(growable: false);
    final activeIds = activeItems.map((run) => run.id).toSet();
    final recentItems = (recent.value ?? const <AgentRun>[])
        .where((run) => !activeIds.contains(run.id) && listed(run))
        .toList(growable: false);

    return ListView(
      shrinkWrap: true,
      padding: const EdgeInsets.only(bottom: AppSpacing.m),
      children: [
        _InboxSectionHeader(
          keyValue: ScenarioKeys.agentRunInboxActiveSection,
          label: AppLocalizations.of(context)!.agentRunInboxActive,
        ),
        _sectionBody(
          context,
          repository: repository,
          value: active,
          items: activeItems,
          emptyMessage: AppLocalizations.of(context)!.agentRunInboxActiveEmpty,
          active: true,
        ),
        _InboxSectionHeader(
          keyValue: ScenarioKeys.agentRunInboxRecentSection,
          label: AppLocalizations.of(context)!.agentRunInboxRecent,
        ),
        _sectionBody(
          context,
          repository: repository,
          value: recent,
          items: recentItems,
          emptyMessage: AppLocalizations.of(context)!.agentRunInboxRecentEmpty,
          active: false,
        ),
      ],
    );
  }

  Widget _sectionBody(
    BuildContext context, {
    required AgentRunRepository repository,
    required AsyncValue<List<AgentRun>> value,
    required List<AgentRun> items,
    required String emptyMessage,
    required bool active,
  }) {
    if (value.isLoading && !value.hasValue) {
      return const Padding(
        padding: EdgeInsets.all(AppSpacing.l),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (value.hasError && !value.hasValue) {
      return _InboxEmpty(
        message: AppLocalizations.of(context)!.agentRunHistoryLoadFailed,
      );
    }
    if (items.isEmpty) return _InboxEmpty(message: emptyMessage);
    return Column(
      children: [
        for (final run in items)
          if (_inboxVisibility(repository, run) ==
              RuntimeV2RunVisibility.shownWhenStepsExist)
            _RunStepsGate(
              runId: run.id,
              child: _InboxRunRow(
                run: run,
                active: active,
                now: now,
                onOpen: () =>
                    AgentRunDetailSheet.show(context: context, runId: run.id),
              ),
            )
          else
            _InboxRunRow(
              run: run,
              active: active,
              now: now,
              onOpen: () =>
                  AgentRunDetailSheet.show(context: context, runId: run.id),
            ),
      ],
    );
  }
}

RuntimeV2RunVisibility _inboxVisibility(
  AgentRunRepository repository,
  AgentRun run,
) => runtimeV2InboxVisibility(
  runType: run.runType,
  status: run.status.name,
  metadata: repository.decodeMetadata(run.metadata),
);

/// Shows [child] only once the run has at least one capability step (D15):
/// a v2 turn that is still streaming a plain answer is not an inbox entry.
class _RunStepsGate extends ConsumerWidget {
  const _RunStepsGate({required this.runId, required this.child});

  final int runId;
  final Widget child;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final steps = ref.watch(agentRunStepsProvider(runId)).value;
    return steps == null || steps.isEmpty ? const SizedBox.shrink() : child;
  }
}

class _InboxSectionHeader extends StatelessWidget {
  const _InboxSectionHeader({required this.keyValue, required this.label});

  final String keyValue;
  final String label;

  @override
  Widget build(BuildContext context) => Semantics(
    key: ValueKey(keyValue),
    header: true,
    child: Padding(
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.m,
        AppSpacing.l,
        AppSpacing.s,
      ),
      child: Text(
        label.toUpperCase(),
        style: AppTypography.sectionHeader.copyWith(
          color: context.chroma.textTertiary,
        ),
      ),
    ),
  );
}

class _InboxEmpty extends StatelessWidget {
  const _InboxEmpty({required this.message});

  final String message;

  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsets.fromLTRB(
      AppSpacing.l,
      AppSpacing.s,
      AppSpacing.l,
      AppSpacing.m,
    ),
    child: Text(
      message,
      style: AppTypography.supporting.copyWith(
        color: context.chroma.textTertiary,
      ),
    ),
  );
}

class _InboxRunRow extends StatelessWidget {
  const _InboxRunRow({
    required this.run,
    required this.active,
    required this.now,
    required this.onOpen,
  });

  final AgentRun run;
  final bool active;
  final DateTime now;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final status = agentRunFeatureStatusFromPersistedRun(run);
    final timeLimitStop = _stoppedAtTimeLimit(run);
    final statusLabel = agentRunStatusLabel(
      l10n,
      status,
      timeLimitStop: timeLimitStop,
    );
    final secondary = active
        ? agentActivityActionLabel(l10n, run.progressLabel ?? 'planning')
        : '$statusLabel · ${_relativeTime(l10n, run.updatedAt, now)}';
    final trailingTime = active
        ? formatAgentRunDuration(now.difference(run.createdAt))
        : null;
    return Semantics(
      key: ValueKey('${ScenarioKeys.agentRunInboxRowPrefix}.${run.id}'),
      button: true,
      label: '${run.title}. $statusLabel. $secondary',
      child: InkWell(
        onTap: onOpen,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.l,
            vertical: AppSpacing.m,
          ),
          child: Row(
            children: [
              active
                  ? _ActiveStatusDot(status: status)
                  : Icon(
                      agentRunStatusIcon(status, timeLimitStop: timeLimitStop),
                      size: 20,
                      color: agentRunStatusColor(
                        context,
                        status,
                        timeLimitStop: timeLimitStop,
                      ),
                    ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      run.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.controlLabel.copyWith(
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      secondary,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.supporting.copyWith(
                        color: context.chroma.textTertiary,
                      ),
                    ),
                  ],
                ),
              ),
              if (trailingTime != null) ...[
                const SizedBox(width: AppSpacing.s),
                Text(
                  trailingTime,
                  style: AppTypography.tagMono.copyWith(
                    color: context.chroma.textDisabled,
                  ),
                ),
              ],
              const SizedBox(width: AppSpacing.xs),
              Icon(
                AppIcons.chevronRight,
                size: 18,
                color: context.chroma.textDisabled,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ActiveStatusDot extends StatelessWidget {
  const _ActiveStatusDot({required this.status});

  final AgentRunFeatureStatus status;

  @override
  Widget build(BuildContext context) {
    final color = agentRunStatusColor(context, status);
    return Container(
      width: 12,
      height: 12,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: color,
        boxShadow: [
          BoxShadow(color: color.withValues(alpha: 0.35), blurRadius: 6),
        ],
      ),
    );
  }
}

String _relativeTime(AppLocalizations l10n, DateTime when, DateTime now) {
  final difference = now.difference(when);
  if (difference.inMinutes < 1) return l10n.syncTimeJustNow;
  if (difference.inHours < 1) {
    return l10n.syncTimeMinutesAgo(difference.inMinutes);
  }
  if (difference.inDays < 1) return l10n.syncTimeHoursAgo(difference.inHours);
  return l10n.syncTimeDaysAgo(difference.inDays);
}

class _Header extends StatelessWidget {
  const _Header({required this.onClose});

  final VoidCallback onClose;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(16, 14, 8, 10),
      child: Row(
        children: [
          Expanded(
            child: Text(
              l10n.agentRunHistoryTitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: AppTypography.screenTitle.copyWith(
                color: context.chroma.textPrimary,
              ),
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

class _EmptyState extends StatelessWidget {
  const _EmptyState();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.l),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(AppIcons.history, size: 24, color: context.chroma.textTertiary),
          const SizedBox(height: AppSpacing.s),
          Text(
            l10n.agentRunHistoryEmptyTitle,
            style: AppTypography.controlLabel.copyWith(
              color: context.chroma.textSecondary,
            ),
          ),
          const SizedBox(height: 4),
          Text(
            l10n.agentRunHistoryEmptyMessage,
            style: AppTypography.supporting.copyWith(
              color: context.chroma.textTertiary,
            ),
          ),
        ],
      ),
    );
  }
}

class _HistoryRow extends StatelessWidget {
  const _HistoryRow({
    required this.entry,
    required this.cancelling,
    required this.onOpen,
    required this.onCancel,
  });

  final AgentRunHistoryEntry entry;
  final bool cancelling;
  final VoidCallback onOpen;
  final VoidCallback? onCancel;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final timeLimitStop = _stoppedAtTimeLimit(entry.run);
    final query = _queryLabel(l10n, entry);
    final created = l10n.agentRunCreatedAt(
      _formatDateTime(context, entry.createdAt),
    );
    final completed = entry.completedAt == null
        ? null
        : l10n.agentRunCompletedAt(
            _formatDateTime(context, entry.completedAt!),
          );
    return Semantics(
      key: ValueKey('${ScenarioKeys.agentRunHistoryRowPrefix}.${entry.id}'),
      container: true,
      label:
          '${entry.title}. ${_statusLabel(l10n, entry.status, timeLimitStop: timeLimitStop)}. $query. $created',
      child: Padding(
        padding: const EdgeInsets.symmetric(
          horizontal: AppSpacing.l,
          vertical: AppSpacing.m,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                _StatusIcon(status: entry.status, timeLimitStop: timeLimitStop),
                const SizedBox(width: AppSpacing.m),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: AppSpacing.s,
                        runSpacing: AppSpacing.xs,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            entry.title,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: AppTypography.controlLabel.copyWith(
                              color: context.chroma.textPrimary,
                            ),
                          ),
                          _StatusChip(
                            status: entry.status,
                            timeLimitStop: timeLimitStop,
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        query,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textTertiary,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        [created, ?completed].join(' · '),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.supporting.copyWith(
                          color: context.chroma.textDisabled,
                        ),
                      ),
                      if (entry.safeError != null) ...[
                        const SizedBox(height: 5),
                        Text(
                          entry.safeError!,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.supporting.copyWith(
                            color: context.chroma.danger,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
                _ActionButton(
                  keyValue: ScenarioKeys.agentRunHistoryOpenButton,
                  icon: AppIcons.openInFull,
                  label: l10n.agentChatRunOpen,
                  semanticLabel: l10n.agentRunHistoryOpenSemantic(entry.title),
                  onPressed: onOpen,
                ),
              ],
            ),
            if (entry.canCancel) ...[
              const SizedBox(height: AppSpacing.s),
              Wrap(
                spacing: AppSpacing.s,
                runSpacing: AppSpacing.xs,
                children: [
                  _ActionButton(
                    keyValue: ScenarioKeys.agentRunHistoryCancelButton,
                    icon: AppIcons.stopCircleOutlined,
                    label: cancelling ? l10n.agentRunCancelling : l10n.cancel,
                    semanticLabel: l10n.agentRunHistoryCancelSemantic(
                      entry.title,
                    ),
                    destructive: true,
                    onPressed: onCancel,
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _ActionButton extends StatelessWidget {
  const _ActionButton({
    required this.keyValue,
    required this.icon,
    required this.label,
    required this.semanticLabel,
    required this.onPressed,
    this.destructive = false,
  });

  final String keyValue;
  final IconData icon;
  final String label;
  final String semanticLabel;
  final VoidCallback? onPressed;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final foreground = destructive
        ? context.chroma.danger
        : context.chroma.accent;
    return Semantics(
      button: true,
      label: semanticLabel,
      child: OutlinedButton.icon(
        key: ValueKey(keyValue),
        onPressed: onPressed,
        icon: Icon(icon, size: 14),
        label: Text(label),
        style: OutlinedButton.styleFrom(
          foregroundColor: foreground,
          side: BorderSide(color: foreground.withValues(alpha: 0.45)),
          shape: const StadiumBorder(),
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          minimumSize: const Size(0, 44),
        ),
      ),
    );
  }
}

class _StatusChip extends StatelessWidget {
  const _StatusChip({required this.status, required this.timeLimitStop});

  final AgentRunFeatureStatus status;
  final bool timeLimitStop;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final color = agentRunStatusColor(
      context,
      status,
      timeLimitStop: timeLimitStop,
    );
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 3),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.10),
        borderRadius: BorderRadius.circular(AppRadius.s),
        border: Border.all(color: color.withValues(alpha: 0.35)),
      ),
      child: Text(
        agentRunStatusLabel(l10n, status, timeLimitStop: timeLimitStop),
        style: AppTypography.supporting.copyWith(color: color),
      ),
    );
  }
}

class _StatusIcon extends StatelessWidget {
  const _StatusIcon({required this.status, required this.timeLimitStop});

  final AgentRunFeatureStatus status;
  final bool timeLimitStop;

  @override
  Widget build(BuildContext context) {
    final color = agentRunStatusColor(
      context,
      status,
      timeLimitStop: timeLimitStop,
    );
    return Icon(
      agentRunStatusIcon(status, timeLimitStop: timeLimitStop),
      size: 20,
      color: color,
    );
  }
}

String _queryLabel(AppLocalizations l10n, AgentRunHistoryEntry entry) {
  final byteCount = entry.queryByteCount;
  if (byteCount != null) return l10n.agentRunHistoryQueryBytes(byteCount);
  return entry.querySummary ?? l10n.agentRunHistoryQueryFallback;
}

String _statusLabel(
  AppLocalizations l10n,
  AgentRunFeatureStatus status, {
  required bool timeLimitStop,
}) {
  return agentRunStatusLabel(l10n, status, timeLimitStop: timeLimitStop);
}

// No answer at the work time limit reads "Stopped", as its banner does.
bool _stoppedAtTimeLimit(AgentRun run) => agentRunStoppedAtTimeLimit(
  run.status,
  agentRunStatusReasonFromPersistedRun(run),
);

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
