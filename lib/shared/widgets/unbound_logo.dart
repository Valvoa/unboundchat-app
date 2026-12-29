// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';

/// The canonical, transparent UnboundChat Open mark.
///
/// [dimension] is the stable layout slot. The artwork is optically enlarged
/// inside that slot without clipping its detached particles. By default the
/// mark is decorative; provide [semanticLabel] when the placement needs one
/// concise image announcement.
class UnboundLogo extends StatelessWidget {
  const UnboundLogo({required this.dimension, this.semanticLabel, super.key})
    : assert(dimension > 0),
      assert(semanticLabel == null || semanticLabel != '');

  static const assetPath = 'assets/icons/logo.svg';

  /// Optical enlargement shared with the animated Open mark.
  static const opticalScale = 1.26;

  final double dimension;
  final String? semanticLabel;

  @override
  Widget build(BuildContext context) {
    final artworkDimension = dimension * opticalScale;
    final artwork = SizedBox.square(
      dimension: artworkDimension,
      child: SvgPicture.asset(
        assetPath,
        fit: BoxFit.contain,
        excludeFromSemantics: true,
      ),
    );

    final mark = SizedBox.square(
      dimension: dimension,
      child: OverflowBox(
        minWidth: artworkDimension,
        maxWidth: artworkDimension,
        minHeight: artworkDimension,
        maxHeight: artworkDimension,
        child: artwork,
      ),
    );

    final label = semanticLabel;
    if (label == null) return ExcludeSemantics(child: mark);
    return Semantics(
      image: true,
      label: label,
      child: ExcludeSemantics(child: mark),
    );
  }
}
