// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/config/supabase_providers.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../services/subscription/subscription_providers.dart';
import '../../../../shared/providers/account_checkout_provider.dart';
import '../../../../shared/providers/cloud_account_link_provider.dart';

// ============================================================
// Account-sync footer — collapsed into a single hair-separated row.
// ============================================================

class SubscriptionAccountSyncFooter extends ConsumerWidget {
  final bool isLinking;
  final Future<void> Function() onLink;
  final Future<void> Function() onLogin;

  const SubscriptionAccountSyncFooter({
    super.key,
    required this.isLinking,
    required this.onLink,
    required this.onLogin,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final isLinked = ref.watch(subscriptionLinkedProvider);
    final user = ref.watch(currentUserProvider);
    final isLoggedIn = user != null;
    if (!isLoggedIn) return const SizedBox.shrink();

    final title = isLinked ? l10n.subscriptionLinked : l10n.crossDeviceSync;
    final subtitle = isLinked
        ? l10n.linkedToAccount(
            ref.watch(cloudAccountLinkProvider).phase == CloudAccountPhase.done
                ? ref.watch(accountGateDisplayEmailProvider) ??
                      l10n.anonymousAccount
                : user.email ?? l10n.anonymousAccount,
          )
        : l10n.linkToSyncSubscription;

    Future<void> Function()? handler;
    if (!isLinked) {
      handler = isLoggedIn ? onLink : onLogin;
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(
          top: BorderSide(color: context.chroma.borderSubtle, width: 1),
          bottom: BorderSide(color: context.chroma.borderSubtle, width: 1),
        ),
      ),
      child: InkWell(
        onTap: isLinking || handler == null ? null : () => handler!(),
        splashFactory: NoSplash.splashFactory,
        highlightColor: context.chroma.surface,
        hoverColor: context.chroma.surface,
        child: Padding(
          padding: const EdgeInsets.symmetric(
            horizontal: AppSpacing.l,
            vertical: AppSpacing.m,
          ),
          child: Row(
            children: [
              Container(
                width: 32,
                height: 32,
                decoration: BoxDecoration(
                  color: isLinked
                      ? context.chroma.successContainer
                      : context.chroma.accentContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Icon(
                  isLinked ? AppIcons.link : AppIcons.linkOff,
                  size: 16,
                  color: isLinked
                      ? context.chroma.success
                      : context.chroma.accent,
                ),
              ),
              const SizedBox(width: AppSpacing.m),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 13.5,
                        fontWeight: FontWeight.w500,
                        color: context.chroma.textPrimary,
                        height: 1.3,
                      ),
                    ),
                    const SizedBox(height: 1),
                    Text(
                      subtitle,
                      style: TextStyle(
                        fontFamily: AppTypography.fontFamily,
                        fontSize: 12,
                        color: context.chroma.textTertiary,
                        height: 1.4,
                      ),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: AppSpacing.s),
              if (isLinking)
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(
                    strokeWidth: 2,
                    color: context.chroma.accent,
                  ),
                )
              else if (handler != null)
                AnimatedContainer(
                  duration: AppMotion.accessible(context, AppMotion.fast),
                  curve: AppMotion.easeOut,
                  child: Icon(
                    AppIcons.openInNew,
                    size: 16,
                    color: context.chroma.textTertiary,
                  ),
                )
              else if (isLinked)
                Icon(
                  AppIcons.checkCircle,
                  size: 16,
                  color: context.chroma.success,
                ),
            ],
          ),
        ),
      ),
    );
  }
}
