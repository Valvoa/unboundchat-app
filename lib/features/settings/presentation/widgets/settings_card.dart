// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/spacing.dart';
import '../../../../shared/widgets/app_surface.dart';
import '../../../../core/config/app_chroma.dart';

/// Opaque semantic panel that groups related settings rows.
class SettingsCard extends StatelessWidget {
  final List<Widget> children;
  final bool dividers;
  const SettingsCard({super.key, required this.children, this.dividers = true});

  @override
  Widget build(BuildContext context) {
    return AppSurface(
      level: AppSurfaceLevel.panel,
      margin: const EdgeInsets.symmetric(horizontal: AppSpacing.l),
      borderRadius: AppRadius.rM,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var index = 0; index < children.length; index++) ...[
            if (dividers && index > 0)
              ColoredBox(
                color: context.chroma.borderSubtle,
                child: const SizedBox(height: 1),
              ),
            children[index],
          ],
        ],
      ),
    );
  }
}
