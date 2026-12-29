// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';

/// A live Hermes connection mark. The solid square carries the status when
/// motion is reduced; only its outer ring moves.
class HermesStatusPulse extends StatefulWidget {
  const HermesStatusPulse({
    super.key,
    required this.pulsing,
    this.connected = true,
    this.attention = false,
  });

  final bool pulsing;
  final bool connected;
  final bool attention;

  @override
  State<HermesStatusPulse> createState() => _HermesStatusPulseState();
}

class _HermesStatusPulseState extends State<HermesStatusPulse>
    with SingleTickerProviderStateMixin {
  late final AnimationController _pulse = AnimationController(
    vsync: this,
    duration: AppMotionFx.hermesPulse,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _sync();
  }

  @override
  void didUpdateWidget(HermesStatusPulse oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.pulsing != widget.pulsing) _sync();
  }

  void _sync() => AppMotion.syncRepeating(
    context,
    _pulse,
    active:
        widget.pulsing &&
        AppMotionFx.ambientLoopsEnabled &&
        TickerMode.valuesOf(context).enabled,
  );

  @override
  void dispose() {
    _pulse.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final color = widget.attention
        ? context.chroma.warning
        : widget.connected
        ? context.chroma.success
        : context.chroma.textTertiary;
    final reduced = AppMotion.reduce(context);
    return ExcludeSemantics(
      child: SizedBox.square(
        dimension: 10,
        child: AnimatedBuilder(
          animation: _pulse,
          builder: (context, _) {
            final progress = (_pulse.value / .7).clamp(0.0, 1.0);
            return Stack(
              alignment: Alignment.center,
              clipBehavior: Clip.none,
              children: [
                if (widget.pulsing && !reduced)
                  IgnorePointer(
                    child: OverflowBox(
                      maxWidth: 30,
                      maxHeight: 30,
                      child: Opacity(
                        opacity: 1 - progress,
                        child: Container(
                          key: const ValueKey('hermes-status-ring'),
                          width: 10 + 20 * progress,
                          height: 10 + 20 * progress,
                          decoration: BoxDecoration(
                            color: context.chroma.successContainer,
                            borderRadius: BorderRadius.circular(
                              AppPixel.radiusPin,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                DecoratedBox(
                  key: const ValueKey('hermes-status-square'),
                  decoration: BoxDecoration(
                    color: color,
                    borderRadius: BorderRadius.circular(AppPixel.radiusPin),
                  ),
                  child: const SizedBox.square(dimension: 10),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}
