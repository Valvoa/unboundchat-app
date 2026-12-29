// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// Card-shaped single choice with a visible radio mark.
class RadioCard<T> extends StatefulWidget {
  const RadioCard({
    required this.value,
    required this.groupValue,
    required this.title,
    this.subtitle,
    required this.onChanged,
    super.key,
  });

  final T value;
  final T groupValue;
  final String title;
  final String? subtitle;
  final ValueChanged<T> onChanged;

  @override
  State<RadioCard<T>> createState() => _RadioCardState<T>();
}

class _RadioCardState<T> extends State<RadioCard<T>> {
  bool focused = false;
  bool hovered = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final selected = widget.value == widget.groupValue;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      child: Material(
        color: Colors.transparent,
        child: InkWell(
          onTap: () => widget.onChanged(widget.value),
          onFocusChange: (value) => setState(() => focused = value),
          onHover: (value) => setState(() => hovered = value),
          borderRadius: AppRadius.rM,
          child: AnimatedContainer(
            duration: AppMotion.accessible(context, AppMotion.fast),
            constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
            decoration: BoxDecoration(
              color: selected ? c.accentContainer : c.surface,
              borderRadius: BorderRadius.circular(AppRadius.button),
              border: Border.all(
                color: selected ? c.accentBorder : c.borderSubtle,
              ),
            ),
            foregroundDecoration: focused || hovered
                ? BoxDecoration(
                    borderRadius: BorderRadius.circular(AppRadius.button),
                    border: Border.all(
                      color: c.accentBorder,
                      width: focused ? 2 : 1,
                    ),
                  )
                : null,
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        widget.title,
                        style: AppTypography.rowTitle.copyWith(
                          color: c.textPrimary,
                        ),
                      ),
                      if (widget.subtitle case final text?)
                        Text(
                          text,
                          style: AppTypography.supporting.copyWith(
                            color: c.textTertiary,
                          ),
                        ),
                    ],
                  ),
                ),
                const SizedBox(width: 12),
                DecoratedBox(
                  decoration: BoxDecoration(
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: selected ? c.accent : c.borderStrong,
                      width: selected ? 5 : 1.5,
                    ),
                  ),
                  child: const SizedBox.square(dimension: 18),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
