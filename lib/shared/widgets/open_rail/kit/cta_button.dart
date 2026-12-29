// SPDX-License-Identifier: MIT
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/elevation.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../wait_indicator.dart';

/// Fill treatment for [CtaButton].
enum CtaVariant { primary, secondary }

/// Main Open Rail action, including busy and keyboard-focus states.
class CtaButton extends StatefulWidget {
  const CtaButton({
    required this.label,
    this.icon,
    this.trailingIcon,
    this.onPressed,
    this.onPressedAsync,
    this.variant = CtaVariant.primary,
    this.busy = false,
    this.busyLabel,
    this.autofocus = false,
    this.shimmer = true,
    this.focusNode,
    super.key,
  }) : assert(onPressed == null || onPressedAsync == null);

  final String label;
  final IconData? icon;
  final IconData? trailingIcon;
  final VoidCallback? onPressed;
  final Future<void> Function()? onPressedAsync;
  final CtaVariant variant;
  final bool busy;
  final String? busyLabel;
  final bool autofocus;
  final bool shimmer;
  final FocusNode? focusNode;

  @override
  State<CtaButton> createState() => _CtaButtonState();
}

class _CtaButtonState extends State<CtaButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _shimmer;
  bool _running = false;
  bool _hover = false;
  bool _pressed = false;
  bool _focused = false;

  bool get _enabled =>
      !_running &&
      !widget.busy &&
      (widget.onPressed != null || widget.onPressedAsync != null);

  @override
  void initState() {
    super.initState();
    _shimmer =
        AnimationController(vsync: this, duration: AppMotionFx.ctaShimmer)
          ..addStatusListener((_) {
            if (mounted) setState(() {});
          });
  }

  void _playShimmer() {
    if (widget.shimmer &&
        _enabled &&
        widget.variant == CtaVariant.primary &&
        !AppMotion.reduce(context)) {
      _shimmer.forward(from: 0);
    }
  }

  Future<void> _activate() async {
    if (!_enabled) return;
    if (widget.onPressed case final callback?) {
      callback();
      return;
    }
    if (widget.onPressedAsync case final callback?) {
      setState(() => _running = true);
      try {
        await callback();
      } finally {
        if (mounted) setState(() => _running = false);
      }
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (AppMotion.reduce(context)) {
      _shimmer.stop();
      _shimmer.value = 0;
    }
  }

  @override
  void dispose() {
    _shimmer.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    final primary = widget.variant == CtaVariant.primary;
    final ink = primary ? c.onAccent : c.textPrimary;
    final busy = widget.busy || _running;
    final label = busy ? widget.busyLabel ?? widget.label : widget.label;
    return Semantics(
      button: true,
      enabled: _enabled,
      label: label,
      onTap: _enabled ? _activate : null,
      excludeSemantics: true,
      child: Opacity(
        opacity: _enabled || busy ? 1 : .5,
        child: MouseRegion(
          onEnter: (_) {
            setState(() => _hover = true);
            if (PlatformUI.isDesktop) _playShimmer();
          },
          onExit: (_) => setState(() => _hover = false),
          child: AnimatedScale(
            scale: _pressed && !AppMotion.reduce(context)
                ? AppPressScale.cta
                : 1,
            duration: AppMotion.accessible(context, AppMotion.med),
            curve: AppMotion.easeOut,
            child: TweenAnimationBuilder<double>(
              tween: Tween(
                end:
                    _hover &&
                        PlatformUI.isDesktop &&
                        _enabled &&
                        !AppMotion.reduce(context)
                    ? -2.0
                    : 0.0,
              ),
              duration: AppMotion.accessible(context, AppMotion.med),
              builder: (context, lift, child) =>
                  Transform.translate(offset: Offset(0, lift), child: child),
              child: Material(
                color: Colors.transparent,
                child: InkWell(
                  autofocus: widget.autofocus,
                  focusNode: widget.focusNode,
                  onTap: _enabled ? _activate : null,
                  onTapDown: _enabled
                      ? (_) {
                          setState(() => _pressed = true);
                          _playShimmer();
                        }
                      : null,
                  onTapUp: _enabled
                      ? (_) => setState(() => _pressed = false)
                      : null,
                  onTapCancel: _enabled
                      ? () => setState(() => _pressed = false)
                      : null,
                  onFocusChange: (focused) =>
                      setState(() => _focused = focused),
                  borderRadius: AppRadius.rM,
                  child: AnimatedContainer(
                    duration: AppMotion.accessible(context, AppMotion.fast),
                    constraints: const BoxConstraints(minHeight: 48),
                    padding: const EdgeInsets.symmetric(
                      horizontal: 18,
                      vertical: 14,
                    ),
                    decoration: BoxDecoration(
                      color: primary ? null : c.surfaceRaised,
                      gradient: primary ? c.accentGradient : null,
                      borderRadius: AppRadius.rM,
                      border: primary
                          ? null
                          : Border.all(color: c.borderStrong),
                      boxShadow: primary
                          ? [
                              ...AppElevation.sendRing(c),
                              ...(_hover && _enabled && PlatformUI.isDesktop
                                  ? AppElevation.ctaGlowHover(c)
                                  : AppElevation.accentGlow(c)),
                            ]
                          : null,
                    ),
                    foregroundDecoration: _focused
                        ? BoxDecoration(
                            borderRadius: AppRadius.rM,
                            border: Border.all(color: c.accentBorder, width: 2),
                          )
                        : null,
                    child: Stack(
                      alignment: Alignment.center,
                      children: [
                        if (primary &&
                            widget.shimmer &&
                            !busy &&
                            _shimmer.isAnimating)
                          Positioned.fill(
                            child: IgnorePointer(
                              child: ClipRRect(
                                borderRadius: AppRadius.rM,
                                child: AnimatedBuilder(
                                  animation: _shimmer,
                                  builder: (context, _) => ShaderMask(
                                    // dstIn hides squares outside the moving band.
                                    blendMode: BlendMode.dstIn,
                                    shaderCallback: (bounds) {
                                      final width = bounds.width;
                                      final center =
                                          -.5 * width +
                                          2 *
                                              width *
                                              AppMotion.easeInOut.transform(
                                                _shimmer.value,
                                              );
                                      final halfBand = width * .24;
                                      return ui.Gradient.linear(
                                        Offset(
                                          center - halfBand,
                                          -halfBand * .176,
                                        ),
                                        Offset(
                                          center + halfBand,
                                          halfBand * .176,
                                        ),
                                        [
                                          Colors.white.withValues(alpha: 0),
                                          Colors.white,
                                          Colors.white.withValues(alpha: 0),
                                        ],
                                        [0, .5, 1],
                                      );
                                    },
                                    child: const CustomPaint(
                                      painter: _CheckerShimmer(),
                                    ),
                                  ),
                                ),
                              ),
                            ),
                          ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            if (busy) ...[
                              ColorFiltered(
                                colorFilter: ColorFilter.mode(
                                  ink,
                                  BlendMode.srcIn,
                                ),
                                child: const PixelHopIndicator(scale: .8),
                              ),
                              const SizedBox(width: 8),
                            ] else if (widget.icon case final icon?) ...[
                              Icon(icon, size: 18, color: ink),
                              const SizedBox(width: 8),
                            ],
                            Flexible(
                              child: Text(
                                label,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.controlLabel.copyWith(
                                  color: ink,
                                ),
                              ),
                            ),
                            if (!busy && widget.trailingIcon != null) ...[
                              const SizedBox(width: 8),
                              Transform.flip(
                                flipX:
                                    Directionality.of(context) ==
                                    TextDirection.rtl,
                                child: Icon(
                                  widget.trailingIcon,
                                  size: 18,
                                  color: ink,
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// White is the spec's 34% highlight, independent of the active accent.
class _CheckerShimmer extends CustomPainter {
  const _CheckerShimmer();

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = Colors.white.withValues(alpha: .34);
    for (var x = 0.0; x < size.width; x += 6) {
      for (var y = 0.0; y < size.height; y += 6) {
        canvas.drawRect(Rect.fromLTWH(x + 3, y, 3, 3), paint);
        canvas.drawRect(Rect.fromLTWH(x, y + 3, 3, 3), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_CheckerShimmer oldDelegate) => false;
}
