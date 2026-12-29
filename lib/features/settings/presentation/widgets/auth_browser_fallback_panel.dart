// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../data/providers/auth_browser_fallback_controller.dart'
    show SettingsBrowserCopyResult;

/// Waiting state for a live Google sign-in whose browser open is unverified.
class AuthBrowserFallbackPanel extends StatefulWidget {
  const AuthBrowserFallbackPanel({
    super.key,
    required this.unconfirmed,
    this.finishing = false,
    required this.onCopy,
    required this.onCancel,
  });

  final bool unconfirmed;
  final bool finishing;
  final Future<SettingsBrowserCopyResult> Function() onCopy;
  final VoidCallback onCancel;

  @override
  State<AuthBrowserFallbackPanel> createState() =>
      _AuthBrowserFallbackPanelState();
}

class _AuthBrowserFallbackPanelState extends State<AuthBrowserFallbackPanel> {
  final _copyFocus = FocusNode(debugLabel: 'Copy sign-in link');

  @override
  void initState() {
    super.initState();
    if (!widget.finishing) _copyFocus.requestFocus();
  }

  @override
  void dispose() {
    _copyFocus.dispose();
    super.dispose();
  }

  Future<void> _copy() async {
    final copied = await widget.onCopy();
    if (!mounted || copied == SettingsBrowserCopyResult.notLive) return;
    final l10n = AppLocalizations.of(context)!;
    if (copied == SettingsBrowserCopyResult.copied) {
      AppFeedback.success(context, l10n.authBrowserFallbackLinkCopied);
    } else {
      AppFeedback.error(context, l10n.authBrowserFallbackCopyFailed);
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final chroma = context.chroma;
    final unconfirmed = widget.unconfirmed;
    final supporting = AppTypography.supporting.copyWith(
      color: chroma.textSecondary,
    );
    return Semantics(
      container: true,
      liveRegion: true,
      label: widget.finishing ? l10n.authBrowserFallbackFinishing : null,
      child: DecoratedBox(
        decoration: BoxDecoration(
          color: chroma.surface,
          borderRadius: AppRadius.rM,
          border: Border.all(color: chroma.borderSubtle),
        ),
        child: Padding(
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  ExcludeSemantics(
                    child: Icon(
                      unconfirmed ? AppIcons.infoOutline : AppIcons.warning,
                      size: 18,
                      color: unconfirmed ? chroma.textTertiary : chroma.warning,
                    ),
                  ),
                  const SizedBox(width: AppSpacing.s),
                  Expanded(
                    child: Text(
                      unconfirmed
                          ? l10n.authBrowserFallbackUnconfirmedTitle
                          : l10n.authBrowserFallbackRefusedTitle,
                      style: AppTypography.settingsTitle.copyWith(
                        color: chroma.textPrimary,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                unconfirmed
                    ? l10n.authBrowserFallbackUnconfirmedBody
                    : l10n.authBrowserFallbackRefusedBody,
                style: supporting,
              ),
              if (!widget.finishing) ...[
                const SizedBox(height: AppSpacing.m),
                SizedBox(
                  width: double.infinity,
                  child: CtaButton(
                    variant: CtaVariant.primary,
                    icon: AppIcons.copy,
                    label: l10n.authBrowserFallbackCopyLink,
                    onPressed: _copy,
                    focusNode: _copyFocus,
                  ),
                ),
                const SizedBox(height: AppSpacing.s),
                Text(
                  l10n.authBrowserFallbackOnlyHere,
                  style: AppTypography.note.copyWith(
                    color: chroma.textTertiary,
                  ),
                ),
              ],
              const SizedBox(height: AppSpacing.m),
              Row(
                children: [
                  const PixelHopIndicator(),
                  const SizedBox(width: AppSpacing.s),
                  Flexible(
                    flex: 3,
                    fit: FlexFit.tight,
                    child: ExcludeSemantics(
                      excluding: widget.finishing,
                      child: Text(
                        widget.finishing
                            ? l10n.authBrowserFallbackFinishing
                            : l10n.authBrowserFallbackWaiting,
                        style: supporting,
                      ),
                    ),
                  ),
                  if (!widget.finishing) ...[
                    const Spacer(),
                    Flexible(
                      flex: 2,
                      fit: FlexFit.tight,
                      child: Align(
                        alignment: AlignmentDirectional.centerEnd,
                        child: TextButton(
                          onPressed: widget.onCancel,
                          child: Text(
                            l10n.cancel,
                            semanticsLabel:
                                l10n.authBrowserFallbackCancelSemantics,
                          ),
                        ),
                      ),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
