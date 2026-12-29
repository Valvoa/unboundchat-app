// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:intl/intl.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../../../shared/widgets/open_rail/kit/state_card.dart';
import '../../../../shared/widgets/open_rail/pixel_progress.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../../settings/presentation/widgets/settings_card.dart';
import '../../../settings/presentation/widgets/settings_row.dart';
import '../../../settings/presentation/widgets/settings_scaffold.dart';
import '../../hermes_history_import_models.dart';
import '../widgets/hermes_source_platform.dart';

/// "Import past conversations" for one encrypted Hermes agent.
///
/// A pure view: the import controller owns listing, selection and the run.
/// Rows reuse [SettingsRow] (source platform tile, title, platform · date ·
/// count) with the checkbox at the end, like the language picker's radio.
/// The primary action stays pinned under the list, as on the restore page.
class HermesHistoryImportView extends StatefulWidget {
  const HermesHistoryImportView({
    required this.state,
    required this.onToggle,
    required this.onSelectAll,
    required this.onClearSelection,
    required this.onImport,
    required this.onCancel,
    required this.onResume,
    required this.onRetry,
    required this.onShowMore,
    super.key,
  });

  final HermesHistoryImportViewState state;
  final ValueChanged<String> onToggle;
  final VoidCallback onSelectAll;
  final VoidCallback onClearSelection;
  final VoidCallback onImport;
  final VoidCallback onCancel;
  final VoidCallback onResume;
  final VoidCallback onRetry;
  final VoidCallback onShowMore;

  @override
  State<HermesHistoryImportView> createState() =>
      _HermesHistoryImportViewState();
}

class _HermesHistoryImportViewState extends State<HermesHistoryImportView> {
  String? _platform;
  HermesHistoryImportViewState get state => widget.state;
  Iterable<HermesPastConversation> get _visible => state.conversations.where(
    (c) => _platform == null || c.platform == _platform,
  );

  @override
  void didUpdateWidget(covariant HermesHistoryImportView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (_platform != null &&
        state.phase == HermesHistoryListPhase.ready &&
        !state.loadingMore &&
        !state.conversations.any((c) => c.platform == _platform)) {
      _platform = null;
    }
  }

  void _selectVisible(bool clear) {
    if (_platform == null) {
      (clear ? widget.onClearSelection : widget.onSelectAll)();
      return;
    }
    for (final row in _visible.where((c) => c.selectable)) {
      if (state.selected.contains(row.session) == clear) {
        widget.onToggle(row.session);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final selectedCount = state.selected.length;
    // While a run is active or paused, the selection belongs to that run.
    final locked =
        state.running ||
        (state.run?.paused ?? false) ||
        (state.run?.cancelling ?? false);
    return SettingsScaffold(
      title: l10n.hermesImportRowTitle,
      child: Column(
        children: [
          Expanded(
            child: CustomScrollView(
              key: const ValueKey('hermes-import-scroll'),
              slivers: [
                SliverPadding(
                  padding: const EdgeInsets.symmetric(vertical: AppSpacing.l),
                  sliver: SliverMainAxisGroup(
                    slivers: [
                      SliverList.list(
                        children: [
                          OpenRailNote(l10n.hermesImportIntro),
                          if (state.allImported)
                            StateCard(
                              key: const ValueKey('hermes-import-all-done'),
                              margin: const EdgeInsetsDirectional.fromSTEB(
                                AppSpacing.l,
                                0,
                                AppSpacing.l,
                                AppSpacing.s,
                              ),
                              tone: StateCardTone.ok,
                              icon: AppIcons.check,
                              title: l10n.hermesImportAllDone,
                              subtitle: l10n.hermesImportAllDoneSubtitle,
                            )
                          else if (state.run case final run?)
                            _RunCard(run: run),
                          if (state.phase == HermesHistoryListPhase.ready &&
                              !state.loadingMore &&
                              state.platformCounts.length >= 2)
                            _filters(l10n),
                        ],
                      ),
                      ..._list(context, l10n, locked),
                    ],
                  ),
                ),
              ],
            ),
          ),
          if (_action(l10n, selectedCount) case final action?)
            SafeArea(
              top: false,
              child: Padding(
                padding: const EdgeInsets.all(AppSpacing.l),
                child: SizedBox(width: double.infinity, child: action),
              ),
            ),
        ],
      ),
    );
  }

  /// The pinned action always names the next step of the run: import the
  /// selection, cancel the running import, or resume a paused one.
  Widget? _action(AppLocalizations l10n, int selectedCount) {
    final run = state.run;
    if (run != null && run.paused) {
      return CtaButton(
        key: const ValueKey('hermes-import-resume'),
        label: l10n.hermesImportResume,
        icon: AppIcons.history,
        onPressed: widget.onResume,
      );
    }
    if (state.running || (run?.cancelling ?? false)) {
      return CtaButton(
        key: const ValueKey('hermes-import-cancel'),
        label: l10n.cancel,
        variant: CtaVariant.secondary,
        busy: run?.cancelling ?? false,
        onPressed: run?.cancelling ?? false ? null : widget.onCancel,
      );
    }
    if (state.phase != HermesHistoryListPhase.ready ||
        state.selectable.isEmpty) {
      return null;
    }
    return CtaButton(
      key: const ValueKey('hermes-import-action'),
      label: l10n.hermesImportAction(selectedCount),
      icon: AppIcons.download,
      onPressed: selectedCount > 0 ? widget.onImport : null,
    );
  }

  Widget _filters(AppLocalizations l10n) => Padding(
    padding: const EdgeInsetsDirectional.only(
      start: AppSpacing.l,
      top: AppSpacing.xs,
      end: AppSpacing.l,
    ),
    child: Wrap(
      spacing: AppSpacing.s,
      runSpacing: AppSpacing.s,
      children: [
        PillChip(
          key: const ValueKey('hermes-import-filter-all'),
          label: l10n.hermesImportFilterChip(
            l10n.hermesImportFilterAll,
            state.conversations.length,
          ),
          on: _platform == null,
          onTap: () {
            if (_platform != null) setState(() => _platform = null);
          },
        ),
        for (final entry in state.platformCounts)
          PillChip(
            key: ValueKey('hermes-import-filter-${entry.key}'),
            icon: HermesSourcePlatform.icon(entry.key),
            label: l10n.hermesImportFilterChip(
              HermesSourcePlatform.label(l10n, entry.key),
              entry.value,
            ),
            on: _platform == entry.key,
            onTap: () {
              if (_platform != entry.key) setState(() => _platform = entry.key);
            },
          ),
      ],
    ),
  );

  List<Widget> _list(BuildContext context, AppLocalizations l10n, bool locked) {
    switch (state.phase) {
      case HermesHistoryListPhase.loading:
        return [
          const SizedBox(height: AppSpacing.xl),
          Center(child: PixelHopIndicator(label: l10n.loading)),
        ].map((child) => SliverToBoxAdapter(child: child)).toList();
      case HermesHistoryListPhase.failed:
        return [
          const SizedBox(height: AppSpacing.m),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
            child: AppCallout(
              tone: CalloutTone.error,
              icon: AppIcons.errorOutline,
              message: l10n.hermesImportLoadFailed,
            ),
          ),
          const SizedBox(height: AppSpacing.s),
          Center(
            child: TextButton.icon(
              key: const ValueKey('hermes-import-retry'),
              onPressed: widget.onRetry,
              icon: const Icon(AppIcons.refresh, size: 16),
              label: Text(l10n.retry),
              style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
            ),
          ),
        ].map((child) => SliverToBoxAdapter(child: child)).toList();
      case HermesHistoryListPhase.ready:
        break;
    }
    if (state.conversations.isEmpty) {
      return [
        SectionHeader(label: l10n.hermesImportSection),
        SettingsCard(
          children: [
            Padding(
              padding: const EdgeInsets.all(AppSpacing.l),
              child: Text(
                l10n.hermesImportEmpty,
                style: AppTypography.controlValue.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
          ],
        ),
      ].map((child) => SliverToBoxAdapter(child: child)).toList();
    }
    final visible = _visible.toList();
    final selectable = visible.where((c) => c.selectable).toList();
    final allSelected =
        selectable.isNotEmpty &&
        selectable.every((c) => state.selected.contains(c.session));
    return [
      SliverToBoxAdapter(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.end,
          children: [
            Expanded(child: SectionHeader(label: l10n.hermesImportSection)),
            if (selectable.isNotEmpty ||
                (locked &&
                    visible.any(
                      (c) => c.status != HermesPastConversationStatus.imported,
                    )))
              Padding(
                padding: const EdgeInsetsDirectional.only(
                  end: AppSpacing.l,
                  bottom: AppSpacing.xs,
                ),
                child: TextButton(
                  key: const ValueKey('hermes-import-select-all'),
                  onPressed: locked
                      ? null
                      : allSelected
                      ? () => _selectVisible(true)
                      : () => _selectVisible(false),
                  style: TextButton.styleFrom(minimumSize: const Size(44, 44)),
                  child: Text(
                    allSelected
                        ? l10n.hermesImportClearSelection
                        : l10n.hermesImportSelectAll,
                  ),
                ),
              ),
          ],
        ),
      ),
      _inventory(context, visible, locked),
      if (state.hasMore || state.loadingMore)
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsets.only(top: AppSpacing.s),
            child: Center(
              child: state.loadingMore
                  ? const Padding(
                      padding: EdgeInsets.all(AppSpacing.m),
                      child: PixelHopIndicator(),
                    )
                  : TextButton(
                      key: const ValueKey('hermes-import-show-more'),
                      onPressed: widget.onShowMore,
                      style: TextButton.styleFrom(
                        minimumSize: const Size(44, 44),
                      ),
                      child: Text(l10n.hermesImportShowMore),
                    ),
            ),
          ),
        ),
    ];
  }

  Widget _inventory(
    BuildContext context,
    List<HermesPastConversation> visible,
    bool locked,
  ) {
    final indices = {
      for (var i = 0; i < visible.length; i++) ValueKey(visible[i].session): i,
    };
    // Match SettingsCard's panel, border inset and end clipping while letting
    // the viewport build rows instead of laying out the entire inventory.
    return SliverPadding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
      sliver: DecoratedSliver(
        decoration: BoxDecoration(
          color: context.chroma.surface,
          borderRadius: AppRadius.rM,
          border: Border.all(color: context.chroma.borderSubtle),
        ),
        sliver: SliverPadding(
          padding: const EdgeInsets.all(1),
          sliver: _InventoryClip(
            child: SliverList(
              delegate: SliverChildBuilderDelegate(
                (context, index) {
                  final conversation = visible[index];
                  return Material(
                    key: ValueKey(conversation.session),
                    type: MaterialType.transparency,
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (index > 0)
                          ColoredBox(
                            color: context.chroma.borderSubtle,
                            child: const SizedBox(height: 1),
                          ),
                        _PastConversationRow(
                          key: ValueKey(
                            'hermes-import-row-${conversation.session}',
                          ),
                          conversation: conversation,
                          selected: state.selected.contains(
                            conversation.session,
                          ),
                          enabled: !locked && conversation.selectable,
                          onToggle: () => widget.onToggle(conversation.session),
                        ),
                      ],
                    ),
                  );
                },
                childCount: visible.length,
                findChildIndexCallback: (key) => indices[key],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

// The box SettingsCard clips its entire panel once. Keep that same clip for
// lazy rows, including hover/focus paint at the ends of the group.
class _InventoryClip extends SingleChildRenderObjectWidget {
  const _InventoryClip({required super.child});

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderInventoryClip();
}

class _RenderInventoryClip extends RenderProxySliver {
  @override
  void paint(PaintingContext context, Offset offset) {
    final rect = getMaxPaintRect();
    context.pushClipRRect(
      needsCompositing,
      offset,
      rect,
      AppRadius.rM.toRRect(rect),
      super.paint,
    );
  }

  @override
  Rect describeApproximatePaintClip(RenderObject child) => getMaxPaintRect();

  @override
  bool hitTestChildren(
    SliverHitTestResult result, {
    required double mainAxisPosition,
    required double crossAxisPosition,
  }) =>
      AppRadius.rM
          .toRRect(getMaxPaintRect())
          .contains(Offset(crossAxisPosition, mainAxisPosition)) &&
      super.hitTestChildren(
        result,
        mainAxisPosition: mainAxisPosition,
        crossAxisPosition: crossAxisPosition,
      );
}

class _PastConversationRow extends StatelessWidget {
  const _PastConversationRow({
    required this.conversation,
    required this.selected,
    required this.enabled,
    required this.onToggle,
    super.key,
  });

  final HermesPastConversation conversation;
  final bool selected;
  final bool enabled;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final locale = Localizations.localeOf(context).toLanguageTag();
    final title = conversation.title?.trim();
    final platform = HermesSourcePlatform.label(l10n, conversation.platform);
    final started = conversation.startedAt;
    // The year only when it is not this one: keeps the line to one row.
    final date = started.year == DateTime.now().year
        ? DateFormat.MMMd(locale).format(started)
        : DateFormat.yMMMd(locale).format(started);
    final meta = l10n.hermesImportMeta(
      platform,
      date,
      conversation.messageCount,
    );
    final status = conversation.status;
    final rowTitle = title == null || title.isEmpty
        ? l10n.hermesImportUntitled
        : title;
    return Semantics(
      checked: conversation.selectable ? selected : null,
      child: SettingsRow(
        icon: HermesSourcePlatform.icon(conversation.platform),
        title: rowTitle,
        semanticLabel: switch (status) {
          HermesPastConversationStatus.imported =>
            '$rowTitle, ${l10n.hermesImportImported}',
          HermesPastConversationStatus.failed =>
            '$rowTitle, ${l10n.hermesImportNotImported}',
          _ => rowTitle,
        },
        subtitle: meta,
        showChevron: false,
        // Done and in-flight rows are not tappable but stay at full ink.
        enabled:
            enabled ||
            status == HermesPastConversationStatus.imported ||
            status == HermesPastConversationStatus.importing,
        onTap: enabled ? onToggle : null,
        trailing: switch (status) {
          HermesPastConversationStatus.imported => _Imported(
            label: l10n.hermesImportImported,
          ),
          HermesPastConversationStatus.importing => const SizedBox.square(
            dimension: 44,
            child: Center(child: PixelHopIndicator(scale: .6)),
          ),
          HermesPastConversationStatus.queued ||
          HermesPastConversationStatus.available ||
          HermesPastConversationStatus.failed => Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (status == HermesPastConversationStatus.failed)
                Tooltip(
                  message: l10n.hermesImportNotImported,
                  child: Icon(
                    AppIcons.warning,
                    size: 16,
                    color: context.chroma.danger,
                  ),
                ),
              ExcludeFocus(
                child: ExcludeSemantics(
                  child: SizedBox.square(
                    dimension: 44,
                    child: Checkbox(
                      value:
                          selected ||
                          status == HermesPastConversationStatus.queued,
                      onChanged: enabled ? (_) => onToggle() : null,
                    ),
                  ),
                ),
              ),
            ],
          ),
        },
      ),
    );
  }
}

class _Imported extends StatelessWidget {
  const _Imported({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: 44,
    child: Tooltip(
      message: label,
      child: Icon(AppIcons.check, size: 18, color: context.chroma.success),
    ),
  );
}

/// Status of the current run, above the list. Its controls live in the
/// pinned action under the list.
class _RunCard extends StatelessWidget {
  const _RunCard({required this.run});

  final HermesHistoryImportRun run;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    const margin = EdgeInsetsDirectional.fromSTEB(
      AppSpacing.l,
      0,
      AppSpacing.l,
      AppSpacing.s,
    );
    if (run.paused) {
      return StateCard(
        key: const ValueKey('hermes-import-paused'),
        margin: margin,
        icon: AppIcons.history,
        tone: StateCardTone.warn,
        title: l10n.hermesImportPaused(run.done, run.total),
      );
    }
    if (run.finished) {
      return StateCard(
        key: const ValueKey('hermes-import-done'),
        margin: margin,
        icon: run.failed > 0 ? AppIcons.warning : AppIcons.check,
        tone: run.failed > 0 ? StateCardTone.warn : StateCardTone.ok,
        title: l10n.hermesImportDone(run.done),
        subtitle: run.failed > 0
            ? l10n.hermesImportFailedTicked(run.failed)
            : null,
      );
    }
    final label = l10n.hermesImportProgress(run.done, run.total);
    return Padding(
      key: const ValueKey('hermes-import-progress'),
      padding: margin,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          StateCard(
            margin: EdgeInsets.zero,
            icon: AppIcons.download,
            tone: StateCardTone.acc,
            title: label,
            subtitle: l10n.hermesImportKeepUsing,
          ),
          const SizedBox(height: AppSpacing.s),
          PixelProgress(
            value: run.total == 0 ? 0 : run.done / run.total,
            semanticLabel: label,
          ),
        ],
      ),
    );
  }
}
