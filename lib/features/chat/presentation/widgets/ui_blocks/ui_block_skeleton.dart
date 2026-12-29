// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';
import 'ui_block_surface.dart';

/// Static streaming placeholder, also safe with reduced motion.
class UiBlockSkeleton extends StatelessWidget {
  const UiBlockSkeleton({super.key});
  @override
  Widget build(BuildContext context) => UiBlockSurface(
    child: ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 160),
      child: Semantics(
        liveRegion: true,
        child: Center(
          child: Text(AppLocalizations.of(context)!.uiBlockBuilding),
        ),
      ),
    ),
  );
}
