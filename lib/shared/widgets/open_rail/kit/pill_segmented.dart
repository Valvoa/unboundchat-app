// SPDX-License-Identifier: MIT
import 'dart:ui' show SemanticsRole;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

/// One labeled choice in a [PillSegmented] radio group.
class PillSegment<T> {
  const PillSegment({
    required this.value,
    required this.label,
    this.icon,
    this.key,
  });

  /// Value returned when selected.
  final T value;

  /// Visible and spoken name of this choice.
  final String label;

  /// Optional icon placed before the name.
  final IconData? icon;

  /// Optional key for the tappable choice.
  final Key? key;
}

/// Equal-width, single-select segmented choices.
class PillSegmented<T> extends StatefulWidget {
  const PillSegmented({
    required this.segments,
    required this.value,
    required this.onChanged,
    super.key,
  }) : assert(segments.length > 0);

  /// Available choices, in reading order.
  final List<PillSegment<T>> segments;

  /// Currently selected value.
  final T value;

  /// Called with the value of a tapped segment.
  final ValueChanged<T> onChanged;

  @override
  State<PillSegmented<T>> createState() => _PillSegmentedState<T>();
}

class _PillSegmentedState<T> extends State<PillSegmented<T>> {
  late List<FocusNode> _focusNodes = List.generate(
    widget.segments.length,
    (_) => FocusNode(),
  );

  @override
  void didUpdateWidget(PillSegmented<T> oldWidget) {
    super.didUpdateWidget(oldWidget);
    final newLength = widget.segments.length;
    if (_focusNodes.length < newLength) {
      _focusNodes.addAll(
        List.generate(newLength - _focusNodes.length, (_) => FocusNode()),
      );
    } else if (_focusNodes.length > newLength) {
      final removed = _focusNodes.sublist(newLength);
      _focusNodes = _focusNodes.sublist(0, newLength);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        for (final node in removed) {
          node.dispose();
        }
      });
    }
  }

  @override
  void dispose() {
    for (final node in _focusNodes) {
      node.dispose();
    }
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => CallbackShortcuts(
    bindings: {
      const SingleActivator(LogicalKeyboardKey.arrowRight): () =>
          _move(context, 1),
      const SingleActivator(LogicalKeyboardKey.arrowLeft): () =>
          _move(context, -1),
    },
    child: Semantics(
      role: SemanticsRole.radioGroup,
      container: true,
      explicitChildNodes: true,
      child: Row(
        children: [
          for (var i = 0; i < widget.segments.length; i++) ...[
            if (i > 0) const SizedBox(width: 6),
            Expanded(
              child: _SegmentButton<T>(
                key: widget.segments[i].key,
                segment: widget.segments[i],
                selected: widget.segments[i].value == widget.value,
                focusNode: _focusNodes[i],
                onTap: () => widget.onChanged(widget.segments[i].value),
              ),
            ),
          ],
        ],
      ),
    ),
  );

  void _move(BuildContext context, int visualDelta) {
    final direction = Directionality.of(context) == TextDirection.rtl ? -1 : 1;
    final current = widget.segments.indexWhere(
      (segment) => segment.value == widget.value,
    );
    final next = (current + visualDelta * direction).clamp(
      0,
      widget.segments.length - 1,
    );
    if (next != current) {
      widget.onChanged(widget.segments[next].value);
      _focusNodes[next].requestFocus();
    }
  }
}

class _SegmentButton<T> extends StatefulWidget {
  const _SegmentButton({
    super.key,
    required this.segment,
    required this.selected,
    required this.focusNode,
    required this.onTap,
  });

  final PillSegment<T> segment;
  final bool selected;
  final FocusNode focusNode;
  final VoidCallback onTap;

  @override
  State<_SegmentButton<T>> createState() => _SegmentButtonState<T>();
}

class _SegmentButtonState<T> extends State<_SegmentButton<T>> {
  bool _pressed = false;
  bool _focused = false;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final selected = widget.selected;
    return Semantics(
      inMutuallyExclusiveGroup: true,
      checked: selected,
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
            onHighlightChanged: (pressed) => setState(() => _pressed = pressed),
            borderRadius: AppRadius.rM,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 2),
              child: AnimatedContainer(
                duration: AppMotion.accessible(context, AppMotion.fast),
                constraints: const BoxConstraints(minHeight: 40),
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 8,
                ),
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
                  mainAxisAlignment: MainAxisAlignment.center,
                  children: [
                    if (widget.segment.icon case final icon?) ...[
                      Icon(
                        icon,
                        size: 15,
                        color: selected ? c.accentInk : c.textSecondary,
                      ),
                      const SizedBox(width: 6),
                    ],
                    Flexible(
                      child: Text(
                        widget.segment.label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: AppTypography.compactLabel.copyWith(
                          color: selected ? c.accentInk : c.textSecondary,
                        ),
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
