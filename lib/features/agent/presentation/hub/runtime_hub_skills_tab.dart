// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/widgets/async_value_view.dart';
import '../../../../shared/widgets/open_rail/kit/pill_chip.dart';
import '../../data/providers/runtime_hub_providers.dart';
import '../../domain/skills/skill_model.dart';
import 'runtime_hub_keys.dart';
import 'runtime_hub_skill_detail.dart';
import 'runtime_hub_skill_import.dart';
import 'runtime_hub_skill_labels.dart';
import 'runtime_hub_widgets.dart';

/// Which skills the library shows.
enum RuntimeHubSkillFilter {
  /// Every skill that is not archived.
  all,

  /// Skills the user wrote or adopted.
  yours,

  /// Skills the agent wrote.
  learned,

  /// Skills that ship with the app.
  bundled,

  /// Skills imported from a file, folder or address.
  imported,

  /// Archived skills, which can be restored.
  archived,
}

/// Whether [skill] belongs under [filter].
bool runtimeHubSkillMatchesFilter(
  SkillPackage skill,
  RuntimeHubSkillFilter filter,
) {
  final archived = skill.state == SkillState.archived;
  return switch (filter) {
    RuntimeHubSkillFilter.archived => archived,
    RuntimeHubSkillFilter.all => !archived,
    RuntimeHubSkillFilter.yours =>
      !archived && skill.provenance == SkillProvenance.user,
    RuntimeHubSkillFilter.learned =>
      !archived && skill.provenance == SkillProvenance.agent,
    RuntimeHubSkillFilter.bundled =>
      !archived && skill.provenance == SkillProvenance.bundled,
    RuntimeHubSkillFilter.imported =>
      !archived && skill.provenance == SkillProvenance.imported,
  };
}

/// Whether [skill] matches the search [query] (name, description, tags or
/// category).
bool runtimeHubSkillMatchesQuery(SkillPackage skill, String query) {
  final needle = query.trim().toLowerCase();
  if (needle.isEmpty) return true;
  return skill.name.toLowerCase().contains(needle) ||
      skill.description.toLowerCase().contains(needle) ||
      (skill.category ?? '').toLowerCase().contains(needle) ||
      skill.tags.any((tag) => tag.toLowerCase().contains(needle));
}

/// The skills library: every skill grouped by category, with provenance and
/// state, search, import, and a detail page per skill.
class RuntimeHubSkillsTab extends ConsumerStatefulWidget {
  /// Creates the tab.
  const RuntimeHubSkillsTab({super.key});

  @override
  ConsumerState<RuntimeHubSkillsTab> createState() =>
      _RuntimeHubSkillsTabState();
}

class _RuntimeHubSkillsTabState extends ConsumerState<RuntimeHubSkillsTab> {
  final _search = TextEditingController();
  RuntimeHubSkillFilter _filter = RuntimeHubSkillFilter.all;

  @override
  void initState() {
    super.initState();
    _search.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final skills = ref.watch(runtimeHubSkillsProvider);
    return skills.view(
      data: _content,
      loading: () => const Center(child: CircularProgressIndicator()),
      event: LogEvents.agentRuntimeHubLoadDegraded,
      fields: {'section': LogValue.token('skills')},
      style: AsyncErrorStyle.panel,
      onRetry: () => ref.invalidate(runtimeHubSkillsProvider),
    );
  }

  Widget _content(List<SkillPackage> all) {
    final l10n = AppLocalizations.of(context)!;
    final counts = {
      for (final filter in RuntimeHubSkillFilter.values)
        filter: all
            .where((skill) => runtimeHubSkillMatchesFilter(skill, filter))
            .length,
    };
    // A filter emptied by a restore or adopt falls back to All.
    final filter = counts[_filter] == 0 ? RuntimeHubSkillFilter.all : _filter;
    final visible =
        all
            .where(
              (skill) =>
                  runtimeHubSkillMatchesFilter(skill, filter) &&
                  runtimeHubSkillMatchesQuery(skill, _search.text),
            )
            .toList()
          ..sort((a, b) {
            if (a.pinned != b.pinned) return a.pinned ? -1 : 1;
            return a.name.compareTo(b.name);
          });
    final groups = <String, List<SkillPackage>>{};
    for (final skill in visible) {
      groups
          .putIfAbsent(runtimeHubCategoryLabel(l10n, skill.category), () => [])
          .add(skill);
    }
    final other = runtimeHubCategoryLabel(l10n, null);
    final ordered = groups.keys.toList()
      ..sort((a, b) {
        // Uncategorized skills (usually the user's own) come last.
        if ((a == other) != (b == other)) return a == other ? 1 : -1;
        return a.toLowerCase().compareTo(b.toLowerCase());
      });
    return CustomScrollView(
      slivers: [
        SliverToBoxAdapter(
          child: Padding(
            padding: const EdgeInsetsDirectional.fromSTEB(
              AppSpacing.m,
              AppSpacing.m,
              AppSpacing.m,
              0,
            ),
            child: Row(
              children: [
                Expanded(child: _SearchField(controller: _search)),
                const SizedBox(width: AppSpacing.s),
                PillChip(
                  key: const ValueKey(RuntimeHubKeys.skillImport),
                  icon: AppIcons.download,
                  label: l10n.runtimeHubSkillImport,
                  onTap: () => showRuntimeHubSkillImport(context, ref),
                ),
              ],
            ),
          ),
        ),
        SliverToBoxAdapter(
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(
              horizontal: AppSpacing.m,
              vertical: AppSpacing.xs,
            ),
            child: Row(
              children: [
                for (final option in RuntimeHubSkillFilter.values)
                  if (option == RuntimeHubSkillFilter.all ||
                      counts[option]! > 0)
                    Padding(
                      padding: const EdgeInsetsDirectional.only(
                        end: AppSpacing.s,
                      ),
                      child: PillChip(
                        key: ValueKey(RuntimeHubKeys.skillFilter(option.name)),
                        label: runtimeHubSkillFilterLabel(
                          l10n,
                          option,
                          counts[option]!,
                        ),
                        on: option == filter,
                        onTap: () => setState(() => _filter = option),
                      ),
                    ),
              ],
            ),
          ),
        ),
        if (filter == RuntimeHubSkillFilter.archived)
          SliverToBoxAdapter(
            child: RuntimeHubNote(
              l10n.runtimeHubSkillArchivedNote,
              padding: const EdgeInsetsDirectional.fromSTEB(
                AppSpacing.l,
                AppSpacing.s,
                AppSpacing.l,
                0,
              ),
            ),
          ),
        if (visible.isEmpty)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.all(AppSpacing.xl),
              child: Text(
                all.isEmpty
                    ? l10n.runtimeHubSkillsEmpty
                    : l10n.runtimeHubSkillsNoMatch,
                textAlign: TextAlign.center,
                style: AppTypography.note.copyWith(
                  fontSize: 13,
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
          ),
        for (final category in ordered) ...[
          SliverToBoxAdapter(
            child: RuntimeHubSectionHeader(
              label: category,
              trailing: Padding(
                padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
                child: Text(
                  runtimeHubNumber(context, groups[category]!.length),
                  style: AppTypography.metaMono.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
            ),
          ),
          SliverList.list(
            children: [
              for (final skill in groups[category]!)
                RuntimeHubSkillRow(skill: skill),
            ],
          ),
        ],
        const SliverToBoxAdapter(child: SizedBox(height: AppSpacing.xl)),
      ],
    );
  }
}

class _SearchField extends StatefulWidget {
  const _SearchField({required this.controller});

  final TextEditingController controller;

  @override
  State<_SearchField> createState() => _SearchFieldState();
}

class _SearchFieldState extends State<_SearchField> {
  final _focus = FocusNode();

  @override
  void initState() {
    super.initState();
    _focus.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final focused = _focus.hasFocus;
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.fast),
      constraints: const BoxConstraints(minHeight: 44),
      decoration: BoxDecoration(
        color: c.surface,
        borderRadius: BorderRadius.circular(AppRadius.button),
        border: Border.all(color: focused ? c.accent : c.borderSubtle),
        boxShadow: focused
            ? [BoxShadow(color: c.accentContainer, spreadRadius: 4)]
            : null,
      ),
      child: Row(
        children: [
          const SizedBox(width: AppSpacing.m),
          Icon(AppIcons.search, size: 18, color: c.textTertiary),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: TextField(
              key: const ValueKey(RuntimeHubKeys.skillSearch),
              controller: widget.controller,
              focusNode: _focus,
              cursorColor: c.accent,
              textInputAction: TextInputAction.search,
              style: AppTypography.controlValue.copyWith(
                fontSize: 14,
                color: c.textPrimary,
              ),
              decoration: InputDecoration(
                isDense: true,
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                contentPadding: const EdgeInsets.symmetric(vertical: 12),
                hintText: l10n.runtimeHubSkillSearchHint,
                hintStyle: AppTypography.controlValue.copyWith(
                  fontSize: 14,
                  color: c.textTertiary,
                ),
              ),
            ),
          ),
          if (widget.controller.text.isNotEmpty)
            RuntimeHubIconButton(
              icon: AppIcons.close,
              label: l10n.clear,
              onPressed: widget.controller.clear,
            ),
        ],
      ),
    );
  }
}

/// One skill in the library list.
class RuntimeHubSkillRow extends StatelessWidget {
  /// Creates the row.
  const RuntimeHubSkillRow({super.key, required this.skill});

  /// The skill.
  final SkillPackage skill;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final c = context.chroma;
    final archived = skill.state == SkillState.archived;
    final semantic = [
      skill.name,
      runtimeHubProvenanceLabel(l10n, skill.provenance),
      if (skill.state != SkillState.active)
        runtimeHubStateLabel(l10n, skill.state),
      if (skill.pinned) l10n.runtimeHubTagPinned,
      skill.description,
    ].join(', ');
    return Interactive(
      key: ValueKey(RuntimeHubKeys.skill(skill.name)),
      style: InteractiveStyle.row,
      semanticLabel: semantic,
      onTap: () => Navigator.of(context).push(
        platformPageRoute(
          builder: (_) => RuntimeHubSkillDetailScreen(name: skill.name),
        ),
      ),
      child: ExcludeSemantics(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Opacity(
              opacity: archived ? 0.6 : 1,
              child: Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: c.surfaceRaised,
                  borderRadius: BorderRadius.circular(AppRadius.tile),
                  border: Border.all(color: c.borderSubtle),
                ),
                alignment: Alignment.center,
                child: Icon(
                  runtimeHubProvenanceIcon(skill.provenance),
                  size: 16,
                  color: skill.provenance == SkillProvenance.agent
                      ? c.accentInk
                      : c.textSecondary,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Wrap(
                    spacing: 6,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        skill.name,
                        style: AppTypography.rowTitle.copyWith(
                          fontSize: 13.5,
                          color: archived ? c.textSecondary : c.textPrimary,
                        ),
                      ),
                      if (skill.pinned)
                        Icon(AppIcons.pushPin, size: 13, color: c.accentInk),
                      RuntimeHubSkillTags(skill: skill),
                    ],
                  ),
                  if (skill.description.isNotEmpty) ...[
                    const SizedBox(height: 2),
                    Text(
                      skill.description,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.note.copyWith(
                        height: 1.4,
                        color: c.textTertiary,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Padding(
              padding: const EdgeInsets.only(top: AppSpacing.s),
              child: Icon(
                AppIcons.chevronRight,
                size: 14,
                color: c.textDisabled,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// Provenance and state tags of a skill.
class RuntimeHubSkillTags extends StatelessWidget {
  /// Creates the tags.
  const RuntimeHubSkillTags({super.key, required this.skill});

  /// The skill.
  final SkillPackage skill;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Wrap(
      spacing: AppSpacing.xs,
      runSpacing: AppSpacing.xs,
      children: [
        RuntimeHubTag(
          label: runtimeHubProvenanceLabel(l10n, skill.provenance),
          tone: switch (skill.provenance) {
            SkillProvenance.agent => RuntimeHubTagTone.accent,
            SkillProvenance.user => RuntimeHubTagTone.ok,
            _ => RuntimeHubTagTone.neutral,
          },
        ),
        if (skill.state != SkillState.active)
          RuntimeHubTag(
            label: runtimeHubStateLabel(l10n, skill.state),
            tone: skill.state == SkillState.stale
                ? RuntimeHubTagTone.warn
                : RuntimeHubTagTone.neutral,
          ),
      ],
    );
  }
}
