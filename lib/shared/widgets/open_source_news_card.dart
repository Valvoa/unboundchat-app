// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../core/config/app_chroma.dart';
import '../../core/config/app_icons.dart';
import '../../core/config/spacing.dart';
import '../../core/config/typography.dart';
import '../../core/widgets/interactive.dart';
import '../providers/open_source_news_provider.dart';
import '../utils/legal_document_launcher.dart';
import 'open_rail/open_corner.dart';

/// One-time card in the chat list: the source code is open, and how to help.
///
/// It is read and focused as title, text, links, Close, although Close is
/// drawn in the top corner.
class OpenSourceNewsCard extends ConsumerWidget {
  const OpenSourceNewsCard({required this.margin, super.key});

  final EdgeInsetsGeometry margin;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    // Beside the icon and Close, a large title would break inside a word.
    final largeText = MediaQuery.textScalerOf(context).scale(10) > 13;
    final title = Semantics(
      sortKey: const OrdinalSortKey(0),
      header: true,
      child: Padding(
        // Shows only when the title wraps.
        padding: const EdgeInsets.symmetric(vertical: AppSpacing.xs),
        child: Text(
          l10n.openSourceNewsTitle,
          style: AppTypography.rowTitle.copyWith(color: chroma.textPrimary),
        ),
      ),
    );
    return Padding(
      padding: margin,
      child: FocusTraversalGroup(
        policy: OrderedTraversalPolicy(),
        child: Semantics(
          container: true,
          explicitChildNodes: true,
          child: OpenCornerBox(
            background: chroma.surface,
            borderColor: chroma.borderSubtle,
            radius: AppRadius.m,
            animatePixels: false,
            padding: const EdgeInsetsDirectional.fromSTEB(
              AppSpacing.l,
              AppSpacing.s,
              AppSpacing.s,
              AppSpacing.xs,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  children: [
                    Icon(AppIcons.code, size: 18, color: chroma.textSecondary),
                    const SizedBox(width: AppSpacing.s),
                    Expanded(
                      child: largeText ? const SizedBox.shrink() : title,
                    ),
                    _ordered(
                      4,
                      Interactive(
                        style: InteractiveStyle.iconGhost,
                        size: const Size.square(AppLayout.hitTarget),
                        semanticLabel: l10n.close,
                        onTap: () => _close(context, ref),
                        child: const Icon(AppIcons.close, size: 16),
                      ),
                    ),
                  ],
                ),
                if (largeText) title,
                Padding(
                  padding: const EdgeInsetsDirectional.only(end: AppSpacing.s),
                  child: Semantics(
                    sortKey: const OrdinalSortKey(1),
                    child: Text(
                      l10n.openSourceNewsBody,
                      style: AppTypography.optionDescription.copyWith(
                        color: chroma.textSecondary,
                      ),
                    ),
                  ),
                ),
                Wrap(
                  spacing: AppSpacing.l,
                  children: [
                    _ordered(
                      2,
                      _NewsLink(
                        label: l10n.openSourceNewsCode,
                        onTap: () => _open(context, ProjectPage.sourceCode),
                      ),
                    ),
                    _ordered(
                      3,
                      _NewsLink(
                        label: l10n.openSourceNewsHelp,
                        onTap: () => _open(context, ProjectPage.contributing),
                      ),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _ordered(double order, Widget child) => Semantics(
    sortKey: OrdinalSortKey(order),
    child: FocusTraversalOrder(order: NumericFocusOrder(order), child: child),
  );

  void _open(BuildContext context, ProjectPage page) {
    unawaited(
      openPublishedPage(
        context,
        page,
        page.url,
        onOpened: () => unawaited(OpenSourceNews.markSeen()),
      ),
    );
  }

  void _close(BuildContext context, WidgetRef ref) {
    // Close is last in order, so a keyboard user goes on with the chat list.
    final focus = FocusManager.instance.primaryFocus;
    if (focus?.context?.findAncestorWidgetOfExactType<OpenSourceNewsCard>() !=
        null) {
      focus!.nextFocus();
    }
    unawaited(ref.read(openSourceNewsProvider.notifier).close());
  }
}

class _NewsLink extends StatelessWidget {
  const _NewsLink({required this.label, required this.onTap});

  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = context.chroma.accentInk;
    return Interactive(
      style: InteractiveStyle.action,
      padding: EdgeInsets.zero,
      semanticLabel: '$label. ${AppLocalizations.of(context)!.opensInBrowser}',
      onTap: onTap,
      child: ExcludeSemantics(
        child: ConstrainedBox(
          constraints: const BoxConstraints(minHeight: AppLayout.hitTarget),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Flexible(
                child: Text(
                  label,
                  style: AppTypography.pillLabel.copyWith(
                    color: color,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: AppSpacing.xs),
              Icon(AppIcons.arrowOutward, size: 14, color: color),
            ],
          ),
        ),
      ),
    );
  }
}
