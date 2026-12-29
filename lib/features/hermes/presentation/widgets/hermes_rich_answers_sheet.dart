// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../../../shared/widgets/open_rail/kit/cta_button.dart';
import '../../../../shared/widgets/open_rail/kit/sheet_header.dart';
import '../../../../shared/widgets/open_rail/open_corner.dart';
import '../../../chat/presentation/widgets/hermes_message_actions.dart'
    show hermesShareOriginRect;
import '../../../settings/presentation/widgets/dialog_primitives.dart';
import '../../hermes_relay_hint_config.dart';

/// Opens the profile setup guide using the shared phone/desktop sheet shell.
Future<void> showHermesRichAnswersSheet(BuildContext context) =>
    showAppSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      builder: (_) => const HermesRichAnswersSheet(),
    );

/// Copyable server setup, independent of gateway availability or account state.
class HermesRichAnswersSheet extends StatefulWidget {
  const HermesRichAnswersSheet({super.key});

  @override
  State<HermesRichAnswersSheet> createState() => _HermesRichAnswersSheetState();
}

class _HermesRichAnswersSheetState extends State<HermesRichAnswersSheet> {
  final _snippet = hermesRelayHintConfigSnippet();
  bool _expanded = false;
  String? _feedbackMessage;
  bool _feedbackError = false;

  Future<void> _copy() async {
    final l10n = AppLocalizations.of(context)!;
    try {
      await Clipboard.setData(ClipboardData(text: _snippet));
      if (mounted) {
        setState(() {
          _feedbackMessage = l10n.copiedToClipboard;
          _feedbackError = false;
        });
        AppFeedback.success(context, l10n.copiedToClipboard);
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _feedbackMessage = l10n.hermesCopyFailed;
          _feedbackError = true;
        });
        AppFeedback.error(context, l10n.hermesCopyFailed);
      }
    }
  }

  Future<void> _share(BuildContext buttonContext) async {
    final l10n = AppLocalizations.of(context)!;
    setState(() => _feedbackMessage = null);
    try {
      await SharePlus.instance.share(
        ShareParams(
          text: _snippet,
          sharePositionOrigin: hermesShareOriginRect(
            buttonContext.findRenderObject(),
            MediaQuery.maybeSizeOf(buttonContext),
          ),
        ),
      );
    } catch (error) {
      if (mounted) {
        setState(() {
          _feedbackMessage = l10n.unknownError;
          _feedbackError = true;
        });
        AppFeedback.error(context, l10n.unknownError);
      }
    }
  }

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final codeStyle = AppTypography.codeMono.copyWith(
      color: context.chroma.textSecondary,
      // Show the YAML literally: JetBrains Mono would draw `|-` as a ligature.
      fontFeatures: const [
        FontFeature.disable('calt'),
        FontFeature.disable('liga'),
      ],
    );
    return SingleChildScrollView(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OpenRailSheetHeader(
            title: l10n.hermesRichAnswersTitle,
            titleMaxLines: 4,
            closeLabel: l10n.close,
            onClose: () => Navigator.of(context).pop(),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.s,
              AppSpacing.l,
              AppSpacing.l,
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  l10n.hermesRichAnswersIntro,
                  style: AppTypography.controlValue,
                ),
                const SizedBox(height: AppSpacing.m),
                Text(
                  l10n.hermesRichAnswersSetup,
                  style: AppTypography.controlValue,
                ),
                const SizedBox(height: AppSpacing.l),
                // Keep the action slots stable so feedback retains focus.
                _feedbackMessage == null
                    ? const SizedBox.shrink()
                    : Padding(
                        padding: const EdgeInsets.only(bottom: AppSpacing.m),
                        child: Semantics(
                          liveRegion: true,
                          child: AppCallout(
                            tone: _feedbackError
                                ? CalloutTone.error
                                : CalloutTone.success,
                            icon: _feedbackError
                                ? AppIcons.errorOutline
                                : AppIcons.checkCircleOutline,
                            message: _feedbackMessage!,
                          ),
                        ),
                      ),
                CtaButton(
                  label: l10n.hermesRichAnswersCopy,
                  icon: AppIcons.contentCopy,
                  onPressedAsync: _copy,
                ),
                const SizedBox(height: AppSpacing.s),
                Builder(
                  builder: (buttonContext) => CtaButton(
                    label: l10n.share,
                    icon: AppIcons.share,
                    variant: CtaVariant.secondary,
                    onPressedAsync: () => _share(buttonContext),
                  ),
                ),
                const SizedBox(height: AppSpacing.m),
                TextButton.icon(
                  onPressed: () => setState(() => _expanded = !_expanded),
                  icon: Icon(
                    _expanded ? AppIcons.expandLess : AppIcons.expandMore,
                  ),
                  label: Text(
                    _expanded
                        ? l10n.hermesRichAnswersHide
                        : l10n.hermesRichAnswersShow,
                  ),
                ),
                OpenCornerBox(
                  background: context.chroma.canvas,
                  child: Padding(
                    padding: const EdgeInsets.all(AppSpacing.m),
                    child: Directionality(
                      textDirection: TextDirection.ltr,
                      child: _expanded
                          ? SelectableText(_snippet, style: codeStyle)
                          : Text(
                              _snippet.split('\n').take(4).join('\n'),
                              style: codeStyle,
                              maxLines: 5,
                              overflow: TextOverflow.ellipsis,
                            ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }
}
