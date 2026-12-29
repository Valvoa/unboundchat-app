// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/spacing.dart';

/// Large pairing code; letters enter one at a time when motion is allowed.
class BigCode extends StatefulWidget {
  const BigCode({required this.code, super.key});

  final String code;

  @override
  State<BigCode> createState() => _BigCodeState();
}

class _BigCodeState extends State<BigCode> with SingleTickerProviderStateMixin {
  late final AnimationController _arrival = AnimationController(
    vsync: this,
    duration: _duration,
  )..forward();

  Duration get _duration =>
      AppMotionFx.deviceCodeEntrance +
      AppMotionFx.deviceCodeStagger * widget.code.length;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _arrival.stop();
      _arrival.value = 1;
    }
  }

  @override
  void didUpdateWidget(BigCode oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.code != widget.code) {
      _arrival.duration = _duration;
      if (AppMotion.reduce(context)) {
        _arrival.value = 1;
      } else {
        _arrival.forward(from: 0);
      }
    }
  }

  @override
  void dispose() {
    _arrival.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => Semantics(
    label: widget.code.split('').join(' '),
    child: ExcludeSemantics(
      child: Directionality(
        textDirection: TextDirection.ltr,
        child: Center(
          heightFactor: 1,
          child: Container(
            width: double.infinity,
            padding: const EdgeInsets.all(18),
            decoration: BoxDecoration(
              color: context.chroma.surfaceRaised,
              borderRadius: AppRadius.rM,
            ),
            child: AnimatedBuilder(
              animation: _arrival,
              builder: (context, _) => FittedBox(
                fit: BoxFit.scaleDown,
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < widget.code.length; i++)
                      Builder(
                        builder: (context) {
                          final elapsed =
                              _arrival.value * _duration.inMilliseconds;
                          final phase =
                              ((elapsed -
                                          i *
                                              AppMotionFx
                                                  .deviceCodeStagger
                                                  .inMilliseconds) /
                                      AppMotionFx
                                          .deviceCodeEntrance
                                          .inMilliseconds)
                                  .clamp(0.0, 1.0);
                          final eased = AppMotion.easeSpring.transform(phase);
                          return Opacity(
                            opacity: phase,
                            child: Transform.translate(
                              offset: Offset(
                                0,
                                AppMotion.reduce(context) ? 0 : 6 * (1 - eased),
                              ),
                              child: Text(
                                widget.code[i],
                                style: AppTypography.bigCode.copyWith(
                                  color: context.chroma.textPrimary,
                                ),
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
}
