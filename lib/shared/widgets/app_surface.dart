// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/elevation.dart';
import '../../core/config/spacing.dart';
import 'open_rail/open_corner.dart';

/// Semantic depth levels shared by surfaces.
enum AppSurfaceLevel {
  /// App bars, navigation rails, and persistent chrome.
  chrome,

  /// Cards, composer bodies, and ordinary grouped content.
  panel,

  /// Content that needs separation from its surrounding panel.
  raised,

  /// Dialogs, menus, and other floating transient content.
  overlay,

  /// Selective brand emphasis without implying additional physical height.
  accent,
}

/// Opaque semantic surface with centrally controlled depth and borders.
class AppSurface extends StatelessWidget {
  const AppSurface({
    super.key,
    required this.child,
    this.level = AppSurfaceLevel.panel,
    this.padding,
    this.margin,
    this.borderRadius,
    this.constraints,
    this.clipBehavior = Clip.antiAlias,
  });

  final Widget child;
  final AppSurfaceLevel level;
  final EdgeInsetsGeometry? padding;
  final EdgeInsetsGeometry? margin;
  final BorderRadius? borderRadius;
  final BoxConstraints? constraints;
  final Clip clipBehavior;

  @override
  Widget build(BuildContext context) {
    final chroma = context.chroma;
    final spec = _AppSurfaceSpec.resolve(level, chroma);
    final radius = borderRadius ?? spec.radius;
    final content = padding == null
        ? child
        : Padding(padding: padding!, child: child);

    return Container(
      margin: margin,
      constraints: constraints,
      decoration: BoxDecoration(
        color: spec.color,
        borderRadius: radius,
        border: Border.all(color: spec.borderColor),
        boxShadow:
            level == AppSurfaceLevel.overlay &&
                context.findAncestorWidgetOfExactType<OpenCornerBox>() != null
            ? const []
            : spec.shadows,
      ),
      child: ClipRRect(
        borderRadius: radius,
        clipBehavior: clipBehavior,
        child: Material(type: MaterialType.transparency, child: content),
      ),
    );
  }
}

class _AppSurfaceSpec {
  const _AppSurfaceSpec({
    required this.color,
    required this.borderColor,
    required this.radius,
    required this.shadows,
  });

  final Color color;
  final Color borderColor;
  final BorderRadius radius;
  final List<BoxShadow> shadows;

  static _AppSurfaceSpec resolve(AppSurfaceLevel level, AppChroma chroma) {
    return switch (level) {
      AppSurfaceLevel.chrome => _AppSurfaceSpec(
        color: chroma.chrome,
        borderColor: chroma.borderSubtle,
        radius: AppRadius.rM,
        shadows: const [],
      ),
      AppSurfaceLevel.panel => _AppSurfaceSpec(
        color: chroma.surface,
        borderColor: chroma.borderSubtle,
        radius: AppRadius.rM,
        shadows: const [],
      ),
      AppSurfaceLevel.raised => _AppSurfaceSpec(
        color: chroma.surfaceRaised,
        borderColor: chroma.borderStrong,
        radius: AppRadius.rL,
        shadows: AppElevation.ambient(chroma),
      ),
      AppSurfaceLevel.overlay => _AppSurfaceSpec(
        color: chroma.surface,
        borderColor: chroma.borderStrong,
        radius: AppRadius.rL,
        shadows: AppElevation.floatingShadow(chroma),
      ),
      AppSurfaceLevel.accent => _AppSurfaceSpec(
        color: Color.alphaBlend(chroma.accentContainer, chroma.surface),
        borderColor: chroma.accentBorder,
        radius: AppRadius.rL,
        shadows: AppElevation.accentGlow(chroma),
      ),
    };
  }
}
