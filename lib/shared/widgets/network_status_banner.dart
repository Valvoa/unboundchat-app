// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../providers/connectivity_provider.dart';
import 'package:unboundchat/core/config/app_chroma.dart';

/// Inline offline banner for the chat input bar / settings.
class NetworkStatusBanner extends ConsumerWidget {
  const NetworkStatusBanner({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final isOnline = ref.watch(isOnlineProvider);
    final l10n = AppLocalizations.of(context)!;

    if (isOnline) return const SizedBox.shrink();

    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: AppSpacing.l,
        vertical: AppSpacing.s + 2,
      ),
      decoration: BoxDecoration(
        color: context.chroma.dangerContainer,
        border: Border(
          bottom: BorderSide(
            color: context.chroma.danger.withValues(alpha: 0.45),
          ),
        ),
      ),
      child: Row(
        children: [
          Icon(AppIcons.wifiOff, size: 18, color: context.chroma.danger),
          const SizedBox(width: AppSpacing.s),
          Expanded(
            child: Text(
              l10n.noInternetConnection,
              style: TextStyle(
                fontFamily: AppTypography.fontFamily,
                fontSize: 13,
                color: context.chroma.danger,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
          MouseRegion(
            cursor: SystemMouseCursors.click,
            child: GestureDetector(
              onTap: () =>
                  ref.read(connectivityMonitorProvider).refresh('retry'),
              behavior: HitTestBehavior.opaque,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: AppSpacing.s,
                  vertical: 4,
                ),
                child: Text(
                  l10n.retry,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                    color: context.chroma.danger,
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}

/// Wrapper widget that shows a slim offline strip above [child].
class NetworkAwareWidget extends ConsumerWidget {
  final Widget child;

  const NetworkAwareWidget({super.key, required this.child});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final status = ref.watch(networkStatusProvider);
    final l10n = AppLocalizations.of(context)!;

    final isOffline = status == NetworkStatus.offline;

    // Keep the same wrapper/child slots across transitions. Offline owns the
    // top system inset; SafeArea removes it from the navigator's MediaQuery so
    // route app bars do not reserve that space a second time.
    return SafeArea(
      top: isOffline,
      bottom: false,
      left: false,
      right: false,
      child: Column(
        children: [
          if (isOffline)
            Material(
              color: context.chroma.dangerContainer,
              child: SafeArea(
                top: false,
                bottom: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: AppSpacing.l,
                    vertical: AppSpacing.s,
                  ),
                  child: Semantics(
                    liveRegion: true,
                    child: Row(
                      children: [
                        Icon(
                          AppIcons.wifiOff,
                          size: 14,
                          color: context.chroma.danger,
                        ),
                        const SizedBox(width: AppSpacing.s),
                        Expanded(
                          child: Text(
                            l10n.youreOffline,
                            style: Theme.of(context).textTheme.labelMedium
                                ?.copyWith(color: context.chroma.danger),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            )
          else
            const SizedBox.shrink(),
          // Confine route semantics blocking to the navigator, so its current
          // route cannot hide the separately painted global status strip.
          Expanded(child: Semantics(container: true, child: child)),
        ],
      ),
    );
  }
}
