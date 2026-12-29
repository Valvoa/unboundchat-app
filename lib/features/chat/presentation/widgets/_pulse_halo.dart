// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/motion.dart';

/// Reusable accent-container pulse halo. Used by the thinking pill and
/// tool-call running step (larger circle). 1.6s loop, opacity 1.0 → 0.35.
class PulseHalo extends StatefulWidget {
  final bool active;
  final Color color;
  final double size;

  const PulseHalo({
    super.key,
    required this.active,
    required this.color,
    this.size = 6,
  });

  @override
  State<PulseHalo> createState() => _PulseHaloState();
}

class _PulseHaloState extends State<PulseHalo>
    with SingleTickerProviderStateMixin {
  late final AnimationController _c;

  @override
  void initState() {
    super.initState();
    _c = AnimationController(vsync: this, duration: AppMotion.ambientSlow);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant PulseHalo old) {
    super.didUpdateWidget(old);
    if (widget.active != old.active) _syncMotion();
  }

  void _syncMotion() {
    AppMotion.syncRepeating(
      context,
      _c,
      active: widget.active,
      reverse: true,
      restingValue: 0,
    );
  }

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final dotSize = widget.size;
    final haloSize = dotSize + 8;
    if (!widget.active) {
      return SizedBox(
        width: haloSize,
        height: haloSize,
        child: Center(
          child: Container(
            width: dotSize,
            height: dotSize,
            decoration: BoxDecoration(
              color: widget.color,
              shape: BoxShape.circle,
            ),
          ),
        ),
      );
    }
    return RepaintBoundary(
      child: SizedBox(
        width: haloSize,
        height: haloSize,
        child: AnimatedBuilder(
          animation: _c,
          builder: (context, _) {
            // _c.value ranges 0 → 1 → 0 with reverse: true
            final opacity = 1.0 - (_c.value * 0.65);
            return Stack(
              alignment: Alignment.center,
              children: [
                Container(
                  width: haloSize,
                  height: haloSize,
                  decoration: BoxDecoration(
                    color: widget.color.withValues(alpha: 0.22 * opacity),
                    shape: BoxShape.circle,
                  ),
                ),
                Container(
                  width: dotSize,
                  height: dotSize,
                  decoration: BoxDecoration(
                    color: widget.color.withValues(alpha: opacity),
                    shape: BoxShape.circle,
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
