// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// One tab of [RuntimeHubTabBar].
class RuntimeHubTabItem<T> {
  /// Creates a tab.
  const RuntimeHubTabItem({
    required this.value,
    required this.label,
    required this.icon,
  });

  /// Value reported when chosen.
  final T value;

  /// Visible and spoken name.
  final String label;

  /// Glyph shown before the name when there is room.
  final IconData icon;
}

/// The hub's segmented tabs: the Open Rail segmented control, except that a
/// long translation or a large text size drops the icons and wraps the label
/// onto a second line instead of cutting it off.
class RuntimeHubTabBar<T> extends StatefulWidget {
  /// Creates the tab bar.
  const RuntimeHubTabBar({
    super.key,
    required this.items,
    required this.value,
    required this.onChanged,
  });

  /// The tabs, in reading order.
  final List<RuntimeHubTabItem<T>> items;

  /// The selected tab.
  final T value;

  /// Called with the tab the user chose.
  final ValueChanged<T> onChanged;

  @override
  State<RuntimeHubTabBar<T>> createState() => _RuntimeHubTabBarState<T>();
}

class _RuntimeHubTabBarState<T> extends State<RuntimeHubTabBar<T>> {
  late final List<FocusNode> _nodes = [
    for (final _ in widget.items) FocusNode(),
  ];

  @override
  void dispose() {
    for (final node in _nodes) {
      node.dispose();
    }
    super.dispose();
  }

  void _move(int delta) {
    final direction = Directionality.of(context) == TextDirection.rtl ? -1 : 1;
    final current = widget.items.indexWhere(
      (item) => item.value == widget.value,
    );
    final next = (current + delta * direction).clamp(
      0,
      widget.items.length - 1,
    );
    if (next == current) return;
    widget.onChanged(widget.items[next].value);
    _nodes[next].requestFocus();
  }

  @override
  Widget build(BuildContext context) {
    const gap = 6.0;
    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.arrowRight): () => _move(1),
        const SingleActivator(LogicalKeyboardKey.arrowLeft): () => _move(-1),
      },
      child: Semantics(
        role: SemanticsRole.radioGroup,
        container: true,
        explicitChildNodes: true,
        child: LayoutBuilder(
          builder: (context, constraints) {
            final count = widget.items.length;
            final width = (constraints.maxWidth - gap * (count - 1)) / count;
            final scaler = MediaQuery.textScalerOf(context);
            const style = AppTypography.compactLabel;
            // Icons stay only if every label still fits on one line beside
            // its icon; otherwise the text gets the whole width and may wrap.
            final painter = TextPainter(
              textDirection: Directionality.of(context),
              textScaler: scaler,
              maxLines: 1,
            );
            var fits = true;
            var widest = 0.0;
            for (final item in widget.items) {
              painter.text = TextSpan(text: item.label, style: style);
              painter.layout();
              if (painter.width > widest) widest = painter.width;
              if (painter.width + 15 + 6 + 24 > width) fits = false;
            }
            painter.dispose();
            // A word that cannot fit even alone would break mid-word; scroll
            // full-word tabs sideways instead.
            if (widest + 24 > width) {
              return SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(
                  children: [
                    for (var i = 0; i < count; i++) ...[
                      if (i > 0) const SizedBox(width: gap),
                      ConstrainedBox(
                        constraints: BoxConstraints(minWidth: width),
                        child: _TabButton<T>(
                          item: widget.items[i],
                          showIcon: false,
                          selected: widget.items[i].value == widget.value,
                          focusNode: _nodes[i],
                          onTap: () => widget.onChanged(widget.items[i].value),
                        ),
                      ),
                    ],
                  ],
                ),
              );
            }
            return IntrinsicHeight(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var i = 0; i < count; i++) ...[
                    if (i > 0) const SizedBox(width: gap),
                    Expanded(
                      child: _TabButton<T>(
                        item: widget.items[i],
                        showIcon: fits,
                        selected: widget.items[i].value == widget.value,
                        focusNode: _nodes[i],
                        onTap: () => widget.onChanged(widget.items[i].value),
                      ),
                    ),
                  ],
                ],
              ),
            );
          },
        ),
      ),
    );
  }
}

class _TabButton<T> extends StatefulWidget {
  const _TabButton({
    required this.item,
    required this.showIcon,
    required this.selected,
    required this.focusNode,
    required this.onTap,
  });

  final RuntimeHubTabItem<T> item;
  final bool showIcon;
  final bool selected;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  State<_TabButton<T>> createState() => _TabButtonState<T>();
}

class _TabButtonState<T> extends State<_TabButton<T>> {
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final selected = widget.selected;
    final ink = selected ? c.accentInk : c.textSecondary;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
      button: true,
      label: widget.item.label,
      excludeSemantics: true,
      onTap: widget.onTap,
      child: AnimatedScale(
        scale: _pressed ? AppPressScale.segmented : 1,
        duration: AppMotion.accessible(context, AppMotion.med),
        curve: AppMotion.easeOut,
        child: Material(
          color: Colors.transparent,
          child: InkWell(
            focusNode: widget.focusNode,
            onTap: widget.onTap,
            onFocusChange: (value) => setState(() => _focused = value),
            onHighlightChanged: (value) => setState(() => _pressed = value),
            borderRadius: AppRadius.rM,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: AnimatedContainer(
                duration: AppMotion.accessible(context, AppMotion.fast),
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.m,
                  vertical: AppSpacing.s,
                ),
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: selected ? c.accentContainer : c.surface,
                  borderRadius: AppRadius.rM,
                  border: Border.all(
                    color: selected ? c.accentBorder : c.borderSubtle,
                  ),
                ),
                foregroundDecoration: _focused
                    ? BoxDecoration(
                        borderRadius: AppRadius.rM,
                        border: Border.all(color: c.accentBorder, width: 2),
                      )
                    : null,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (widget.showIcon) ...[
                      Icon(widget.item.icon, size: 15, color: ink),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        widget.item.label,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: AppTypography.compactLabel.copyWith(color: ink),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
