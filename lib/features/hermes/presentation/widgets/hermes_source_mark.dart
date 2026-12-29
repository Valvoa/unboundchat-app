// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import 'hermes_source_platform.dart';

/// Neutral provenance on the avatar's bottom-end corner, separate from unread.
class HermesSourceMark extends StatelessWidget {
  const HermesSourceMark({required this.platform, super.key});
  final String platform;

  @override
  Widget build(BuildContext context) => ExcludeSemantics(
    child: Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: context.chroma.surfaceRaised,
        border: Border.all(color: context.chroma.canvas, width: 2),
      ),
      child: Icon(
        HermesSourcePlatform.icon(platform),
        size: 11,
        color: context.chroma.textSecondary,
      ),
    ),
  );
}
