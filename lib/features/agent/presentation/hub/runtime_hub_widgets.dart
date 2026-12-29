// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:intl/intl.dart';

import '../../../../core/async/bounded.dart';
import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/interaction_budgets.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../services/logging/log_events.dart';
import '../../../../services/logging/log_fields.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/capability_tag.dart';
import '../../../../shared/widgets/open_rail/kit/note.dart';
import '../../../settings/presentation/widgets/dialog_primitives.dart';

/// Colour family of a [RuntimeHubTag] (Open Rail capability tag).
enum RuntimeHubTagTone {
  /// Raised surface, secondary ink.
  neutral,

  /// Accent container, accent ink.
  accent,

  /// Success container and ink.
  ok,

  /// Warning container and ink.
  warn,

  /// Danger container and ink.
  bad,
}

/// Small mono tag, e.g. `learned`, `stale`, `default`: the shared Open Rail
/// [CapabilityTag] in the hub's tone vocabulary.
class RuntimeHubTag extends StatelessWidget {
  /// Creates a tag.
  const RuntimeHubTag({
    super.key,
    required this.label,
    this.tone = RuntimeHubTagTone.neutral,
  });

  /// The text.
  final String label;

  /// The colour family.
  final RuntimeHubTagTone tone;

  @override
  Widget build(BuildContext context) => CapabilityTag(
    label: label,
    variant: switch (tone) {
      RuntimeHubTagTone.neutral => CapabilityTagVariant.neutral,
      RuntimeHubTagTone.accent => CapabilityTagVariant.accent,
      RuntimeHubTagTone.ok => CapabilityTagVariant.ok,
      RuntimeHubTagTone.warn => CapabilityTagVariant.pro,
      RuntimeHubTagTone.bad => CapabilityTagVariant.bad,
    },
  );
}

/// A 44-pixel icon button with a tooltip and a spoken label.
class RuntimeHubIconButton extends StatelessWidget {
  /// Creates the button.
  const RuntimeHubIconButton({
    super.key,
    required this.icon,
    required this.label,
    required this.onPressed,
    this.color,
  });

  /// The glyph.
  final IconData icon;

  /// Tooltip and screen-reader label.
  final String label;

  /// Tap handler; null disables the button.
  final VoidCallback? onPressed;

  /// Icon colour; defaults to secondary ink.
  final Color? color;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: Interactive(
        style: InteractiveStyle.iconGhost,
        size: const Size.square(AppLayout.hitTarget),
        enabled: onPressed != null,
        onTap: onPressed,
        semanticLabel: label,
        child: SizedBox.square(
          dimension: AppLayout.hitTarget,
          child: Center(
            child: Icon(
              icon,
              size: 18,
              color: color ?? context.chroma.textSecondary,
            ),
          ),
        ),
      ),
    );
  }
}

/// Section title row: a mono uppercase label, an optional count and an
/// optional trailing action.
class RuntimeHubSectionHeader extends StatelessWidget {
  /// Creates the header.
  const RuntimeHubSectionHeader({
    super.key,
    required this.label,
    this.trailing,
    this.padding = const EdgeInsetsDirectional.fromSTEB(
      AppSpacing.l,
      18,
      AppSpacing.s,
      AppSpacing.xs,
    ),
  });

  /// The section name.
  final String label;

  /// An action at the end (a pill or icon button).
  final Widget? trailing;

  /// Outer padding.
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: padding,
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              header: true,
              child: Text(
                label.toUpperCase(),
                style: AppTypography.sectionHeader.copyWith(
                  color: context.chroma.textTertiary,
                ),
              ),
            ),
          ),
          ?trailing,
        ],
      ),
    );
  }
}

/// A short explanatory paragraph under a section header.
class RuntimeHubNote extends StatelessWidget {
  /// Creates the note.
  const RuntimeHubNote(this.text, {super.key, this.padding});

  /// The text.
  final String text;

  /// Outer padding; defaults to the section inset.
  final EdgeInsetsGeometry? padding;

  @override
  Widget build(BuildContext context) => OpenRailNote(
    text,
    padding:
        padding ??
        const EdgeInsetsDirectional.fromSTEB(
          AppSpacing.l,
          0,
          AppSpacing.l,
          AppSpacing.s,
        ),
  );
}

/// A raised card with a hairline border.
class RuntimeHubCard extends StatelessWidget {
  /// Creates the card.
  const RuntimeHubCard({
    super.key,
    required this.child,
    this.padding = const EdgeInsets.all(AppSpacing.m),
    this.margin = const EdgeInsetsDirectional.symmetric(
      horizontal: AppSpacing.m,
    ),
    this.color,
    this.borderColor,
  });

  /// The content.
  final Widget child;

  /// Inner padding.
  final EdgeInsetsGeometry padding;

  /// Outer margin.
  final EdgeInsetsGeometry margin;

  /// Fill; defaults to `surfaceRaised`.
  final Color? color;

  /// Border; defaults to `borderSubtle`.
  final Color? borderColor;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Padding(
      padding: margin,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: color ?? c.surfaceRaised,
          borderRadius: AppRadius.rM,
          border: Border.all(color: borderColor ?? c.borderSubtle),
        ),
        child: Padding(padding: padding, child: child),
      ),
    );
  }
}

/// How full a bounded memory store is.
enum RuntimeHubBudgetLevel {
  /// Plenty of room.
  normal,

  /// 80 % or more.
  high,

  /// 95 % or more: new entries will not fit.
  full,
}

/// Level of [used] out of [limit].
RuntimeHubBudgetLevel runtimeHubBudgetLevel(int used, int limit) {
  if (limit <= 0) return RuntimeHubBudgetLevel.full;
  final ratio = used / limit;
  if (ratio >= 0.95) return RuntimeHubBudgetLevel.full;
  if (ratio >= 0.8) return RuntimeHubBudgetLevel.high;
  return RuntimeHubBudgetLevel.normal;
}

/// A store's character budget as a row of square cells (Open Rail "pixel as
/// unit" progress), with the numbers above it.
class RuntimeHubBudgetBar extends StatelessWidget {
  /// Creates the bar.
  const RuntimeHubBudgetBar({
    super.key,
    required this.used,
    required this.limit,
    required this.caption,
    required this.semanticLabel,
    this.cells = 32,
  });

  /// Characters in use.
  final int used;

  /// The store limit.
  final int limit;

  /// Visible numbers, e.g. "1,204 / 2,200 characters".
  final String caption;

  /// Screen-reader name of the bar.
  final String semanticLabel;

  /// Number of cells.
  final int cells;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final ratio = limit <= 0 ? 1.0 : (used / limit).clamp(0.0, 1.0);
    final level = runtimeHubBudgetLevel(used, limit);
    final fill = switch (level) {
      RuntimeHubBudgetLevel.normal => c.accent,
      RuntimeHubBudgetLevel.high => c.warning,
      RuntimeHubBudgetLevel.full => c.danger,
    };
    final ink = switch (level) {
      RuntimeHubBudgetLevel.normal => c.textTertiary,
      RuntimeHubBudgetLevel.high => c.warning,
      RuntimeHubBudgetLevel.full => c.danger,
    };
    final lit = used == 0 ? 0 : (ratio * cells).ceil().clamp(1, cells);
    final percent = '${(ratio * 100).round()}%';
    return Semantics(
      label: semanticLabel,
      value: '$caption, $percent',
      container: true,
      child: ExcludeSemantics(
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(
                  child: Text(
                    caption,
                    style: AppTypography.metaMono.copyWith(color: ink),
                  ),
                ),
                Text(
                  percent,
                  style: AppTypography.metaMono.copyWith(color: ink),
                ),
              ],
            ),
            const SizedBox(height: 6),
            LayoutBuilder(
              builder: (context, constraints) {
                const gap = 3.0;
                final cell =
                    ((constraints.maxWidth - gap * (cells - 1)) / cells).clamp(
                      2.0,
                      10.0,
                    );
                return Row(
                  children: [
                    for (var i = 0; i < cells; i++) ...[
                      if (i > 0) const SizedBox(width: gap),
                      Expanded(
                        child: AnimatedContainer(
                          duration: AppMotion.accessible(
                            context,
                            AppMotion.fast,
                          ),
                          curve: AppMotion.easeOut,
                          height: cell,
                          decoration: BoxDecoration(
                            color: i < lit ? fill : c.surfaceInteractive,
                            borderRadius: BorderRadius.circular(
                              AppPixel.radiusMedium,
                            ),
                          ),
                        ),
                      ),
                    ],
                  ],
                );
              },
            ),
          ],
        ),
      ),
    );
  }
}

/// Locale-aware thousands separators.
String runtimeHubNumber(BuildContext context, int value) =>
    NumberFormat.decimalPattern(
      Localizations.localeOf(context).toLanguageTag(),
    ).format(value);

/// A short local date, e.g. "12 Sep 2026".
String runtimeHubDate(BuildContext context, DateTime value) => DateFormat.yMMMd(
  Localizations.localeOf(context).toLanguageTag(),
).format(value.toLocal());

/// Characters a store would use with [entries] (Hermes counts code points of
/// the entries joined by the `§` delimiter).
int runtimeHubStoreChars(List<String> entries, {required String delimiter}) =>
    entries.join(delimiter).runes.length;

/// One entry of [showRuntimeHubMenu].
class RuntimeHubMenuItem<T> {
  /// Creates an entry.
  const RuntimeHubMenuItem({
    required this.value,
    required this.icon,
    required this.label,
    this.danger = false,
  });

  /// Returned when chosen.
  final T value;

  /// Leading glyph.
  final IconData icon;

  /// Visible text.
  final String label;

  /// Draw in the danger colour.
  final bool danger;
}

/// Opens the shared app menu anchored to the widget of [anchor].
Future<T?> showRuntimeHubMenu<T>(
  BuildContext anchor,
  List<RuntimeHubMenuItem<T>> items,
) {
  final box = anchor.findRenderObject()! as RenderBox;
  final overlay = Overlay.of(anchor).context.findRenderObject()! as RenderBox;
  final position = RelativeRect.fromRect(
    Rect.fromPoints(
      box.localToGlobal(Offset(0, box.size.height), ancestor: overlay),
      box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: overlay),
    ),
    Offset.zero & overlay.size,
  );
  final c = anchor.chroma;
  return showAppMenu<T>(
    context: anchor,
    position: position,
    items: [
      for (final item in items)
        PopupMenuItem<T>(
          value: item.value,
          child: Row(
            children: [
              Icon(
                item.icon,
                size: 18,
                color: item.danger ? c.danger : c.textSecondary,
              ),
              const SizedBox(width: AppSpacing.m),
              Flexible(
                child: Text(
                  item.label,
                  style: AppTypography.controlValue.copyWith(
                    color: item.danger ? c.danger : c.textPrimary,
                  ),
                ),
              ),
            ],
          ),
        ),
    ],
  );
}

/// Runs a toast's Undo in the background; a failure is logged under
/// [LogEvents.agentRuntimeHubUndoFailed] with the [action] token.
void runtimeHubUndo(String action, Future<void> Function() run) =>
    runDetachedAction(
      event: LogEvents.agentRuntimeHubUndoFailed,
      within: InteractionBudgets.storage,
      fields: {'action': LogValue.token(action)},
      action: run,
    );

/// A compact dialog-style button (primary gradient or ghost) that sizes to
/// its label instead of filling its row.
class RuntimeHubButton extends StatelessWidget {
  /// Creates the button.
  const RuntimeHubButton({
    super.key,
    required this.label,
    required this.onPressed,
    this.icon,
    this.ghost = false,
  });

  /// Visible and spoken text.
  final String label;

  /// Tap handler; null disables the button.
  final VoidCallback? onPressed;

  /// Optional leading glyph.
  final IconData? icon;

  /// Transparent secondary style instead of the accent fill.
  final bool ghost;

  @override
  Widget build(BuildContext context) => IntrinsicWidth(
    child: AppDialogButton(
      label: label,
      icon: icon,
      onPressed: onPressed,
      variant: ghost
          ? AppDialogButtonVariant.ghost
          : AppDialogButtonVariant.primary,
    ),
  );
}

/// An inline text action with a 44-pixel target, in accent ink.
class RuntimeHubLink extends StatelessWidget {
  /// Creates the link.
  const RuntimeHubLink({super.key, required this.label, required this.onTap});

  /// Visible and spoken text.
  final String label;

  /// Tap handler.
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) => Interactive(
    style: InteractiveStyle.action,
    onTap: onTap,
    semanticLabel: label,
    padding: EdgeInsets.zero,
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
      child: Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1,
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Text(
                label,
                style: AppTypography.note.copyWith(
                  fontWeight: FontWeight.w600,
                  color: context.chroma.accentInk,
                ),
              ),
            ),
            const SizedBox(width: AppSpacing.xs),
            Icon(
              AppIcons.arrowForward,
              size: 13,
              color: context.chroma.accentInk,
            ),
          ],
        ),
      ),
    ),
  );
}
