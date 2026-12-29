// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/core/config/open_rail_tokens.dart';

/// Background treatments for full-screen surfaces.
enum AppCanvasTone {
  /// Quiet content canvas. This is the default for high-density screens.
  plain,

  /// Static, low-contrast brand atmosphere for sparse or editorial screens.
  atmospheric,
}

/// Full-screen semantic canvas for the design language.
///
/// The atmospheric treatment is deliberately static and opaque. It adds a
/// restrained accent presence without blur, backdrop filters, or continuously
/// animated gradients.
class AppCanvas extends StatelessWidget {
  final Widget child;
  final AppCanvasTone tone;

  const AppCanvas({
    super.key,
    required this.child,
    this.tone = AppCanvasTone.plain,
  });

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    if (tone == AppCanvasTone.plain) {
      return ColoredBox(color: chroma.canvas, child: child);
    }

    return CustomPaint(
      painter: _AtmospherePainter(chroma, Theme.brightnessOf(context)),
      child: child,
    );
  }
}

class _AtmospherePainter extends CustomPainter {
  const _AtmospherePainter(this.chroma, this.brightness);

  final AppChroma chroma;
  final Brightness brightness;

  @override
  void paint(Canvas canvas, Size size) {
    final rect = Offset.zero & size;
    canvas.drawRect(
      rect,
      Paint()..shader = AppAtmosphere.shader(chroma, brightness, rect),
    );
  }

  @override
  bool shouldRepaint(_AtmospherePainter old) =>
      old.chroma != chroma || old.brightness != brightness;
}
