// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../chat/presentation/widgets/conversation_icon.dart';

/// A project's hue-tinted icon tile. The hue is stable per project (derived
/// from its id), so a project reads the same in the list, the sidebar and its
/// own screen.
class RuntimeProjectTile extends StatelessWidget {
  /// Creates a tile.
  const RuntimeProjectTile({
    super.key,
    required this.projectId,
    required this.icon,
    this.size = 40,
  });

  /// The project id the hue derives from.
  final int projectId;

  /// The stored icon name (or a legacy emoji from a migrated folder).
  final String? icon;

  /// Edge length.
  final double size;

  @override
  Widget build(BuildContext context) {
    final hue = HueToken.values[projectId.abs() % HueToken.values.length];
    final colors = hueColorsFor(hue);
    return ExcludeSemantics(
      child: Container(
        width: size,
        height: size,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colors.background,
          borderRadius: BorderRadius.circular(
            size >= 40 ? AppRadius.tile : AppRadius.tileSm,
          ),
          border: Border.all(color: colors.border),
        ),
        child: folderIconWidget(
          icon,
          size: size * 0.5,
          color: colors.foreground,
        ),
      ),
    );
  }
}
