// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/motion.dart';
import 'package:unboundchat/core/config/spacing.dart';
import 'package:unboundchat/core/config/typography.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import '../place/ui_place.dart' show PlaceBadge;

/// The place card's compact painted face, padded to a full touch target.
/// Its private button cannot be imported; the three paperwork types share this.
class TravelAction extends StatefulWidget {
  const TravelAction({
    super.key,
    required this.label,
    required this.icon,
    required this.onTap,
    this.enabled = true,
    this.mono = false,
    this.semanticLabel,
  });
  final String label;
  final String? semanticLabel;
  final IconData icon;
  final Future<void> Function() onTap;
  final bool enabled, mono;
  @override
  State<TravelAction> createState() => _TravelActionState();
}

class _TravelActionState extends State<TravelAction> {
  bool _busy = false;
  Future<void> _activate() async {
    if (_busy || !widget.enabled) return;
    setState(() => _busy = true);
    try {
      await widget.onTap();
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      label: widget.semanticLabel,
      child: TextButton(
        onPressed: widget.enabled && !_busy ? _activate : null,
        style: TextButton.styleFrom(
          foregroundColor: c.textPrimary,
          backgroundColor: c.surfaceRaised,
          disabledForegroundColor: c.textDisabled,
          textStyle: AppTypography.pillLabel,
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.m,
            vertical: AppSpacing.s,
          ),
          minimumSize: Size.zero,
          tapTargetSize: MaterialTapTargetSize.padded,
          visualDensity: VisualDensity.standard,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(AppRadius.tile),
          ),
          side: BorderSide(color: c.borderSubtle),
          splashFactory: NoSplash.splashFactory,
          animationDuration: AppMotion.reduce(context)
              ? Duration.zero
              : AppMotion.fast,
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(widget.icon, size: 16),
            const SizedBox(width: AppSpacing.xs),
            Flexible(
              child: Text(
                widget.label,
                style: widget.mono
                    ? AppTypography.mono
                    : AppTypography.pillLabel,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// A source value with a quiet icon; values may wrap without being clipped.
class TravelDetail extends StatelessWidget {
  const TravelDetail({
    super.key,
    required this.icon,
    required this.text,
    this.action,
  });
  final IconData icon;
  final String text;
  final Widget? action;
  @override
  Widget build(BuildContext context) => Padding(
    padding: const EdgeInsetsDirectional.only(top: AppSpacing.s),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            ExcludeSemantics(
              child: Icon(icon, size: 16, color: context.chroma.textSecondary),
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Text(
                text,
                style: AppTypography.settingsTitle.copyWith(
                  color: context.chroma.textSecondary,
                ),
              ),
            ),
          ],
        ),
        if (action != null)
          Padding(
            padding: const EdgeInsetsDirectional.only(top: AppSpacing.xs),
            child: action!,
          ),
      ],
    ),
  );
}

/// The same neutral pill as the place block, with explicit semantic status ink.
Widget travelStatus(BuildContext context, String status) {
  final l = AppLocalizations.of(context)!;
  final c = context.chroma;
  final label = switch (status) {
    'confirmed' => l.paperworkConfirmed,
    'pending' => l.paperworkPending,
    'cancelled' => l.paperworkCancelled,
    'scheduled' => l.paperworkScheduled,
    'boarding' => l.paperworkBoarding,
    'departed' => l.paperworkDeparted,
    'delayed' => l.paperworkDelayed,
    'landed' => l.paperworkLanded,
    'diverted' => l.paperworkDiverted,
    _ => '',
  };
  return PlaceBadge(
    label: label,
    color: switch (status) {
      'confirmed' || 'landed' => c.success,
      'pending' || 'delayed' || 'diverted' => c.warning,
      'cancelled' => c.danger,
      _ => c.textSecondary,
    },
  );
}

Widget travelFact(BuildContext context, String label, String value) =>
    PlaceBadge(label: '$label · $value');

/// A bounded identity tile, matching the shipped travel and callout vocabulary.
class TravelTile extends StatelessWidget {
  const TravelTile({super.key, this.icon, this.initials});
  final IconData? icon;
  final String? initials;
  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      constraints: const BoxConstraints(minWidth: 44, minHeight: 44),
      padding: const EdgeInsets.all(AppSpacing.s),
      decoration: BoxDecoration(
        color: context.chroma.surfaceRaised,
        borderRadius: AppRadius.rS,
      ),
      child: icon != null
          ? Icon(icon, size: 22, color: context.chroma.textSecondary)
          : Text(
              initials!,
              style: AppTypography.controlLabel.copyWith(
                color: context.chroma.textSecondary,
              ),
            ),
    ),
  );
}
