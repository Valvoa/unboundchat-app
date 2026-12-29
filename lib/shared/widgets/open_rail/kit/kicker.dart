// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/open_rail_tokens.dart';
import '../../../../core/config/typography.dart';

/// Small uppercase section label with the Open Rail lead pixel.
class Kicker extends StatelessWidget {
  const Kicker(this.text, {super.key});

  final String text;

  @override
  Widget build(BuildContext context) {
    final c = context.chroma;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        DecoratedBox(
          decoration: BoxDecoration(
            color: c.accent,
            borderRadius: BorderRadius.circular(AppOpenCorner.pixelRadius),
          ),
          child: const SizedBox.square(dimension: 6),
        ),
        const SizedBox(width: 8),
        Flexible(
          child: Text(
            text.toUpperCase(),
            style: AppTypography.kicker.copyWith(color: c.accentInk),
          ),
        ),
      ],
    );
  }
}
