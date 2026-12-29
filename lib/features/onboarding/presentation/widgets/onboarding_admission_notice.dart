// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import 'onboarding_pages.dart' show onboardingScriptFontFallback;

/// Open Rail callout with the Start page's recovery action in the copy column.
class OnboardingAdmissionNotice extends StatefulWidget {
  const OnboardingAdmissionNotice({
    required this.temporary,
    required this.busy,
    required this.onRetry,
    super.key,
  });

  final bool temporary;
  final bool busy;
  final VoidCallback? onRetry;

  @override
  State<OnboardingAdmissionNotice> createState() =>
      _OnboardingAdmissionNoticeState();
}

class _OnboardingAdmissionNoticeState extends State<OnboardingAdmissionNotice> {
  final _retryFocus = FocusNode();

  @override
  void didUpdateWidget(OnboardingAdmissionNotice oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.busy && !widget.busy && widget.temporary) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && widget.temporary && !widget.busy) {
          _retryFocus.requestFocus();
        }
      });
    }
  }

  @override
  void dispose() {
    _retryFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final (ink, background, icon, title, body) = widget.temporary
        ? (
            chroma.warning,
            chroma.warningContainer,
            AppIcons.errorOutline,
            l10n.onboardingKeyReadTemporaryTitle,
            l10n.onboardingKeyReadTemporaryBody,
          )
        : (
            chroma.danger,
            chroma.dangerContainer,
            AppIcons.shieldAlert,
            l10n.onboardingKeyUnusableTitle,
            l10n.onboardingKeyUnusableBody,
          );
    return Container(
      padding: const EdgeInsets.symmetric(
        horizontal: 14,
        vertical: AppSpacing.m,
      ),
      decoration: BoxDecoration(
        color: background,
        borderRadius: AppRadius.rS,
        border: Border.all(color: ink.withValues(alpha: 0.45)),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 1),
            child: ExcludeSemantics(child: Icon(icon, size: 18, color: ink)),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  container: true,
                  explicitChildNodes: true,
                  liveRegion: true,
                  label: '$title\n$body',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Semantics(
                        container: true,
                        header: true,
                        child: Text(
                          title,
                          style: AppTypography.supporting.copyWith(
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                            color: ink,
                            height: 1.45,
                          ),
                        ),
                      ),
                      const SizedBox(height: 2),
                      Semantics(
                        container: true,
                        child: Text(
                          body,
                          style: AppTypography.supporting.copyWith(
                            color: chroma.textSecondary,
                            fontSize: 13,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
                if (widget.temporary) ...[
                  const SizedBox(height: AppSpacing.xs),
                  _retryButton(context, ink, l10n),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _retryButton(BuildContext context, Color ink, AppLocalizations l10n) {
    final disabledInk = ink.withValues(alpha: 0.55);
    return MergeSemantics(
      child: Semantics(
        value: widget.busy ? l10n.loading : null,
        child: OutlinedButton(
          focusNode: _retryFocus,
          onPressed: widget.busy ? null : widget.onRetry,
          style: OutlinedButton.styleFrom(
            backgroundColor: Colors.transparent,
            foregroundColor: ink,
            disabledForegroundColor: disabledInk,
            side: BorderSide(color: widget.busy ? disabledInk : ink),
            shape: RoundedRectangleBorder(borderRadius: AppRadius.rS),
            padding: const EdgeInsets.symmetric(horizontal: AppSpacing.m),
            // Padded Material targets are 48 before the -4 vertical density.
            // The same adjustment brings the outlined surface to 32 high.
            visualDensity: const VisualDensity(vertical: -1),
            minimumSize: const Size(AppLayout.hitTarget, 36),
            tapTargetSize: MaterialTapTargetSize.padded,
            textStyle: AppTypography.supporting.copyWith(
              fontSize: 12,
              fontWeight: FontWeight.w600,
              fontFamilyFallback: onboardingScriptFontFallback,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.busy) ...[
                ExcludeSemantics(
                  child: SizedBox.square(
                    dimension: 12,
                    child: CircularProgressIndicator(
                      value: AppMotion.reduce(context) ? 0.75 : null,
                      color: disabledInk,
                      backgroundColor: Colors.transparent,
                      strokeWidth: 2,
                    ),
                  ),
                ),
                const SizedBox(width: AppSpacing.s),
              ],
              Flexible(child: Text(l10n.startupTryAgain)),
            ],
          ),
        ),
      ),
    );
  }
}
