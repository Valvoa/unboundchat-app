import 'package:flutter/material.dart';

class PhosphorIcon extends Icon {
  const PhosphorIcon(
    super.icon, {
    super.key,
    super.size,
    super.fill,
    super.weight,
    super.grade,
    super.opticalSize,
    super.color,
    super.shadows,
    super.semanticLabel,
    super.textDirection,
    this.duotoneSecondaryOpacity = 0.20,
    this.duotoneSecondaryColor,
  });

  final double duotoneSecondaryOpacity;
  final Color? duotoneSecondaryColor;

  @override
  Widget build(BuildContext context) {
    // Duotone secondary-layer rendering removed: it relied on the
    // PhosphorDuotoneIconData subclass, impossible now that IconData is
    // final. Icons render as a single glyph (the app already used Icon()
    // for all but one call site).
    return super.build(context);
  }
}
