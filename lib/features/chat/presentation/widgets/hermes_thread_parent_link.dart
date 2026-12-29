// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../l10n/app_localizations.dart';

/// Read-only navigation to the saved local parent of a linked Hermes chat.
class HermesThreadParentLink extends StatelessWidget {
  const HermesThreadParentLink({super.key, this.title, this.onOpen});

  final String? title;
  final VoidCallback? onOpen;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final available = title?.trim().isNotEmpty == true && onOpen != null;
    final label = title?.trim().isNotEmpty == true
        ? l10n.hermesParentChat(title!)
        : l10n.hermesParentUnavailable;
    return Semantics(
      button: available,
      label: label,
      onTap: available ? onOpen : null,
      child: ExcludeSemantics(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            AppSpacing.l,
            AppSpacing.s,
            AppSpacing.l,
            0,
          ),
          child: Material(
            color: Theme.of(context).colorScheme.surfaceContainer,
            borderRadius: AppRadius.rM,
            child: InkWell(
              key: const ValueKey('hermes-parent-link'),
              borderRadius: AppRadius.rM,
              onTap: available ? onOpen : null,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 44),
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.m,
                    vertical: AppSpacing.s,
                  ),
                  child: Row(
                    children: [
                      Icon(
                        title?.trim().isNotEmpty == true
                            ? AppIcons.chat
                            : AppIcons.info,
                        color: available
                            ? context.chroma.accentInk
                            : Theme.of(context).colorScheme.onSurfaceVariant,
                      ),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: Text(
                          label,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (available) const Icon(AppIcons.chevronRight),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
