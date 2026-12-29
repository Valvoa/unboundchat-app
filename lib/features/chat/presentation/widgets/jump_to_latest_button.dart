// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';
import '../controllers/latest_navigation.dart';

/// Appears when the newest message is more than 400 pixels below view.
class JumpToLatestButton extends StatelessWidget {
  const JumpToLatestButton({required this.scroll, super.key});

  final JumpToLatestSource scroll;

  @override
  Widget build(BuildContext context) {
    final label = AppLocalizations.of(context)!.jumpToLatest;
    return ValueListenableBuilder<bool>(
      valueListenable: scroll.showLatest,
      builder: (context, visible, _) {
        return IgnorePointer(
          ignoring: !visible,
          child: AnimatedScale(
            duration: AppMotion.accessible(context, AppMotion.med),
            curve: AppMotion.easeSpring,
            scale: visible ? 1 : .8,
            child: AnimatedOpacity(
              duration: AppMotion.accessible(context, AppMotion.med),
              opacity: visible ? 1 : 0,
              child: Semantics(
                button: true,
                onTap: visible ? scroll.scrollToLatest : null,
                label: label,
                child: InkWell(
                  onTap: visible ? scroll.scrollToLatest : null,
                  excludeFromSemantics: true,
                  customBorder: const CircleBorder(),
                  child: SizedBox.square(
                    dimension: 44,
                    child: Center(
                      child: Container(
                        width: 36,
                        height: 36,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: context.chroma.surfaceRaised,
                          border: Border.all(
                            color: context.chroma.borderStrong,
                          ),
                        ),
                        child: Icon(
                          AppIcons.arrowDown,
                          size: 18,
                          color: context.chroma.accentInk,
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

/// Positions the jump control at the pane edge above the composer.
class JumpToLatestOverlay extends StatelessWidget {
  const JumpToLatestOverlay({
    required this.scroll,
    required this.bottomInset,
    super.key,
  });

  final JumpToLatestSource scroll;
  final double bottomInset;

  @override
  Widget build(BuildContext context) => PositionedDirectional(
    end: AppSpacing.l,
    bottom: bottomInset + 16,
    child: JumpToLatestButton(scroll: scroll),
  );
}
