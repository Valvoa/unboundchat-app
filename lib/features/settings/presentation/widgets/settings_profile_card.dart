// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/app_config.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../../shared/widgets/open_rail/sync_dot.dart';
import '../../../chat/presentation/providers/chat_providers.dart';
import '../screens/sync_settings_screen.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import '../../data/providers/settings_sync_controller.dart' show SyncState;
import 'sync_sections/sync_status_header.dart' show syncPresentationLabel;

/// Top-of-hub profile card.
///
/// Opens sync setup so guest sign-in completes its encryption flow.
class SettingsProfileCard extends ConsumerWidget {
  const SettingsProfileCard({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final isSignedIn = ref.watch(isSyncAuthenticatedProvider);
    final status = ref.watch(syncPresentationStatusProvider);
    final liveStatus = status.value;
    final statusText = status.isLoading
        ? l10n.checkingSyncStatus
        : status.hasError || liveStatus == null
        ? l10n.syncError
        : syncPresentationLabel(l10n, liveStatus);
    final access = AppConfig.kSubscriptionsEnabled
        ? ref.watch(entitlementAccessProvider).pro
        : EntitlementDecision.unknown;
    final hasPro = access == EntitlementDecision.granted;
    final email = ref.watch(syncUserEmailProvider);
    final displayNameAsync = ref.watch(userDisplayNameProvider);

    final displayName = displayNameAsync.whenOrNull(data: (n) => n);

    final String primary;
    final String? secondary;
    if (isSignedIn) {
      if (displayName != null && displayName.isNotEmpty) {
        primary = displayName;
        secondary = email;
      } else if (email != null && email.isNotEmpty) {
        primary = email;
        secondary = null;
      } else {
        primary = l10n.account;
        secondary = null;
      }
    } else {
      primary = displayName?.isNotEmpty == true ? displayName! : l10n.account;
      secondary = l10n.signIn;
    }

    final initial = _initialFor(primary);

    return Padding(
      padding: const EdgeInsetsDirectional.fromSTEB(
        AppSpacing.l,
        AppSpacing.l,
        AppSpacing.l,
        0,
      ),
      child: OpenCornerBox(
        radius: AppRadius.m,
        background: context.chroma.surface,
        child: InkWell(
          borderRadius: AppRadius.rM,
          onTap: () => _openAccount(context),
          child: Padding(
            padding: const EdgeInsets.all(AppSpacing.l),
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                _Avatar(initial: initial),
                const SizedBox(width: 14),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        primary,
                        style: AppTypography.sectionTitle.copyWith(
                          color: context.chroma.textPrimary,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                      if (secondary != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          secondary,
                          style: AppTypography.controlValue.copyWith(
                            color: context.chroma.textTertiary,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                      if (isSignedIn) ...[
                        const SizedBox(height: 4),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            SyncDot(
                              pulsing: liveStatus?.state == SyncState.syncing,
                              color:
                                  liveStatus?.state == SyncState.disabled ||
                                      liveStatus?.state == SyncState.offline ||
                                      (liveStatus?.pendingChanges ?? 0) > 0
                                  ? context.chroma.warning
                                  : liveStatus?.state == SyncState.error
                                  ? context.chroma.danger
                                  : context.chroma.success,
                            ),
                            const SizedBox(width: 6),
                            Flexible(
                              child: Text(
                                statusText,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: AppTypography.supporting.copyWith(
                                  color: context.chroma.textTertiary,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
                const SizedBox(width: 4),
                if (AppConfig.kSubscriptionsEnabled &&
                    access != EntitlementDecision.unknown)
                  DecoratedBox(
                    decoration: BoxDecoration(
                      color: hasPro
                          ? context.chroma.warningContainer
                          : context.chroma.surfaceRaised,
                      borderRadius: AppRadius.rPill,
                      border: hasPro
                          ? null
                          : Border.all(color: context.chroma.borderSubtle),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 4,
                      ),
                      child: Text(
                        (hasPro ? l10n.proPlan : l10n.freePlan).toUpperCase(),
                        style: AppTypography.badge.copyWith(
                          fontFamily: AppTypography.fontFamily,
                          color: hasPro
                              ? context.chroma.warning
                              : context.chroma.textTertiary,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  ),
                const SizedBox(width: 8),
                Icon(
                  Directionality.of(context) == TextDirection.rtl
                      ? AppIcons.chevronLeft
                      : AppIcons.chevronRight,
                  size: 18,
                  color: context.chroma.textTertiary,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  void _openAccount(BuildContext context) {
    Navigator.push(
      context,
      platformPageRoute(builder: (_) => const SyncSettingsScreen()),
    );
  }

  String _initialFor(String name) {
    final trimmed = name.trim();
    if (trimmed.isEmpty) return '?';
    final firstChar = trimmed.runes.first;
    return String.fromCharCode(firstChar).toUpperCase();
  }
}

class _Avatar extends StatelessWidget {
  final String initial;
  const _Avatar({required this.initial});

  @override
  Widget build(BuildContext context) {
    return Container(
      width: 48,
      height: 48,
      decoration: BoxDecoration(
        shape: BoxShape.circle,
        color: context.chroma.accentContainer,
        border: Border.all(color: context.chroma.accentBorder),
      ),
      // Center the initial directly — the previous build tried to fake CSS
      // `inset 0 1px 0 white/0.25` with a Positioned 1px Container, which
      // rendered as a hard horizontal line across the top of the avatar
      // instead of a subtle inner highlight. Flutter has no inset-shadow
      // primitive worth the effort here; the accent gradient already reads
      // as raised without it.
      alignment: Alignment.center,
      child: Text(
        initial,
        style: AppTypography.screenTitle.copyWith(
          color: context.chroma.accentInk,
        ),
      ),
    );
  }
}
