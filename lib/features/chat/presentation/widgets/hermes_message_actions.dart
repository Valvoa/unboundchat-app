// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:share_plus/share_plus.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/widgets/app_feedback.dart';
import '../../data/providers/chat_utility_providers.dart';
import '../../domain/ui_blocks/ui_blocks_plain_text.dart';

/// Anchor rect for the iPad share popover, or a safe fallback.
///
/// A detached or not-yet-laid-out render object must never turn a share into
/// an error toast: share_plus treats a degenerate rect as "no anchor". Taking
/// the render object and the view size as values (not a [BuildContext]) is
/// what makes this testable without a live element.
Rect hermesShareOriginRect(RenderObject? object, Size? viewSize) {
  if (object is RenderBox && object.attached && object.hasSize) {
    return object.localToGlobal(Offset.zero) & object.size;
  }
  if (viewSize == null) return Rect.zero;
  return Rect.fromCenter(
    center: Offset(viewSize.width / 2, viewSize.height / 2),
    width: 1,
    height: 1,
  );
}

/// The ordinary message action style, without API generation or model tools.
///
/// The artwork is the ordinary chat's quiet action chip
/// (`InteractiveStyle.action` in `bubbles/message_actions.dart`): transparent
/// at rest, secondary foreground, 14 px icon, compact label, small radius.
/// Hermes used to draw three fully padded `TextButton.icon`s here, which read
/// as a toolbar under every single message.
///
/// It stays a [TextButton] to preserve its existing Material focus and keyboard
/// behavior for Reply, Copy and Share.
/// The touch target comes from [MaterialTapTargetSize.padded], which grows the
/// HIT box to 48 without painting anything bigger, so the chip a finger hits
/// and the chip a mouse hits look identical.
class HermesMessageActions extends ConsumerWidget {
  /// Matches the shared action chip's padding and icon size.
  static const double _chipPaddingX = AppSpacing.s;
  static const double _chipPaddingY = 6;
  static const double _chipIconSize = 14;

  const HermesMessageActions({
    super.key,
    required this.messageId,
    required this.text,
    this.onReply,
    this.isUser = false,
  });
  final int messageId;
  final String text;
  final bool isUser;
  final VoidCallback? onReply;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final readable = isUser
        ? text
        : uiBlocksToPlainText(
            text,
            style: UiPlainTextStyle.plain,
            prosLabel: l10n.uiBlockPros,
            consLabel: l10n.uiBlockCons,
          );
    Future<void> copy() async {
      try {
        await ref.read(chatClipboardControllerProvider).copyPlainText(readable);
        if (context.mounted) {
          AppFeedback.success(
            context,
            l10n.copiedToClipboard,
            placement: ToastPlacement.aboveComposer,
          );
        }
      } catch (error) {
        if (context.mounted) AppFeedback.error(context, l10n.unknownError);
      }
    }

    Future<void> share() async {
      try {
        await SharePlus.instance.share(
          ShareParams(
            text: readable,
            sharePositionOrigin: hermesShareOriginRect(
              context.findRenderObject(),
              MediaQuery.maybeSizeOf(context),
            ),
          ),
        );
      } catch (error) {
        if (context.mounted) AppFeedback.error(context, l10n.unknownError);
      }
    }

    final chroma = context.chroma;
    // A finger needs a 48 px target; a pointer does not, and on desktop the
    // extra invisible padding would space the row out for nothing.
    final touch = !PlatformUI.isDesktop;
    Widget action(
      IconData icon,
      String label,
      VoidCallback callback, {
      Key? key,
    }) => TextButton.icon(
      key: key,
      style: TextButton.styleFrom(
        foregroundColor: chroma.textSecondary,
        backgroundColor: Colors.transparent,
        overlayColor: chroma.accentInk,
        minimumSize: Size.zero,
        tapTargetSize: touch
            ? MaterialTapTargetSize.padded
            : MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
        iconSize: _chipIconSize,
        shape: RoundedRectangleBorder(borderRadius: AppRadius.rS),
        padding: const EdgeInsets.symmetric(
          horizontal: _chipPaddingX,
          vertical: _chipPaddingY,
        ),
        textStyle: AppTypography.compactLabel,
      ),
      onPressed: callback,
      icon: Icon(icon, size: _chipIconSize),
      label: Text(label),
    );
    return Padding(
      padding: const EdgeInsets.only(top: AppSpacing.s),
      child: Wrap(
        spacing: AppSpacing.xs,
        runSpacing: AppSpacing.xs,
        children: [
          if (onReply != null)
            action(
              AppIcons.arrowBack,
              l10n.hermesReplyAction,
              onReply!,
              key: ValueKey('hermes-reply-$messageId'),
            ),
          if (text.isNotEmpty) ...[
            action(
              AppIcons.copy,
              l10n.copy,
              copy,
              key: ValueKey('hermes-copy-$messageId'),
            ),
            action(
              AppIcons.share,
              l10n.share,
              share,
              key: ValueKey('hermes-share-text-$messageId'),
            ),
          ],
        ],
      ),
    );
  }
}
