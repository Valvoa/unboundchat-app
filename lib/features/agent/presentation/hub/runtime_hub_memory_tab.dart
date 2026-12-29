// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/app_logger.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/guarded_action.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../data/providers/agent_memory_provider.dart';
import '../../data/providers/agent_runtime_settings_provider.dart';
import '../../data/providers/runtime_hub_providers.dart';
import '../../data/repositories/agent_memory_store_repository.dart';
import '../../domain/agent_memory.dart';
import '../../domain/memory_store/legacy_archive_reader.dart';
import '../../domain/memory_store/memory_store.dart';
import '../../domain/runtime/learning_receipt.dart';
import 'runtime_hub_keys.dart';
import 'runtime_hub_memory_editor.dart';
import 'runtime_hub_skill_detail.dart' show showRuntimeHubConfirm;
import 'runtime_hub_widgets.dart';

/// Memory: the two bounded Hermes stores with budget bars, changes a
/// background review is waiting to make, and the pre-upgrade archive.
class RuntimeHubMemoryTab extends ConsumerWidget {
  /// Creates the tab.
  const RuntimeHubMemoryTab({
    super.key,
    this.initialMemoryFilter = const AgentMemoryFilter(),
  });

  /// A provenance selection opens only the matching archive results.
  final AgentMemoryFilter initialMemoryFilter;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final state = ref.watch(runtimeHubMemoryStateProvider);
    final pending = ref.watch(runtimeHubPendingProposalsProvider);
    final archive = ref.watch(runtimeHubMemoryArchiveProvider);
    final settings = ref.watch(agentRuntimeSettingsProvider);
    final filtered = initialMemoryFilter != const AgentMemoryFilter();
    var facts = archive.whenData(parseRuntimeMemoryArchive);
    if (filtered) {
      final rows = ref.watch(agentMemoriesProvider(initialMemoryFilter));
      if (facts case AsyncData(:final value)) {
        facts = rows.whenData((rows) {
          // The archive has no provenance IDs. Resolve those in the database,
          // then match the identity the migration preserved in each block.
          final identities = {
            for (final row in rows)
              (row.title.trim(), row.summary.trim(), row.createdAt.toUtc()),
          };
          return value
              .where(
                (fact) => identities.contains((
                  fact.title,
                  fact.summary,
                  fact.createdAt?.toUtc(),
                )),
              )
              .toList();
        });
      }
      AppLogger.instance.event(
        LogEvents.uiNavigationStackObserved,
        fields: {
          'action': LogValue.token('memory_provenance'),
          'filterEnabled': LogValue.flag(filtered),
          'phase': LogValue.token(
            facts.hasError
                ? 'degraded'
                : facts.isLoading
                ? 'loading'
                : 'ready',
          ),
          'count': LogValue.count(facts.asData?.value.length ?? 0),
          if (initialMemoryFilter.sourceAgentRunId case final runId?)
            'runId': LogValue.count(runId),
        },
      );
    }
    return state.view(
      data: (memory) => CustomScrollView(
        slivers: [
          SliverPadding(
            padding: const EdgeInsets.only(bottom: AppSpacing.xl),
            sliver: SliverMainAxisGroup(
              slivers: [
                if (!filtered)
                  SliverToBoxAdapter(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (pending.value case final receipts?
                            when receipts.isNotEmpty)
                          _PendingBlock(receipts: receipts, host: context),
                        _StoreSection(
                          host: context,
                          target: HermesMemoryTarget.memory,
                          entries: memory.memoryEntries,
                          enabled: settings.memoryEnabled,
                        ),
                        _StoreSection(
                          host: context,
                          target: HermesMemoryTarget.user,
                          entries: memory.userEntries,
                          enabled: settings.userProfileEnabled,
                        ),
                      ],
                    ),
                  ),
                facts.when(
                  data: (selected) => _ArchiveSection(
                    host: context,
                    facts: selected,
                    state: memory,
                  ),
                  loading: () => const SliverToBoxAdapter(),
                  // log-hygiene: ignore AsyncValueView below logs this error
                  // as agent.runtime_hub_load.degraded and renders Retry.
                  error: (error, _) => SliverToBoxAdapter(
                    child: facts.view(
                      data: (_) => const SizedBox.shrink(),
                      event: LogEvents.agentRuntimeHubLoadDegraded,
                      fields: {
                        'section': LogValue.token('memory_archive'),
                        'entityKind': LogValue.token('memory_archive'),
                        'errorRuntimeType': LogValue.errorType(error),
                      },
                      onRetry: () {
                        ref.invalidate(runtimeHubMemoryArchiveProvider);
                        if (filtered) {
                          ref.invalidate(
                            agentMemoriesProvider(initialMemoryFilter),
                          );
                        }
                      },
                    ),
                  ),
                ),
                if (!filtered && pending.hasError)
                  SliverToBoxAdapter(
                    child: RuntimeHubNote(
                      l10n.runtimeHubPendingUnavailable,
                      padding: const EdgeInsets.all(AppSpacing.l),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
      loading: () => const Center(child: CircularProgressIndicator()),
      event: LogEvents.agentRuntimeHubLoadDegraded,
      fields: {'section': LogValue.token('memory')},
      style: AsyncErrorStyle.panel,
      onRetry: () => ref.invalidate(runtimeHubMemoryStateProvider),
    );
  }
}

/// The character limit of [target].
int runtimeHubStoreLimit(HermesMemoryTarget target) =>
    target == HermesMemoryTarget.memory ? memoryCharLimit : userCharLimit;

/// Characters used by [entries] in a store.
int runtimeHubUsedChars(List<String> entries) =>
    runtimeHubStoreChars(entries, delimiter: entryDelimiter);

String _storeName(AppLocalizations l10n, HermesMemoryTarget target) =>
    target == HermesMemoryTarget.memory
    ? l10n.runtimeSettingsMemoryTitle
    : l10n.agentMemoryProfileTitle;

class _StoreSection extends ConsumerWidget {
  const _StoreSection({
    required this.host,
    required this.target,
    required this.entries,
    required this.enabled,
  });

  /// The tab's context: it outlives rows that vanish after a write.
  final BuildContext host;
  final HermesMemoryTarget target;
  final List<String> entries;
  final bool enabled;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final limit = runtimeHubStoreLimit(target);
    final used = runtimeHubUsedChars(entries);
    final name = _storeName(l10n, target);
    return Column(
      key: ValueKey(RuntimeHubKeys.store(target.name)),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        RuntimeHubSectionHeader(
          label: name,
          trailing: PillChip(
            key: ValueKey(RuntimeHubKeys.storeAdd(target.name)),
            icon: AppIcons.add,
            label: l10n.runtimeHubMemoryAdd,
            onTap: () => runtimeHubEditEntry(
              host,
              ref,
              target: target,
              entries: entries,
            ),
          ),
        ),
        RuntimeHubNote(
          target == HermesMemoryTarget.memory
              ? l10n.runtimeHubMemoryStoreNote
              : l10n.runtimeHubProfileStoreNote,
        ),
        if (!enabled)
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.m,
              0,
              AppSpacing.m,
              AppSpacing.s,
            ),
            child: AppCallout(
              tone: CalloutTone.info,
              icon: AppIcons.infoOutline,
              message: target == HermesMemoryTarget.memory
                  ? l10n.runtimeHubMemoryOff
                  : l10n.runtimeHubProfileOff,
            ),
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.xs,
            AppSpacing.l,
            AppSpacing.s,
          ),
          child: RuntimeHubBudgetBar(
            key: ValueKey(RuntimeHubKeys.budget(target.name)),
            used: used,
            limit: limit,
            caption: l10n.runtimeHubBudget(
              runtimeHubNumber(context, used),
              runtimeHubNumber(context, limit),
            ),
            semanticLabel: l10n.runtimeHubBudgetSemantic(name),
          ),
        ),
        if (entries.isEmpty)
          RuntimeHubNote(
            target == HermesMemoryTarget.memory
                ? l10n.runtimeHubMemoryEmpty
                : l10n.runtimeHubProfileEmpty,
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.xs,
              AppSpacing.l,
              AppSpacing.s,
            ),
          )
        else
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: c.surfaceRaised,
                borderRadius: AppRadius.rM,
                border: Border.all(color: c.borderSubtle),
              ),
              child: Column(
                children: [
                  for (var i = 0; i < entries.length; i++)
                    _EntryRow(
                      host: host,
                      target: target,
                      index: i,
                      entries: entries,
                      last: i == entries.length - 1,
                    ),
                ],
              ),
            ),
          ),
      ],
    );
  }
}

class _EntryRow extends ConsumerWidget {
  const _EntryRow({
    required this.host,
    required this.target,
    required this.index,
    required this.entries,
    required this.last,
  });

  final BuildContext host;
  final HermesMemoryTarget target;
  final int index;
  final List<String> entries;
  final bool last;

  String get entry => entries[index];

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    return Container(
      key: ValueKey(RuntimeHubKeys.entry(target.name, index)),
      decoration: BoxDecoration(
        border: last ? null : Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.xs,
        AppSpacing.xs,
        AppSpacing.xs,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 12),
            child: Icon(
              target == HermesMemoryTarget.memory
                  ? AppIcons.brain
                  : AppIcons.personOutline,
              size: 16,
              color: c.accentInk,
            ),
          ),
          const SizedBox(width: AppSpacing.m),
          Expanded(
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 10),
              child: SelectableText(
                entry,
                style: AppTypography.note.copyWith(
                  fontSize: 13.5,
                  color: c.textPrimary,
                ),
              ),
            ),
          ),
          RuntimeHubIconButton(
            key: ValueKey(RuntimeHubKeys.entryEdit(target.name, index)),
            icon: AppIcons.editOutlined,
            label: l10n.edit,
            onPressed: () => runtimeHubEditEntry(
              host,
              ref,
              target: target,
              entries: entries,
              original: entry,
            ),
          ),
          RuntimeHubIconButton(
            key: ValueKey(RuntimeHubKeys.entryRemove(target.name, index)),
            icon: AppIcons.deleteOutline,
            label: l10n.runtimeHubEntryRemove,
            onPressed: () => _remove(host, ref),
          ),
        ],
      ),
    );
  }

  Future<void> _remove(BuildContext context, WidgetRef ref) async {
    final l10n = AppLocalizations.of(context)!;
    final repo = ref.read(runtimeHubMemoryRepositoryProvider);
    final outcome = await runGuardedAction<MemoryWriteOutcome>(
      context,
      event: LogEvents.agentRuntimeHubMemoryWriteFailed,
      fields: {
        'action': LogValue.token('remove'),
        'target': LogValue.token(target.name),
      },
      failureMessage: (l10n) => l10n.runtimeHubActionFailed,
      action: () async {
        final result = await repo.apply(
          MemoryToolRequest(target, [
            RemoveMemoryOperation(entry),
          ], isBatch: false),
          applier: MemoryBatchApplier(),
          actor: MemoryWriteActor.user,
        );
        if (result.response['success'] != true) {
          throw StateError('memory_remove_refused');
        }
        return result;
      },
    );
    final undo = outcome?.undo;
    if (outcome == null || !context.mounted) return;
    AppFeedback.show(
      context,
      message: l10n.runtimeHubEntryRemoved,
      level: FeedbackLevel.info,
      actionLabel: undo == null ? null : l10n.runtimeActivityUndo,
      onAction: undo == null
          ? null
          : () => runtimeHubUndo('memory_remove', () async {
              final result = await repo.undo(
                undo,
                actor: MemoryWriteActor.user,
              );
              if (result.response['success'] != true) {
                throw StateError('memory_undo_conflict');
              }
            }),
    );
  }
}

class _PendingBlock extends StatelessWidget {
  const _PendingBlock({required this.receipts, required this.host});

  final List<LearningReceipt> receipts;
  final BuildContext host;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final count = receipts.fold<int>(
      0,
      (sum, receipt) => sum + receipt.actions.length,
    );
    return Padding(
      key: const ValueKey(RuntimeHubKeys.pending),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.m,
        AppSpacing.m,
        AppSpacing.m,
        0,
      ),
      child: OpenCornerBox(
        radius: AppRadius.m,
        hot: true,
        pixelColor: c.warning,
        hotBorderColor: Color.alphaBlend(
          c.warning.withValues(alpha: 0.45),
          c.borderStrong,
        ),
        background: c.surface,
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Semantics(
              header: true,
              child: Row(
                children: [
                  Icon(AppIcons.hourglass, size: 16, color: c.warning),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      l10n.runtimeHubPendingTitle(count),
                      style: AppTypography.rowTitle.copyWith(
                        color: c.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
            ),
            const SizedBox(height: AppSpacing.xs),
            Text(
              l10n.runtimeHubPendingBody,
              style: AppTypography.note.copyWith(color: c.textTertiary),
            ),
            for (final receipt in receipts)
              for (var i = 0; i < receipt.actions.length; i++)
                _ProposalTile(receipt: receipt, index: i, host: host),
          ],
        ),
      ),
    );
  }
}

class _ProposalTile extends ConsumerStatefulWidget {
  const _ProposalTile({
    required this.receipt,
    required this.index,
    required this.host,
  });

  final LearningReceipt receipt;
  final int index;

  /// The tab's context; the tile itself leaves once the proposal resolves.
  final BuildContext host;

  @override
  ConsumerState<_ProposalTile> createState() => _ProposalTileState();
}

class _ProposalTileState extends ConsumerState<_ProposalTile> {
  bool _busy = false;

  LearningAction get _action => widget.receipt.actions[widget.index];

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final proposal = MemoryProposal.fromJson(_action.proposalJson!);
    final target = proposal.target == HermesMemoryTarget.user.name
        ? HermesMemoryTarget.user
        : HermesMemoryTarget.memory;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.m),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Divider(height: 1, thickness: 1, color: c.borderSubtle),
          const SizedBox(height: AppSpacing.m),
          Text(
            '${target == HermesMemoryTarget.memory ? l10n.runtimeHubProposalMemory : l10n.runtimeHubProposalProfile}'
            ' · ${runtimeHubDate(context, widget.receipt.createdAt)}',
            style: AppTypography.metaMono.copyWith(color: c.textTertiary),
          ),
          const SizedBox(height: AppSpacing.s),
          for (final operation in proposal.operations)
            _OperationView(operation: operation),
          const SizedBox(height: AppSpacing.xs),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: AppSpacing.s,
            runSpacing: AppSpacing.s,
            children: [
              RuntimeHubButton(
                key: ValueKey(
                  RuntimeHubKeys.proposalDiscard(
                    widget.receipt.jobUuid,
                    widget.index,
                  ),
                ),
                label: l10n.runtimeActivityDiscard,
                ghost: true,
                onPressed: _busy ? null : () => _decide(approve: false),
              ),
              RuntimeHubButton(
                key: ValueKey(
                  RuntimeHubKeys.proposalApprove(
                    widget.receipt.jobUuid,
                    widget.index,
                  ),
                ),
                label: l10n.runtimeActivityApprove,
                icon: AppIcons.check,
                onPressed: _busy ? null : () => _decide(approve: true),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _decide({required bool approve}) async {
    final source = ref.read(runtimeHubProposalSourceProvider);
    final host = widget.host;
    final done = await runGuardedAction<bool>(
      host,
      event: LogEvents.agentRuntimeHubProposalFailed,
      fields: {'action': LogValue.token(approve ? 'approve' : 'discard')},
      setBusy: (busy) {
        if (mounted) setState(() => _busy = busy);
      },
      failureMessage: (l10n) => approve
          ? l10n.runtimeHubProposalApproveFailed
          : l10n.runtimeHubActionFailed,
      action: () async {
        if (approve) {
          await source.approve(widget.receipt, _action);
        } else {
          await source.discard(widget.receipt, _action);
        }
        return true;
      },
    );
    if (done != true || !host.mounted) return;
    final l10n = AppLocalizations.of(host)!;
    AppFeedback.success(
      host,
      approve ? l10n.runtimeActivityApproved : l10n.runtimeHubProposalDiscarded,
    );
  }
}

class _OperationView extends StatelessWidget {
  const _OperationView({required this.operation});

  final Map<String, Object?> operation;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final action = operation['action'];
    final before = (operation['matched_entry'] ?? operation['old_text'])
        ?.toString();
    final after = operation['content']?.toString();
    final label = switch (action) {
      'add' => l10n.runtimeHubOperationAdd,
      'replace' => l10n.runtimeHubOperationReplace,
      _ => l10n.runtimeHubOperationRemove,
    };
    Widget line(String text, {required bool added}) => Container(
      margin: const EdgeInsets.only(top: AppSpacing.xs),
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.s,
        vertical: 6,
      ),
      decoration: BoxDecoration(
        color: added ? c.successContainer : c.dangerContainer,
        borderRadius: BorderRadius.circular(AppRadius.xs),
      ),
      child: Semantics(
        label: '${added ? '+' : '−'} $text',
        excludeSemantics: true,
        child: Text(
          text,
          style: AppTypography.note.copyWith(
            fontSize: 13,
            color: c.textPrimary,
            decoration: added ? null : TextDecoration.lineThrough,
            decorationColor: c.danger,
          ),
        ),
      ),
    );
    return Padding(
      padding: const EdgeInsets.only(bottom: AppSpacing.s),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          RuntimeHubTag(
            label: label,
            tone: action == 'add'
                ? RuntimeHubTagTone.ok
                : action == 'replace'
                ? RuntimeHubTagTone.warn
                : RuntimeHubTagTone.bad,
          ).alignStart(),
          if (action != 'add' && before != null && before.isNotEmpty)
            line(before, added: false),
          if (action != 'remove' && after != null && after.isNotEmpty)
            line(after, added: true),
        ],
      ),
    );
  }
}

extension on Widget {
  Widget alignStart() =>
      Align(alignment: AlignmentDirectional.centerStart, child: this);
}

class _ArchiveSection extends ConsumerStatefulWidget {
  const _ArchiveSection({
    required this.host,
    required this.facts,
    required this.state,
  });

  final BuildContext host;
  final List<RuntimeArchivedFact> facts;
  final MemoryStoreState state;

  @override
  ConsumerState<_ArchiveSection> createState() => _ArchiveSectionState();
}

class _ArchiveSectionState extends ConsumerState<_ArchiveSection> {
  static const _collapsed = 5;
  bool _showAll = false;
  bool _busy = false;
  final _expanded = <Key>{};

  Future<void> _menu(BuildContext anchor) async {
    final l10n = AppLocalizations.of(anchor)!;
    final choice = await showRuntimeHubMenu<bool>(anchor, [
      RuntimeHubMenuItem(
        value: true,
        icon: AppIcons.deleteOutline,
        label: l10n.runtimeHubArchiveDeleteAll,
        danger: true,
      ),
    ]);
    if (choice != true || !mounted) return;
    await _deleteAll();
  }

  Future<void> _deleteAll() async {
    final host = widget.host;
    final l10n = AppLocalizations.of(host)!;
    final confirmed = await showRuntimeHubConfirm(
      host,
      title: l10n.runtimeHubArchiveDeleteAllTitle,
      body: l10n.runtimeHubArchiveDeleteAllBody,
      confirm: l10n.delete,
      destructive: true,
    );
    if (!confirmed || !mounted || !host.mounted) return;
    final eraser = ref.read(runtimeHubArchiveEraserProvider);
    final deleted = await runGuardedAction<int>(
      host,
      event: LogEvents.agentRuntimeHubMemoryWriteFailed,
      fields: {'action': LogValue.token('archive_delete_all')},
      // Every archived row is its own tombstone; a large archive takes a
      // while and must not be reported as failed while it is still going.
      within: InteractionBudgets.longOperation,
      setBusy: (busy) {
        if (mounted) setState(() => _busy = busy);
      },
      failureMessage: (l10n) => l10n.runtimeHubActionFailed,
      action: eraser.deleteAll,
    );
    if (deleted == null || !host.mounted) return;
    AppFeedback.success(host, l10n.runtimeHubArchiveDeletedAll);
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final facts = widget.facts;
    if (facts.isEmpty) {
      _expanded.clear();
      return const SliverToBoxAdapter();
    }
    final shownCount = _showAll
        ? facts.length
        : facts.length.clamp(0, _collapsed);
    // Preserve fact + duplicate ordinal identity in one pass. Expansion lives
    // outside the lazy rows so scrolling a row away does not collapse it.
    final copies = <RuntimeArchivedFact, int>{};
    final keys = <Key>[];
    final indices = <Key, int>{};
    for (var i = 0; i < facts.length; i++) {
      final fact = facts[i];
      final copy = copies[fact] ?? 0;
      final key = ValueKey((fact, copy));
      copies[fact] = copy + 1;
      keys.add(key);
      if (i < shownCount) indices[key] = i;
    }
    _expanded.retainAll(keys);
    return SliverMainAxisGroup(
      key: const ValueKey(RuntimeHubKeys.archive),
      slivers: [
        SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              RuntimeHubSectionHeader(
                label: l10n.runtimeHubArchiveTitle,
                trailing: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      runtimeHubNumber(context, facts.length),
                      style: AppTypography.metaMono.copyWith(
                        color: c.textTertiary,
                      ),
                    ),
                    Builder(
                      builder: (anchor) => RuntimeHubIconButton(
                        key: const ValueKey(RuntimeHubKeys.archiveMenu),
                        icon: AppIcons.moreVert,
                        label: l10n.runtimeHubMoreActions(
                          l10n.runtimeHubArchiveTitle,
                        ),
                        onPressed: _busy ? null : () => _menu(anchor),
                      ),
                    ),
                  ],
                ),
              ),
              RuntimeHubNote(l10n.runtimeHubArchiveNote),
            ],
          ),
        ),
        SliverPadding(
          padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
          sliver: DecoratedSliver(
            decoration: BoxDecoration(
              color: c.surfaceRaised,
              borderRadius: AppRadius.rM,
              border: Border.all(color: c.borderSubtle),
            ),
            sliver: SliverList.builder(
              itemCount: shownCount,
              findChildIndexCallback: (key) => indices[key],
              itemBuilder: (context, i) => _ArchivedFactRow(
                key: keys[i],
                host: widget.host,
                index: i,
                fact: facts[i],
                state: widget.state,
                last: i == shownCount - 1,
                expanded: _expanded.contains(keys[i]),
                onToggleExpanded: () => setState(() {
                  if (!_expanded.add(keys[i])) _expanded.remove(keys[i]);
                }),
              ),
            ),
          ),
        ),
        if (facts.length > _collapsed)
          SliverToBoxAdapter(
            child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: Padding(
                padding: const EdgeInsetsDirectional.only(start: AppSpacing.s),
                child: Interactive(
                  key: const ValueKey(RuntimeHubKeys.archiveShowAll),
                  style: InteractiveStyle.action,
                  semanticLabel: _showAll
                      ? l10n.runtimeHubArchiveShowFewer
                      : l10n.runtimeHubArchiveShowAll(facts.length),
                  onTap: () => setState(() => _showAll = !_showAll),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 44),
                    child: Center(
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: AppSpacing.s,
                        ),
                        child: Text(
                          _showAll
                              ? l10n.runtimeHubArchiveShowFewer
                              : l10n.runtimeHubArchiveShowAll(facts.length),
                          style: AppTypography.controlLabel.copyWith(
                            color: c.accentInk,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
      ],
    );
  }
}

class _ArchivedFactRow extends ConsumerStatefulWidget {
  const _ArchivedFactRow({
    super.key,
    required this.host,
    required this.index,
    required this.fact,
    required this.state,
    required this.last,
    required this.expanded,
    required this.onToggleExpanded,
  });

  final BuildContext host;
  final int index;
  final RuntimeArchivedFact fact;
  final MemoryStoreState state;
  final bool last;
  final bool expanded;
  final VoidCallback onToggleExpanded;

  @override
  ConsumerState<_ArchivedFactRow> createState() => _ArchivedFactRowState();
}

class _ArchivedFactRowState extends ConsumerState<_ArchivedFactRow> {
  bool _busy = false;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final fact = widget.fact;
    final text = fact.memoryText;
    final inMemory = widget.state.memoryEntries.contains(text);
    final inProfile = widget.state.userEntries.contains(text);
    final details = fact.details.trim();
    return Container(
      key: ValueKey(RuntimeHubKeys.archived(widget.index)),
      decoration: BoxDecoration(
        border: widget.last
            ? null
            : Border(bottom: BorderSide(color: c.borderSubtle)),
      ),
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.m,
        AppSpacing.s,
        AppSpacing.xs,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Semantics(
            button: true,
            expanded: widget.expanded,
            child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              onTap: widget.onToggleExpanded,
              child: AnimatedSize(
                duration: AppMotion.accessible(context, AppMotion.med),
                curve: AppMotion.easeOut,
                alignment: AlignmentDirectional.topStart,
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Wrap(
                      spacing: 6,
                      runSpacing: AppSpacing.xs,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Text(
                          fact.title,
                          style: AppTypography.rowTitle.copyWith(
                            fontSize: 13.5,
                            color: c.textPrimary,
                          ),
                        ),
                        if (fact.type.isNotEmpty)
                          RuntimeHubTag(
                            label: runtimeHubFactTypeLabel(l10n, fact.type),
                          ),
                      ],
                    ),
                    if (fact.summary.isNotEmpty &&
                        fact.summary != fact.title) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        fact.summary,
                        maxLines: widget.expanded ? null : 3,
                        overflow: widget.expanded
                            ? null
                            : TextOverflow.ellipsis,
                        style: AppTypography.note.copyWith(
                          fontSize: 13,
                          color: c.textSecondary,
                        ),
                      ),
                    ],
                    if (widget.expanded && details.isNotEmpty) ...[
                      const SizedBox(height: AppSpacing.s),
                      Text(
                        details,
                        style: AppTypography.note.copyWith(
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                    if (fact.createdAt != null) ...[
                      const SizedBox(height: AppSpacing.xs),
                      Text(
                        runtimeHubDate(context, fact.createdAt!),
                        style: AppTypography.metaMono.copyWith(
                          fontSize: 10.5,
                          color: c.textTertiary,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
          Row(
            children: [
              if (inMemory || inProfile)
                RuntimeHubTag(
                  label: inMemory
                      ? l10n.runtimeHubArchiveInMemory
                      : l10n.runtimeHubArchiveInProfile,
                  tone: RuntimeHubTagTone.ok,
                )
              else
                PillChip(
                  key: ValueKey(RuntimeHubKeys.archivedAdd(widget.index)),
                  icon: AppIcons.add,
                  label: l10n.runtimeHubArchiveAdd,
                  onTap: _busy ? null : () => _add(HermesMemoryTarget.memory),
                ),
              const Spacer(),
              Builder(
                builder: (anchor) => RuntimeHubIconButton(
                  key: ValueKey(RuntimeHubKeys.archivedMenu(widget.index)),
                  icon: AppIcons.moreVert,
                  label: l10n.runtimeHubMoreActions(fact.title),
                  onPressed: _busy
                      ? null
                      : () => _menu(anchor, inStore: inMemory || inProfile),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Future<void> _menu(BuildContext anchor, {required bool inStore}) async {
    final l10n = AppLocalizations.of(anchor)!;
    final choice = await showRuntimeHubMenu<_FactAction>(anchor, [
      if (!inStore) ...[
        RuntimeHubMenuItem(
          value: _FactAction.addProfile,
          icon: AppIcons.personOutline,
          label: l10n.runtimeHubArchiveAddProfile,
        ),
        RuntimeHubMenuItem(
          value: _FactAction.editAdd,
          icon: AppIcons.editOutlined,
          label: l10n.runtimeHubArchiveEditAdd,
        ),
      ],
      RuntimeHubMenuItem(
        value: _FactAction.delete,
        icon: AppIcons.deleteOutline,
        label: l10n.delete,
        danger: true,
      ),
    ]);
    if (!mounted || choice == null) return;
    switch (choice) {
      case _FactAction.addProfile:
        await _add(HermesMemoryTarget.user);
      case _FactAction.editAdd:
        await _editThenAdd(HermesMemoryTarget.memory);
      case _FactAction.delete:
        await _delete();
    }
  }

  /// Deletes the fact everywhere after the user confirms. The row leaves
  /// once the archive is rewritten, so feedback goes to the tab.
  Future<void> _delete() async {
    final host = widget.host;
    final l10n = AppLocalizations.of(host)!;
    final confirmed = await showRuntimeHubConfirm(
      host,
      title: l10n.runtimeHubArchiveDeleteTitle,
      body: l10n.runtimeHubArchiveDeleteBody(widget.fact.title),
      confirm: l10n.delete,
      destructive: true,
    );
    if (!confirmed || !mounted || !host.mounted) return;
    final eraser = ref.read(runtimeHubArchiveEraserProvider);
    final deleted = await runGuardedAction<int>(
      host,
      event: LogEvents.agentRuntimeHubMemoryWriteFailed,
      fields: {'action': LogValue.token('archive_delete')},
      setBusy: (busy) {
        if (mounted) setState(() => _busy = busy);
      },
      failureMessage: (l10n) => l10n.runtimeHubActionFailed,
      action: () => eraser.deleteFact(widget.fact),
    );
    if (deleted == null || !host.mounted) return;
    AppFeedback.success(host, l10n.runtimeHubArchiveDeleted);
  }

  List<String> _entries(HermesMemoryTarget target) =>
      widget.state.entriesFor(target);

  Future<void> _editThenAdd(HermesMemoryTarget target) => runtimeHubEditEntry(
    widget.host,
    ref,
    target: target,
    entries: _entries(target),
    initialText: widget.fact.memoryText,
  );

  /// The deterministic append of PLAN §2a: no model call, and nothing is
  /// written when the fact does not fit the store's budget.
  Future<void> _add(HermesMemoryTarget target) async {
    final host = widget.host;
    final l10n = AppLocalizations.of(host)!;
    final text = widget.fact.memoryText;
    final entries = _entries(target);
    final limit = runtimeHubStoreLimit(target);
    final used = runtimeHubUsedChars(entries);
    final after = runtimeHubUsedChars([...entries, text]);
    final tooLong = text.runes.length > runtimeHubMaxEntryChars;
    if (after > limit || tooLong) {
      final edit = await showRuntimeHubStoreFullDialog(
        host,
        target: target,
        needed: after - used,
        used: used,
        limit: limit,
        entryTooLong: tooLong,
      );
      if (edit && mounted) await _editThenAdd(target);
      return;
    }
    final repo = ref.read(runtimeHubMemoryRepositoryProvider);
    final outcome = await runGuardedAction<MemoryWriteOutcome>(
      host,
      event: LogEvents.agentRuntimeHubMemoryWriteFailed,
      fields: {
        'action': LogValue.token('archive_add'),
        'target': LogValue.token(target.name),
      },
      setBusy: (busy) {
        if (mounted) setState(() => _busy = busy);
      },
      failureMessage: (l10n) => l10n.runtimeHubActionFailed,
      action: () async {
        final result = await repo.addFromArchive(text, target: target);
        if (result.response['success'] != true) {
          throw StateError('memory_archive_add_refused');
        }
        return result;
      },
    );
    final undo = outcome?.undo;
    if (outcome == null || !host.mounted) return;
    AppFeedback.show(
      host,
      message: target == HermesMemoryTarget.memory
          ? l10n.runtimeHubArchiveAddedMemory
          : l10n.runtimeHubArchiveAddedProfile,
      level: FeedbackLevel.success,
      actionLabel: undo == null ? null : l10n.runtimeActivityUndo,
      onAction: undo == null
          ? null
          : () => runtimeHubUndo('archive_add', () async {
              final result = await repo.undo(
                undo,
                actor: MemoryWriteActor.user,
              );
              if (result.response['success'] != true) {
                throw StateError('memory_undo_conflict');
              }
            }),
    );
  }
}

enum _FactAction { addProfile, editAdd, delete }

/// The localized tag of an archived memory type (the old `AgentMemoryType`
/// names the migration wrote as `## ` headings).
String runtimeHubFactTypeLabel(AppLocalizations l10n, String type) =>
    switch (type) {
      'preference' => l10n.runtimeHubFactPreference,
      'decision' => l10n.runtimeHubFactDecision,
      'profile' => l10n.runtimeHubFactProfile,
      'digest' => l10n.runtimeHubFactDigest,
      'other' => l10n.runtimeHubFactOther,
      _ => type,
    };
