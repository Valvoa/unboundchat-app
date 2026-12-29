// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/open_rail/kit/big_code.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/wait_indicator.dart';
import '../../../settings/presentation/widgets/settings_card.dart';

/// A subscription sign-in that the user finishes in their browser.
///
/// Device-code providers show the code to enter ([code]); providers that hand
/// a code back instead ask for it ([onSubmitCode]). Either way the page opens
/// from one primary button; a device code then waits visibly for Hermes.
class ModelSignInCard extends StatefulWidget {
  const ModelSignInCard({
    required this.provider,
    required this.onOpenPage,
    this.code,
    this.onCopyCode,
    this.onSubmitCode,
    this.expiresInMinutes,
    this.expired = false,
    super.key,
  }) : assert((code == null) != (onSubmitCode == null));

  final String provider;
  final VoidCallback onOpenPage;
  final String? code;
  final VoidCallback? onCopyCode;
  final ValueChanged<String>? onSubmitCode;
  final int? expiresInMinutes;
  final bool expired;

  @override
  State<ModelSignInCard> createState() => _ModelSignInCardState();
}

class _ModelSignInCardState extends State<ModelSignInCard> {
  final _pasted = TextEditingController();

  @override
  void dispose() {
    _pasted.clear();
    _pasted.dispose();
    super.dispose();
  }

  void _submit() {
    final value = _pasted.text.trim();
    _pasted.clear();
    if (value.isNotEmpty) widget.onSubmitCode!(value);
  }

  @override
  Widget build(BuildContext context) {
    final l = AppLocalizations.of(context)!;
    final c = context.chroma;
    final code = widget.code;
    return SettingsCard(
      children: [
        Padding(
          key: const ValueKey('model-sign-in'),
          padding: const EdgeInsets.all(AppSpacing.l),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Semantics(
                header: true,
                child: Text(
                  l.modelSignInTitle(widget.provider),
                  style: AppTypography.rowTitle.copyWith(color: c.textPrimary),
                ),
              ),
              const SizedBox(height: AppSpacing.xs),
              Text(
                code != null ? l.modelSignInCodeHelp : l.modelSignInPasteHelp,
                style: AppTypography.supporting.copyWith(
                  color: c.textSecondary,
                ),
              ),
              const SizedBox(height: AppSpacing.m),
              if (code != null) ...[
                BigCode(code: code),
                const SizedBox(height: AppSpacing.m),
              ],
              CtaButton(
                key: const ValueKey('model-sign-in-open'),
                label: widget.expired
                    ? l.modelSignInNewCode
                    : l.modelSignInOpen,
                icon: AppIcons.openInNew,
                onPressed: widget.onOpenPage,
              ),
              if (code != null && widget.onCopyCode != null)
                Padding(
                  padding: const EdgeInsets.only(top: AppSpacing.xs),
                  child: Center(
                    child: TextButton.icon(
                      key: const ValueKey('model-sign-in-copy'),
                      style: const ButtonStyle(
                        visualDensity: VisualDensity.standard,
                      ),
                      onPressed: widget.onCopyCode,
                      icon: const Icon(AppIcons.copy, size: 16),
                      label: Text(l.modelSignInCopyCode),
                    ),
                  ),
                ),
              if (code == null) ...[
                const SizedBox(height: AppSpacing.m),
                TextField(
                  key: const ValueKey('model-sign-in-code'),
                  controller: _pasted,
                  decoration: InputDecoration(
                    labelText: l.modelSignInPasteLabel,
                  ),
                  autocorrect: false,
                  enableSuggestions: false,
                  enableIMEPersonalizedLearning: false,
                  textDirection: TextDirection.ltr,
                  style: AppTypography.mono.copyWith(color: c.textPrimary),
                  onSubmitted: (_) => _submit(),
                ),
                const SizedBox(height: AppSpacing.m),
                CtaButton(
                  key: const ValueKey('model-sign-in-submit'),
                  label: l.continueButton,
                  variant: CtaVariant.secondary,
                  onPressed: _submit,
                ),
              ],
              if (code != null) ...[
                const SizedBox(height: AppSpacing.m),
                Semantics(
                  liveRegion: true,
                  child: Row(
                    children: [
                      const PixelHopIndicator(scale: .6),
                      const SizedBox(width: AppSpacing.s),
                      Expanded(
                        child: Text(
                          l.modelSignInWaiting,
                          style: AppTypography.supporting.copyWith(
                            color: c.textSecondary,
                          ),
                        ),
                      ),
                      if (widget.expiresInMinutes case final minutes?)
                        Text(
                          l.modelSignInExpires(minutes),
                          style: AppTypography.note.copyWith(
                            color: c.textTertiary,
                          ),
                        ),
                    ],
                  ),
                ),
              ],
            ],
          ),
        ),
      ],
    );
  }
}
