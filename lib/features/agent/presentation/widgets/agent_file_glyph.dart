// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/typography.dart';

/// Compact file mark with a folded top-end corner.
class AgentFileGlyph extends StatelessWidget {
  const AgentFileGlyph({super.key, required this.fileName, this.label});

  final String fileName;
  final String? label;

  @override
  Widget build(BuildContext context) {
    final parts = fileName.split('.');
    final extension =
        label ?? (parts.length > 1 ? parts.last.toUpperCase() : null);
    final c = context.chroma;
    return ExcludeSemantics(
      child: CustomPaint(
        painter: _FileGlyphPainter(
          fill: c.surfaceRaised,
          outline: c.borderStrong,
          rtl: Directionality.of(context) == TextDirection.rtl,
        ),
        child: SizedBox.square(
          dimension: 36,
          child: Center(
            child: extension == null
                ? Icon(
                    AppIcons.descriptionOutlined,
                    size: 18,
                    color: c.accentInk,
                  )
                : Text(
                    extension.length > 4
                        ? extension.substring(0, 4)
                        : extension,
                    style: AppTypography.tagMono.copyWith(color: c.accentInk),
                  ),
          ),
        ),
      ),
    );
  }
}

class _FileGlyphPainter extends CustomPainter {
  const _FileGlyphPainter({
    required this.fill,
    required this.outline,
    required this.rtl,
  });

  final Color fill;
  final Color outline;
  final bool rtl;

  @override
  void paint(Canvas canvas, Size size) {
    if (rtl) {
      canvas.translate(size.width, 0);
      canvas.scale(-1, 1);
    }
    const fold = 8.0;
    final path = Path()
      ..moveTo(1, 1)
      ..lineTo(size.width - fold - 1, 1)
      ..lineTo(size.width - 1, fold + 1)
      ..lineTo(size.width - 1, size.height - 1)
      ..lineTo(1, size.height - 1)
      ..close();
    canvas.drawPath(path, Paint()..color = fill);
    canvas.drawPath(
      path,
      Paint()
        ..color = outline
        ..style = PaintingStyle.stroke,
    );
    canvas.drawLine(
      Offset(size.width - fold - 1, 1),
      Offset(size.width - fold - 1, fold + 1),
      Paint()..color = outline,
    );
    canvas.drawLine(
      Offset(size.width - fold - 1, fold + 1),
      Offset(size.width - 1, fold + 1),
      Paint()..color = outline,
    );
  }

  @override
  bool shouldRepaint(_FileGlyphPainter oldDelegate) =>
      fill != oldDelegate.fill ||
      outline != oldDelegate.outline ||
      rtl != oldDelegate.rtl;
}
