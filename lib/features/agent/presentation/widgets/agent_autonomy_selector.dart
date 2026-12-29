// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/widgets/open_rail/kit/pixel_meter.dart';
import '../../domain/agent_permission.dart';

/// Full localized title of an autonomy mode, e.g. "Semi-autonomous".
String agentAutonomyLabel(AppLocalizations l10n, AgentAutonomyMode mode) =>
    switch (mode) {
      AgentAutonomyMode.askEveryTime => l10n.agentAutonomyAskEveryTime,
      AgentAutonomyMode.semiAutonomous => l10n.agentAutonomySemiAutonomous,
      AgentAutonomyMode.fullyAutonomous => l10n.agentAutonomyFullyAutonomous,
    };

/// Compact label for tight placements such as the composer chip.
String agentAutonomyShortLabel(AppLocalizations l10n, AgentAutonomyMode mode) =>
    switch (mode) {
      AgentAutonomyMode.askEveryTime => l10n.agentAutonomyShortAsk,
      AgentAutonomyMode.semiAutonomous => l10n.agentAutonomyShortSemi,
      AgentAutonomyMode.fullyAutonomous => l10n.agentAutonomyShortFull,
    };

/// The one glyph each mode uses everywhere it appears.
IconData agentAutonomyIcon(AgentAutonomyMode mode) => switch (mode) {
  AgentAutonomyMode.askEveryTime => AppIcons.hand,
  AgentAutonomyMode.semiAutonomous => AppIcons.shieldCheck,
  AgentAutonomyMode.fullyAutonomous => AppIcons.zap,
};

/// Plain-language description of one autonomy mode for the option cards.
///
/// The lists restate the accepted policy for people, not the internal
/// permission categories, so they are written copy rather than derived.
class _AutonomyCopy {
  const _AutonomyCopy({
    required this.title,
    required this.summary,
    this.doesOnItsOwn = const [],
    this.asksFirst = const [],
    this.caution,
    this.recommended = false,
  });

  factory _AutonomyCopy.of(AppLocalizations l10n, AgentAutonomyMode mode) {
    return switch (mode) {
      AgentAutonomyMode.askEveryTime => _AutonomyCopy(
        title: l10n.agentAutonomyAskEveryTime,
        summary: l10n.agentAutonomyAskSummary,
        doesOnItsOwn: [
          l10n.agentAutonomyAskReadsChatFiles,
          l10n.agentAutonomyAskReadsProjectFiles,
          l10n.agentAutonomyAskReadsMemory,
        ],
        asksFirst: [
          l10n.agentAutonomyAskWritesFiles,
          l10n.agentAutonomyAskWebAndPages,
          l10n.agentAutonomyAskSavesMemories,
          l10n.agentAutonomyAskSending,
        ],
      ),
      AgentAutonomyMode.semiAutonomous => _AutonomyCopy(
        title: l10n.agentAutonomySemiAutonomous,
        summary: l10n.agentAutonomySemiSummary,
        recommended: true,
        doesOnItsOwn: [
          l10n.agentAutonomySemiSearches,
          l10n.agentAutonomySemiBrowses,
          l10n.agentAutonomySemiFiles,
          l10n.agentAutonomySemiMemories,
        ],
        asksFirst: [
          l10n.agentAutonomySemiAccounts,
          l10n.agentAutonomySemiOwnAddress,
          l10n.agentAutonomySemiPcCommands,
        ],
      ),
      AgentAutonomyMode.fullyAutonomous => _AutonomyCopy(
        title: l10n.agentAutonomyFullyAutonomous,
        summary: l10n.agentAutonomyFullSummary,
        doesOnItsOwn: [
          l10n.agentAutonomyFullEverythingSemi,
          l10n.agentAutonomyFullAccounts,
          l10n.agentAutonomyFullAnyAddress,
          l10n.agentAutonomyFullPcCommands,
        ],
        asksFirst: [
          l10n.agentAutonomyFullPayments,
          l10n.agentAutonomyFullDestructive,
          l10n.agentAutonomyFullSecrets,
        ],
        caution: l10n.agentAutonomyFullCaution,
      ),
    };
  }

  final String title;
  final String summary;
  final List<String> doesOnItsOwn;
  final List<String> asksFirst;
  final String? caution;
  final bool recommended;

  String semanticLabel(AppLocalizations l10n) => [
    title,
    if (recommended) l10n.agentAutonomyRecommended,
    summary,
    if (doesOnItsOwn.isNotEmpty)
      '${l10n.agentAutonomyDoesOnItsOwn}: ${doesOnItsOwn.join(', ')}',
    if (asksFirst.isNotEmpty)
      '${l10n.agentAutonomyAsksFirst}: ${asksFirst.join(', ')}',
    ?caution,
  ].join('. ');
}

/// Three selectable option cards — ask every time, semi-autonomous, fully
/// autonomous — plus an optional "use default" card for per-chat overrides.
///
/// Each card keeps the stable key `agent.autonomy.<jsonName>` (or
/// `agent.autonomy.default`) used by tests and automation.
class AgentAutonomySelector extends StatelessWidget {
  /// Creates the selector. A null [value] selects the "use default" card.
  const AgentAutonomySelector({
    super.key,
    required this.value,
    required this.onChanged,
    this.allowDefault = false,
    this.defaultMode = AgentAutonomyMode.semiAutonomous,
    this.runtimeV2 = false,
  });

  /// The chosen mode, or null for "use default" when [allowDefault] is set.
  final AgentAutonomyMode? value;

  /// Called with the tapped mode, or null for the "use default" card.
  final ValueChanged<AgentAutonomyMode?> onChanged;

  /// Whether to offer a leading "use default" card (per-chat overrides).
  final bool allowDefault;

  /// The global default the "use default" card resolves to.
  final AgentAutonomyMode defaultMode;

  /// Whether the current chat uses the new Agent settings entry point.
  final bool runtimeV2;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final options = <AgentAutonomyMode?>[
      if (allowDefault) null,
      ...AgentAutonomyMode.values,
    ];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SegmentMeter(
          filled: switch (value ?? defaultMode) {
            AgentAutonomyMode.askEveryTime => 1,
            AgentAutonomyMode.semiAutonomous => 2,
            AgentAutonomyMode.fullyAutonomous => 3,
          },
          semanticLabel: l10n.agentAutonomyPermissionsTitle,
        ),
        const SizedBox(height: AppSpacing.l),
        for (var i = 0; i < options.length; i++) ...[
          if (i > 0) const SizedBox(height: AppSpacing.s),
          _AutonomyOptionCard(
            key: ValueKey(
              'agent.autonomy.${options[i]?.jsonName ?? 'default'}',
            ),
            icon: options[i] == null
                ? AppIcons.tune
                : agentAutonomyIcon(options[i]!),
            copy: options[i] == null
                ? _AutonomyCopy(
                    title: l10n.agentAutonomyUseDefault(
                      agentAutonomyLabel(l10n, defaultMode),
                    ),
                    summary: runtimeV2
                        ? '${l10n.settings} → ${l10n.agentModeBadge}'
                        : l10n.agentAutonomyAgentDefaultsSummary,
                  )
                : _AutonomyCopy.of(l10n, options[i]!),
            selected: value == options[i],
            onTap: () => onChanged(options[i]),
          ),
        ],
      ],
    );
  }
}

class _AutonomyOptionCard extends StatelessWidget {
  const _AutonomyOptionCard({
    super.key,
    required this.icon,
    required this.copy,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final _AutonomyCopy copy;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final hasLists = copy.doesOnItsOwn.isNotEmpty || copy.asksFirst.isNotEmpty;
    return _OptionCardShell(
      selected: selected,
      onTap: onTap,
      label: copy.semanticLabel(l10n),
      child: ExcludeSemantics(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            _ModeGlyph(icon: icon, selected: selected),
            const SizedBox(width: AppSpacing.m),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Wrap(
                    spacing: AppSpacing.s,
                    runSpacing: AppSpacing.xs,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        copy.title,
                        style: AppTypography.controlLabel.copyWith(
                          color: chroma.textPrimary,
                        ),
                      ),
                      if (copy.recommended)
                        CapabilityTag(
                          label: l10n.agentAutonomyRecommended,
                          variant: CapabilityTagVariant.ok,
                        ),
                    ],
                  ),
                  const SizedBox(height: AppSpacing.xs),
                  Text(
                    copy.summary,
                    style: AppTypography.controlValue.copyWith(
                      color: chroma.textSecondary,
                    ),
                  ),
                  if (hasLists) ...[
                    const SizedBox(height: AppSpacing.m),
                    _PolicyLists(
                      doesOnItsOwn: copy.doesOnItsOwn,
                      asksFirst: copy.asksFirst,
                    ),
                  ],
                  if (copy.caution != null) ...[
                    const SizedBox(height: AppSpacing.m),
                    _CautionLine(text: copy.caution!),
                  ],
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            _SelectionMark(selected: selected),
          ],
        ),
      ),
    );
  }
}

/// The F3 option-card chrome around the longer policy lists.
class _OptionCardShell extends StatefulWidget {
  const _OptionCardShell({
    required this.selected,
    required this.onTap,
    required this.label,
    required this.child,
  });

  final bool selected;
  final VoidCallback onTap;
  final String label;
  final Widget child;

  @override
  State<_OptionCardShell> createState() => _OptionCardShellState();
}

class _OptionCardShellState extends State<_OptionCardShell> {
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      button: true,
      selected: widget.selected,
      label: widget.label,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: widget.onTap,
          onFocusChange: (focused) => setState(() => _focused = focused),
          borderRadius: AppRadius.rM,
          child: AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            constraints: const BoxConstraints(minHeight: 44),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: widget.selected ? c.accentContainer : c.surfaceRaised,
              borderRadius: AppRadius.rM,
              border: Border.all(color: c.borderSubtle),
            ),
            foregroundDecoration: _focused || widget.selected
                ? BoxDecoration(
                    borderRadius: AppRadius.rM,
                    border: Border.all(
                      color: _focused ? c.accentBorder : c.accent,
                      width: _focused ? 2 : 1.5,
                    ),
                  )
                : null,
            child: widget.child,
          ),
        ),
      ),
    );
  }
}

/// Neutral icon tile; takes the accent only while its card is selected.
class _ModeGlyph extends StatelessWidget {
  const _ModeGlyph({required this.icon, required this.selected});

  final IconData icon;
  final bool selected;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return AnimatedContainer(
      duration: AppMotion.accessible(context, AppMotion.fast),
      curve: AppMotion.easeOut,
      width: 36,
      height: 36,
      alignment: Alignment.center,
      decoration: BoxDecoration(
        color: selected ? chroma.accentContainer : chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
        border: Border.all(
          color: selected ? chroma.accentBorder : chroma.borderSubtle,
        ),
      ),
      child: Icon(
        icon,
        size: 18,
        color: selected ? chroma.accentInk : chroma.textSecondary,
      ),
    );
  }
}

/// Radio-style mark so selection never depends on the card tint alone.
class _SelectionMark extends StatelessWidget {
  const _SelectionMark({required this.selected});

  final bool selected;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      child: AnimatedContainer(
        duration: AppMotion.accessible(context, AppMotion.fast),
        curve: AppMotion.easeOut,
        width: 20,
        height: 20,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: selected ? chroma.accent : Colors.transparent,
          border: Border.all(
            color: selected ? chroma.accent : chroma.borderStrong,
            width: 1.5,
          ),
        ),
        child: selected
            ? Icon(AppIcons.check, size: 13, color: chroma.onAccent)
            : null,
      ),
    );
  }
}

/// "Does on its own" and "Asks you first", side by side when there is room.
class _PolicyLists extends StatelessWidget {
  const _PolicyLists({required this.doesOnItsOwn, required this.asksFirst});

  final List<String> doesOnItsOwn;
  final List<String> asksFirst;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final does = _PolicyList(
      icon: AppIcons.checkCircleOutline,
      heading: l10n.agentAutonomyDoesOnItsOwn,
      items: doesOnItsOwn,
    );
    final asks = _PolicyList(
      icon: AppIcons.helpOutline,
      heading: l10n.agentAutonomyAsksFirst,
      items: asksFirst,
    );
    return LayoutBuilder(
      builder: (context, constraints) {
        final sideBySide =
            constraints.maxWidth >= 440 &&
            MediaQuery.textScalerOf(context).scale(1) < 1.3;
        if (sideBySide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: does),
              const SizedBox(width: AppSpacing.l),
              Expanded(child: asks),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            does,
            const SizedBox(height: AppSpacing.m),
            asks,
          ],
        );
      },
    );
  }
}

class _PolicyList extends StatelessWidget {
  const _PolicyList({
    required this.icon,
    required this.heading,
    required this.items,
  });

  final IconData icon;
  final String heading;
  final List<String> items;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final itemStyle = AppTypography.supporting.copyWith(
      color: chroma.textSecondary,
    );
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            Icon(icon, size: 14, color: chroma.textTertiary),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                heading,
                style: AppTypography.compactLabel.copyWith(
                  color: chroma.textTertiary,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ],
        ),
        for (final item in items) ...[
          const SizedBox(height: AppSpacing.xs),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(
                width: 14,
                // One first-line box, so the dot centres on the first line
                // at every text scale.
                height:
                    MediaQuery.textScalerOf(
                      context,
                    ).scale(itemStyle.fontSize!) *
                    itemStyle.height!,
                child: Center(
                  child: Container(
                    width: 4,
                    height: 4,
                    decoration: BoxDecoration(
                      color: chroma.textTertiary,
                      shape: BoxShape.circle,
                    ),
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              Expanded(child: Text(item, style: itemStyle)),
            ],
          ),
        ],
      ],
    );
  }
}

class _CautionLine extends StatelessWidget {
  const _CautionLine({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Padding(
          padding: const EdgeInsets.only(top: 1),
          child: Icon(
            AppIcons.warningAmberOutlined,
            size: 14,
            color: chroma.warning,
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        Expanded(
          child: Text(
            text,
            style: AppTypography.supporting.copyWith(
              color: chroma.textSecondary,
            ),
          ),
        ),
      ],
    );
  }
}
