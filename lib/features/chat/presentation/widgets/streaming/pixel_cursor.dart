// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../../core/config/app_chroma.dart';
import '../../../../../core/config/motion.dart';
import '../../../../../core/config/open_rail_tokens.dart';

/// The live stream's two-step cursor and its small travelling pixel.
class StreamingCursor extends StatefulWidget {
  const StreamingCursor({super.key, this.color});

  final Color? color;

  @override
  State<StreamingCursor> createState() => _StreamingCursorState();
}

class _StreamingCursorState extends State<StreamingCursor>
    with TickerProviderStateMixin {
  late final AnimationController _blink = AnimationController(
    vsync: this,
    duration: AppMotionFx.cursorBlink,
  );
  late final AnimationController _spark = AnimationController(
    vsync: this,
    duration: AppMotionFx.cursorSpark,
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(context, _blink, active: true);
    AppMotion.syncRepeating(context, _spark, active: true);
  }

  @override
  void dispose() {
    _blink.dispose();
    _spark.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => RepaintBoundary(
    child: AnimatedBuilder(
      animation: Listenable.merge([_blink, _spark]),
      builder: (context, _) {
        final reduced = AppMotion.reduce(context);
        final sparkProgress = AppMotion.easeOut.transform(_spark.value);
        return SizedBox(
          width: 20,
          height: 22,
          child: Stack(
            clipBehavior: Clip.none,
            children: [
              PositionedDirectional(
                start: 2,
                bottom: 0,
                child: Opacity(
                  opacity: reduced || _blink.value < .5
                      ? 1
                      : AppCursor.dimOpacity,
                  child: Container(
                    width: AppCursor.width,
                    height: AppCursor.height,
                    decoration: BoxDecoration(
                      color: widget.color ?? context.chroma.accent,
                      borderRadius: BorderRadius.circular(AppCursor.radius),
                    ),
                  ),
                ),
              ),
              if (!reduced)
                PositionedDirectional(
                  start: 10 + 8 * sparkProgress,
                  bottom: 14 + 10 * sparkProgress,
                  child: Opacity(
                    opacity: 1 - sparkProgress,
                    child: ColoredBox(
                      color: widget.color ?? context.chroma.accent,
                      child: const SizedBox.square(dimension: 3),
                    ),
                  ),
                ),
            ],
          ),
        );
      },
    ),
  );
}
