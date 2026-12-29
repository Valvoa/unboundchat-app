// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/widgets/interactive.dart';
import '../../services/sync/sync_unlock_state.dart';

export '../../services/sync/sync_unlock_nudge_service.dart';
export '../../services/sync/sync_unlock_state.dart';

/// Persistent recovery entry point shown while account sync needs user action.
class SyncLockedBanner extends ConsumerWidget {
  const SyncLockedBanner({super.key, required this.onAction});

  final VoidCallback onAction;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final unlockState = ref.watch(syncUnlockStateProvider);
    if (!unlockState.isUnlockRequired) return const SizedBox.shrink();

    final l10n = AppLocalizations.of(context)!;
    final needsReauthentication =
        unlockState.reason ==
        SyncUnlockReason.remoteGenerationReauthenticationRequired;
    final ownedReset = unlockState.reason == SyncUnlockReason.ownedResetPending;
    final description = ownedReset
        ? l10n.syncResetPendingDescription
        : needsReauthentication
        ? l10n.syncReauthenticationRequired
        : l10n.syncLockedDescription;
    final actionLabel = needsReauthentication || ownedReset
        ? l10n.syncSettings
        : l10n.unlock;

    return Padding(
      key: const ValueKey('sync-locked-banner'),
      padding: const EdgeInsets.fromLTRB(
        AppSpacing.l,
        AppSpacing.s,
        AppSpacing.l,
        4,
      ),
      child: Interactive(
        style: InteractiveStyle.row,
        onTap: onAction,
        semanticLabel: '${l10n.syncLocked}. $description. $actionLabel',
        child: Container(
          decoration: BoxDecoration(
            color: context.chroma.warningContainer,
            borderRadius: AppRadius.rM,
            border: Border.all(
              color: context.chroma.warning.withValues(alpha: 0.45),
            ),
          ),
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.m,
            vertical: AppSpacing.m,
          ),
          child: Row(
            children: [
              Container(
                width: 36,
                height: 36,
                decoration: BoxDecoration(
                  color: context.chroma.warning,
                  borderRadius: BorderRadius.circular(10),
                ),
                alignment: Alignment.center,
                child: const Icon(AppIcons.lock, size: 18, color: Colors.white),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      l10n.syncLocked,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      description,
                      maxLines: 3,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textSecondary,
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              Text(
                actionLabel,
                style: TextStyle(
                  fontFamily: AppTypography.fontFamily,
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: context.chroma.warning,
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Icon(
                AppIcons.chevronRight,
                size: 14,
                color: context.chroma.warning,
              ),
            ],
          ),
        ),
      ),
    );
  }
}
