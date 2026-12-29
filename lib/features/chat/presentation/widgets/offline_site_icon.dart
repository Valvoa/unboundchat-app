// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';

/// A local site marker for links and citations.
class OfflineSiteIcon extends StatelessWidget {
  final double size;
  final double iconSize;

  const OfflineSiteIcon({
    super.key,
    required this.size,
    required this.iconSize,
  });

  @override
  Widget build(BuildContext context) {
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: context.chroma.accentContainer,
          borderRadius: AppRadius.rXS,
          border: Border.all(color: context.chroma.accentBorder),
        ),
        child: Icon(
          AppIcons.link,
          size: iconSize,
          color: context.chroma.accentInk,
        ),
      ),
    );
  }
}
