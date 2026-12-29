// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';

class ConversationAgentBadge extends StatelessWidget {
  const ConversationAgentBadge({super.key, this.compact = false});

  final bool compact;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final child = compact
        ? Container(
            width: 18,
            height: 18,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: context.chroma.accentContainer,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: context.chroma.accentBorder, width: 1),
            ),
            child: Icon(
              AppIcons.autoAwesome,
              size: 11,
              color: context.chroma.accent,
            ),
          )
        : Container(
            constraints: const BoxConstraints(maxWidth: 118),
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 3),
            decoration: BoxDecoration(
              color: context.chroma.accentContainer,
              borderRadius: BorderRadius.circular(AppRadius.s),
              border: Border.all(color: context.chroma.accentBorder, width: 1),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Icon(
                  AppIcons.autoAwesome,
                  size: 11,
                  color: context.chroma.accent,
                ),
                const SizedBox(width: 4),
                Flexible(
                  child: Text(
                    l10n.agentModeBadge,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      fontFamily: AppTypography.fontFamily,
                      fontSize: 11,
                      fontWeight: FontWeight.w700,
                      color: context.chroma.accent,
                      height: 1.1,
                    ),
                  ),
                ),
              ],
            ),
          );

    return Semantics(
      label: l10n.agentModeChatSemantic,
      child: Tooltip(message: l10n.agentModeChatSemantic, child: child),
    );
  }
}
