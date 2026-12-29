// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import 'hermes_sender_mark.dart';

/// Fraction of one loop by which each dot trails the dot before it.
///
/// A fraction rather than a duration so the calmer `working` cadence stretches
/// the wave instead of compressing it: at [AppMotion.ambient] this is 160 ms,
/// at [AppMotion.ambientSlow] it is 256 ms. No motion token expresses "phase
/// offset inside an ambient loop" — [AppMotion.stagger] is the 24 ms delay
/// between items in a bounded list reveal, which is a different idea.
const double _dotStaggerFraction = 0.16;

/// Fraction of one loop a single dot spends rising and falling. The remainder
/// is rest, which is what makes the three dots read as a travelling wave
/// rather than three independent blinkers.
const double _dotPulseFraction = 0.6;

const double _dotSize = 8;
const double _dotRestScale = 0.72;
const double _dotRestOpacity = 0.35;

/// Minimum comfortable touch target for the Stop control.
const double _stopTarget = 44;

/// Stop glyph size. No spacing token lands between 16 (too faint beside the
/// bubble) and 24 (which would shout louder than the status itself).
const double _stopIconSize = 18;

/// Distance the notice travels while it fades in.
const double _entranceSlide = 4;

/// The live "Hermes is typing… / is working…" notice above the composer.
///
/// Presentation only: the caller maps transient-status and stop-state to
/// [label] and [detail] so this widget never reaches for a provider and can
/// be pumped straight from a test.
class HermesTypingIndicator extends StatefulWidget {
  const HermesTypingIndicator({
    required this.label,
    required this.onStop,
    required this.stopPending,
    this.detail,
    this.working = false,
    super.key,
  });

  /// The announced status line, already localized.
  final String label;

  /// Optional stop-state suffix appended after a middot.
  final String? detail;

  /// Whether Hermes is working rather than typing. Same visual language, one
  /// notch calmer: long work should not feel more urgent than a reply.
  final bool working;

  /// `null` disables Stop — the turn is already stopping, or this surface no
  /// longer owns the route.
  final VoidCallback? onStop;

  final bool stopPending;

  @override
  State<HermesTypingIndicator> createState() => _HermesTypingIndicatorState();
}

class _HermesTypingIndicatorState extends State<HermesTypingIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _loop;

  @override
  void initState() {
    super.initState();
    _loop = AnimationController(vsync: this, duration: _loopDuration);
  }

  Duration get _loopDuration =>
      widget.working ? AppMotion.ambientSlow : AppMotion.ambient;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _syncMotion();
  }

  @override
  void didUpdateWidget(covariant HermesTypingIndicator oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.working != oldWidget.working) {
      _loop.duration = _loopDuration;
      _syncMotion();
    }
  }

  void _syncMotion() {
    // The notice is built only while a status is live, so "mounted" and
    // "visible" are the same thing here and the loop can simply follow the
    // widget's lifetime. `restingValue: 0` is the phase the reduced-motion
    // path draws as three steady, fully opaque dots.
    AppMotion.syncRepeating(context, _loop, active: true);
  }

  @override
  void dispose() {
    _loop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final l10n = AppLocalizations.of(context)!;
    final reduced = AppMotion.reduce(context);
    final text = widget.detail == null
        ? widget.label
        : '${widget.label} · ${widget.detail}';

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
      child: TweenAnimationBuilder<double>(
        tween: Tween<double>(begin: 0, end: 1),
        duration: AppMotion.accessible(context, AppMotion.med),
        curve: AppMotion.easeOut,
        builder: (context, entrance, child) => Opacity(
          opacity: entrance,
          child: Transform.translate(
            offset: Offset(0, (1 - entrance) * _entranceSlide),
            child: child,
          ),
        ),
        child: Row(
          children: [
            // The avatar and the dots repeat what the label already says, so
            // they stay out of the accessibility tree entirely.
            ExcludeSemantics(
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  const HermesSenderMark(),
                  const SizedBox(width: AppSpacing.s),
                  _HermesDotsBubble(
                    loop: _loop,
                    reduced: reduced,
                    chroma: chroma,
                  ),
                ],
              ),
            ),
            const SizedBox(width: AppSpacing.s),
            Expanded(
              child: Semantics(
                liveRegion: true,
                container: true,
                // Deliberately NOT an AnimatedSwitcher: a cross-fade keeps the
                // superseded status in the tree for a frame after the status
                // changed, and the Hermes scope tests — correctly — treat a
                // stale status still being on screen as a fencing bug.
                child: Text(
                  text,
                  // One line at the default scale; a large scale is allowed a
                  // second line before the ellipsis takes over, so the status
                  // stays readable instead of being cut at "Hermes".
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: Theme.of(
                    context,
                  ).textTheme.bodySmall?.copyWith(color: chroma.textSecondary),
                ),
              ),
            ),
            _HermesStopButton(
              onStop: widget.onStop,
              stopPending: widget.stopPending,
              label: l10n.stop,
              chroma: chroma,
            ),
          ],
        ),
      ),
    );
  }
}

/// The compact bubble that stands in for the message Hermes is composing.
class _HermesDotsBubble extends StatelessWidget {
  const _HermesDotsBubble({
    required this.loop,
    required this.reduced,
    required this.chroma,
  });

  final Animation<double> loop;
  final bool reduced;
  final AppChroma chroma;

  @override
  Widget build(BuildContext context) {
    // `accentInk`, not `accent`: the dots are progress, which is an accent
    // job, but they sit on `surfaceRaised` and a pale seed washes out there in
    // light mode. `accentInk` is the same hue held to 4.5:1 on app surfaces,
    // so the wave reads identically under every preset in both brightnesses.
    final color = chroma.accentInk;
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.m,
        vertical: AppSpacing.s,
      ),
      decoration: BoxDecoration(
        color: chroma.surfaceRaised,
        borderRadius: AppRadius.rL,
        border: Border.all(color: chroma.borderSubtle),
      ),
      child: RepaintBoundary(
        child: reduced
            ? Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (var i = 0; i < 3; i++) ...[
                    if (i > 0) const SizedBox(width: AppSpacing.xs),
                    _Dot(index: i, color: color, amplitude: 1),
                  ],
                ],
              )
            : AnimatedBuilder(
                animation: loop,
                builder: (context, _) => Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    for (var i = 0; i < 3; i++) ...[
                      if (i > 0) const SizedBox(width: AppSpacing.xs),
                      _Dot(
                        index: i,
                        color: color,
                        amplitude: hermesTypingDotAmplitude(loop.value, i),
                      ),
                    ],
                  ],
                ),
              ),
      ),
    );
  }
}

/// Where dot [index] sits in its rise-and-fall at loop phase [loop].
///
/// Exposed for the widget test, which asserts the wave actually moves and
/// that every dot is at rest in the reduced-motion phase.
double hermesTypingDotAmplitude(double loop, int index) {
  var local = (loop - index * _dotStaggerFraction) % 1.0;
  if (local < 0) local += 1;
  if (local >= _dotPulseFraction) return 0;
  const half = _dotPulseFraction / 2;
  final rise = local < half ? local / half : (_dotPulseFraction - local) / half;
  return AppMotion.easeInOut.transform(rise.clamp(0.0, 1.0));
}

/// Key on dot [index]'s scale transform, so a test can read the wave the
/// widget actually rendered instead of recomputing it.
ValueKey<String> hermesTypingDotKey(int index) =>
    ValueKey<String>('hermes-typing-dot-$index');

class _Dot extends StatelessWidget {
  const _Dot({
    required this.index,
    required this.color,
    required this.amplitude,
  });

  final int index;
  final Color color;
  final double amplitude;

  @override
  Widget build(BuildContext context) {
    return SizedBox.square(
      dimension: _dotSize,
      child: Center(
        child: Transform.scale(
          key: hermesTypingDotKey(index),
          scale: _dotRestScale + ((1 - _dotRestScale) * amplitude),
          child: Container(
            width: _dotSize,
            height: _dotSize,
            decoration: BoxDecoration(
              color: color.withValues(
                alpha: _dotRestOpacity + ((1 - _dotRestOpacity) * amplitude),
              ),
              shape: BoxShape.circle,
            ),
          ),
        ),
      ),
    );
  }
}

/// A quiet, neutral Stop.
///
/// Stopping a turn is ordinary, reversible housekeeping, not destruction, so
/// it is drawn in secondary ink rather than the error colour that used to
/// pull the eye away from the transcript. Still a [TextButton] under the
/// hood: it is the button type the surrounding Hermes tests reach for by key.
class _HermesStopButton extends StatelessWidget {
  const _HermesStopButton({
    required this.onStop,
    required this.stopPending,
    required this.label,
    required this.chroma,
  });

  final VoidCallback? onStop;
  final bool stopPending;
  final String label;
  final AppChroma chroma;

  @override
  Widget build(BuildContext context) {
    return TextButton(
      key: const ValueKey('hermes-live-stop'),
      style: TextButton.styleFrom(
        padding: EdgeInsets.zero,
        minimumSize: const Size.square(_stopTarget),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        foregroundColor: chroma.textSecondary,
        disabledForegroundColor: chroma.textDisabled,
        shape: RoundedRectangleBorder(borderRadius: AppRadius.rPill),
      ),
      onPressed: onStop,
      child: Tooltip(
        message: label,
        child: SizedBox.square(
          dimension: _stopTarget,
          child: Center(
            child: stopPending
                ? const SizedBox.square(
                    dimension: AppSpacing.l,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                // The ringed glyph, not the bare square: an unringed square
                // at this size reads as an empty checkbox.
                : Icon(
                    AppIcons.stopCircleOutlined,
                    size: _stopIconSize,
                    semanticLabel: label,
                  ),
          ),
        ),
      ),
    );
  }
}
