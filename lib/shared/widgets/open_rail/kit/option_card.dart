// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Selectable choice card with an icon tile and optional tags.
class OptionCard extends StatefulWidget {
  const OptionCard({
    required this.icon,
    required this.title,
    this.description,
    this.tags = const [],
    this.selected = false,
    this.onTap,
    this.trailing,
    this.busy = false,
    this.semanticValue,
    super.key,
  });

  final IconData icon;
  final String title;
  final String? description;
  final List<Widget> tags;
  final bool selected;
  final VoidCallback? onTap;
  final Widget? trailing;
  final bool busy;
  final String? semanticValue;

  @override
  State<OptionCard> createState() => _OptionCardState();
}

class _OptionCardState extends State<OptionCard> {
  bool focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Semantics(
      button: widget.trailing != null || widget.onTap != null,
      enabled: widget.onTap != null,
      selected: widget.trailing == null ? widget.selected : null,
      label: widget.trailing == null
          ? null
          : '${widget.title}. ${widget.description ?? ''}',
      value: widget.semanticValue,
      excludeSemantics: widget.trailing != null,
      onTap: widget.trailing == null ? null : widget.onTap,
      child: Opacity(
        opacity: widget.trailing != null && widget.onTap == null && !widget.busy
            ? .55
            : 1,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            onTap: widget.onTap,
            onFocusChange: (value) => setState(() => focused = value),
            borderRadius: AppRadius.rM,
            child: AnimatedContainer(
              duration: AppMotion.accessible(context, AppMotion.fast),
              constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: widget.selected ? c.accentContainer : c.surfaceRaised,
                borderRadius: AppRadius.rM,
                border: Border.all(color: c.borderSubtle),
              ),
              foregroundDecoration: focused || widget.selected || widget.busy
                  ? BoxDecoration(
                      borderRadius: AppRadius.rM,
                      border: Border.all(
                        color: focused || widget.busy
                            ? c.accentBorder
                            : c.accent,
                        width: focused ? 2 : 1.5,
                      ),
                    )
                  : null,
              child: Row(
                crossAxisAlignment: widget.trailing == null
                    ? CrossAxisAlignment.start
                    : CrossAxisAlignment.center,
                children: [
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: c.surface,
                      borderRadius: BorderRadius.circular(AppRadius.tile),
                    ),
                    child: SizedBox.square(
                      dimension: 36,
                      child: Icon(widget.icon, color: c.accentInk, size: 20),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              widget.title,
                              style: AppTypography.rowTitle.copyWith(
                                color: c.textPrimary,
                              ),
                            ),
                            ...widget.tags,
                          ],
                        ),
                        if (widget.description case final text?) ...[
                          const SizedBox(height: 3),
                          Text(
                            text,
                            style: AppTypography.optionDescription.copyWith(
                              color: c.textTertiary,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (widget.trailing case final trailing?) ...[
                    const SizedBox(width: AppSpacing.s),
                    trailing,
                  ],
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}
