// SPDX-License-Identifier: MIT
// P117 split: Recording indicators extracted from chat_input.dart.

import 'package:flutter/material.dart';

import '../../../core/config/app_chroma.dart';
import '../../../core/config/motion.dart';

/// Pulsing indicator for transcription in progress
class PulsingTranscriptionIndicator extends StatefulWidget {
  const PulsingTranscriptionIndicator({super.key});

  @override
  State<PulsingTranscriptionIndicator> createState() =>
      _PulsingTranscriptionIndicatorState();
}

class _PulsingTranscriptionIndicatorState
    extends State<PulsingTranscriptionIndicator>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _animation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(duration: AppMotion.ambient, vsync: this);

    _animation = Tween<double>(
      begin: 0.3,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _controller, curve: AppMotion.easeInOut));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _controller,
      active: true,
      reverse: true,
      restingValue: 1,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, child) {
        return SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(
            value: AppMotion.reduce(context) ? 0.72 : null,
            strokeWidth: 2.5,
            valueColor: AlwaysStoppedAnimation<Color>(
              context.chroma.accent.withValues(alpha: _animation.value),
            ),
          ),
        );
      },
    );
  }
}

/// Waveform visualization indicator for recording.
class WaveformIndicator extends StatefulWidget {
  final double amplitude;

  const WaveformIndicator({super.key, required this.amplitude});

  @override
  State<WaveformIndicator> createState() => _WaveformIndicatorState();
}

class _WaveformIndicatorState extends State<WaveformIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: AppMotionFx.voiceTick,
  )..addListener(_advance);
  late final List<double> _samples;
  int _lastTick = 0;

  @override
  void initState() {
    super.initState();
    _samples = List<double>.filled(48, 4, growable: true);
  }

  static double _sample(double amplitude) =>
      (4 + amplitude.clamp(0, 1) * 22).clamp(4, 26).toDouble();

  void _advance() {
    final elapsed = _controller.lastElapsedDuration;
    if (elapsed == null) return;
    final tick = elapsed.inMilliseconds ~/ AppMotionFx.voiceTick.inMilliseconds;
    if (tick <= _lastTick) return;
    setState(() {
      for (
        var next = (_lastTick + 1 > tick - 47 ? _lastTick + 1 : tick - 47);
        next <= tick;
        next++
      ) {
        _samples.removeAt(0);
        _samples.add(_sample(widget.amplitude));
      }
      _lastTick = tick;
    });
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _samples.fillRange(0, _samples.length, _sample(widget.amplitude));
    }
    AppMotion.syncRepeating(
      context,
      _controller,
      active: true,
      restingValue: 0,
    );
  }

  @override
  void didUpdateWidget(WaveformIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.amplitude != oldWidget.amplitude && AppMotion.reduce(context)) {
      setState(() {
        for (var index = 0; index < _samples.length; index++) {
          _samples[index] = _sample(widget.amplitude);
        }
      });
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SizedBox(
      height: 26,
      child: ClipRect(
        child: OverflowBox(
          alignment: AlignmentDirectional.centerEnd,
          minWidth: 240,
          maxWidth: 240,
          minHeight: 26,
          maxHeight: 26,
          child: Row(
            children: List.generate(
              _samples.length,
              (index) => AnimatedContainer(
                duration: AppMotion.accessible(
                  context,
                  AppMotionFx.voiceBarTransition,
                ),
                width: 3,
                height: _samples[index],
                margin: const EdgeInsets.symmetric(horizontal: 1),
                decoration: BoxDecoration(
                  color: context.chroma.accent.withValues(
                    alpha: .35 + .65 * index / 47,
                  ),
                  borderRadius: BorderRadius.circular(1),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Pulsing red dot indicator for recording.
class PulsingRecordIndicator extends StatefulWidget {
  const PulsingRecordIndicator({super.key});

  @override
  State<PulsingRecordIndicator> createState() => _PulsingRecordIndicatorState();
}

class _PulsingRecordIndicatorState extends State<PulsingRecordIndicator>
    with SingleTickerProviderStateMixin {
  late AnimationController _controller;
  late Animation<double> _animation;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      duration: AppMotion.ambientFast,
      vsync: this,
    );

    _animation = Tween<double>(
      begin: 0.4,
      end: 1.0,
    ).animate(CurvedAnimation(parent: _controller, curve: AppMotion.easeInOut));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    AppMotion.syncRepeating(
      context,
      _controller,
      active: true,
      reverse: true,
      restingValue: 1,
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedBuilder(
      animation: _animation,
      builder: (context, child) {
        return Container(
          width: 8,
          height: 8,
          decoration: BoxDecoration(
            borderRadius: BorderRadius.circular(2),
            color: context.chroma.danger.withValues(alpha: _animation.value),
          ),
        );
      },
    );
  }
}
