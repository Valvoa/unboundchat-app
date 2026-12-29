// SPDX-License-Identifier: MIT
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/motion.dart';

/// Three small bars show active speech without relying on sound alone.
class ReadAloudEqualizer extends StatefulWidget {
  const ReadAloudEqualizer({super.key});

  @override
  State<ReadAloudEqualizer> createState() => _ReadAloudEqualizerState();
}

class _ReadAloudEqualizerState extends State<ReadAloudEqualizer>
    with SingleTickerProviderStateMixin {
  late final AnimationController _bars = AnimationController(
    vsync: this,
    duration: AppMotionFx.readAloudBar,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(context, _bars, active: true, restingValue: .5);
  }

  @override
  void dispose() {
    _bars.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => SizedBox(
    width: 14,
    height: 14,
    child: AnimatedBuilder(
      animation: _bars,
      builder: (context, _) => Row(
        crossAxisAlignment: CrossAxisAlignment.center,
        children: [
          for (var i = 0; i < 3; i++) ...[
            if (i > 0) const SizedBox(width: 2),
            Container(
              width: 3,
              height: AppMotion.reduce(context)
                  ? [9.0, 14.0, 7.0][i]
                  : 4.2 +
                        9.8 *
                            (.5 +
                                .5 *
                                    math.sin(
                                      2 *
                                          math.pi *
                                          (_bars.value - [0.0, .375, .6875][i]),
                                    )),
              color: context.chroma.accentInk,
            ),
          ],
        ],
      ),
    ),
  );
}
