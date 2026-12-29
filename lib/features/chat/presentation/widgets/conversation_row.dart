// SPDX-License-Identifier: MIT
import '../../../hermes/presentation/widgets/hermes_source_mark.dart';
import '../../../hermes/presentation/widgets/hermes_source_platform.dart';
import '../../../hermes/hermes_conversation_previews.dart';
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/platform_ui.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/database/database.dart';
import '../../../../core/database/tables.dart' show ConversationKind;
import '../../../../core/utils/haptic_helper.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/kit/swipe_row.dart';
import '../helpers/conversation_time_formatter.dart';
import '../providers/chat_providers.dart';
import '../providers/conversation_activity_providers.dart';
import '../providers/conversation_unread_providers.dart';
import 'conversation_actions.dart';
import 'conversation_agent_badge.dart';
import 'conversation_icon.dart';

/// A single row in the conversations list: icon + unread dot + title +
/// preview + bookmark/timestamp meta. Wraps a [Dismissible] for
/// swipe-to-delete and forwards long-press / right-click to the supplied
/// [onContextMenu] callback so the parent can decide which menu items to
/// render.
class ConversationRow extends ConsumerWidget {
  final Conversation conversation;
  final VoidCallback onTap;
  final void Function(Offset position) onContextMenu;
  final Future<bool> Function() onDelete;
  final Future<void> Function()? onBookmark;

  /// Null outside lists that support selection; otherwise the selected state.
  final bool? selected;

  /// When non-null, long press calls this instead of opening the context menu.
  final VoidCallback? onLongPress;

  const ConversationRow({
    super.key,
    required this.conversation,
    required this.onTap,
    required this.onContextMenu,
    required this.onDelete,
    this.onBookmark,
    this.selected,
    this.onLongPress,
  });

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final title = conversation.title.isNotEmpty
        ? conversation.title
        : l10n.untitled;
    final isHermes = conversation.kind == ConversationKind.hermesRelay;
    final preview = isHermes
        ? ref
              .watch(hermesConversationPreviewsProvider)
              .whenData((previews) => previews[conversation.id])
        : ref.watch(lastMessagePreviewProvider(conversation.id));
    final source = isHermes
        ? (ref
              .watch(hermesConversationImportedSourcesProvider)
              .value?[conversation.id])
        : null;
    final semanticTitle = source == null
        ? title
        : '$title, ${l10n.hermesImportedFrom(HermesSourcePlatform.label(l10n, source))}';
    final hasUnread = watchConversationHasUnread(ref, conversation);
    final activityAt = watchConversationActivityAt(ref, conversation);
    final now = ref.watch(chatNowProvider);

    return SwipeRow(
      key: Key('conversation_${conversation.id}'),
      startAction: SwipeAction(
        icon: AppIcons.delete,
        label: l10n.delete,
        tone: context.chroma.danger,
        toneContainer: context.chroma.dangerContainer,
        onTriggered: () async {
          final details = isHermes
              ? await agentDeleteDetails(context, ref, conversation.id, l10n)
              : null;
          if (!context.mounted || (isHermes && details == null)) return;
          final confirmed = await confirmDeleteConversation(
            context,
            l10n,
            kind: conversation.kind,
            agentName: details?.agent,
            lastWithoutNew: details?.lastWithoutNew ?? false,
          );
          if (confirmed && context.mounted) await onDelete();
        },
      ),
      endAction: onBookmark == null
          ? null
          : SwipeAction(
              icon: conversation.isBookmarked
                  ? AppIcons.starFilled
                  : AppIcons.starBorder,
              armedIcon: AppIcons.starFilled,
              label: conversation.isBookmarked
                  ? l10n.removeBookmark
                  : l10n.addBookmark,
              tone: context.chroma.warning,
              toneContainer: context.chroma.warningContainer,
              onTriggered: onBookmark!,
            ),
      child: RawGestureDetector(
        gestures: PlatformUI.isMobile
            ? {
                LongPressGestureRecognizer:
                    GestureRecognizerFactoryWithHandlers<
                      LongPressGestureRecognizer
                    >(
                      () => LongPressGestureRecognizer(
                        duration: AppMotionFx.longPress,
                      ),
                      (recognizer) => recognizer.onLongPressStart = (details) {
                        HapticHelper.medium();
                        if (onLongPress case final callback?) {
                          callback();
                        } else {
                          onContextMenu(details.globalPosition);
                        }
                      },
                    ),
              }
            : const {},
        child: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onLongPress: PlatformUI.isDesktop ? onLongPress : null,
          onSecondaryTapUp: PlatformUI.isDesktop
              ? (d) => onContextMenu(d.globalPosition)
              : null,
          child: _SelectionTint(
            selected: selected == true,
            child: Interactive(
              style: InteractiveStyle.row,
              rowSelected: selected == true,
              onTap: onTap,
              semanticSelected: selected,
              semanticLabel: hasUnread
                  ? '$semanticTitle, ${l10n.hermesUnreadDivider}'
                  : semanticTitle,
              child: _buildContent(
                context,
                title,
                isHermes,
                source,
                hasUnread,
                preview.value,
                activityAt,
                now,
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildContent(
    BuildContext context,
    String title,
    bool isHermes,
    String? source,
    bool hasUnread,
    String? preview,
    DateTime activityAt,
    DateTime now,
  ) {
    return Row(
      children: [
        Stack(
          clipBehavior: Clip.none,
          children: [
            ConversationIconTile(raw: conversation.emoji),
            if (source != null)
              PositionedDirectional(
                end: -4,
                bottom: -4,
                child: HermesSourceMark(platform: source),
              ),
            if (hasUnread)
              PositionedDirectional(
                end: -3,
                top: -3,
                child: Container(
                  width: 10,
                  height: 10,
                  decoration: BoxDecoration(
                    color: context.chroma.accent,
                    shape: BoxShape.circle,
                    border: Border.all(color: context.chroma.canvas, width: 2),
                  ),
                ),
              ),
          ],
        ),
        const SizedBox(width: AppSpacing.m),
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisAlignment: MainAxisAlignment.center,
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: AppTypography.rowTitle.copyWith(
                        fontWeight: hasUnread
                            ? FontWeight.w700
                            : FontWeight.w600,
                        color: context.chroma.textPrimary,
                      ),
                    ),
                  ),
                  if (!isHermes && conversation.isAgentic) ...[
                    const SizedBox(width: 6),
                    const ConversationAgentBadge(),
                  ],
                ],
              ),
              if (preview != null) ...[
                const SizedBox(height: 2),
                Text(
                  preview,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    fontFamily: AppTypography.fontFamily,
                    fontSize: 12.5,
                    color: context.chroma.textTertiary,
                    height: 1.3,
                  ),
                ),
              ],
            ],
          ),
        ),
        const SizedBox(width: AppSpacing.s),
        _ConversationMeta(
          conversation: conversation,
          activityAt: activityAt,
          now: now,
        ),
      ],
    );
  }
}

class _SelectionTint extends StatelessWidget {
  const _SelectionTint({required this.selected, required this.child});

  final bool selected;
  final Widget child;

  @override
  Widget build(BuildContext context) => selected
      ? ColoredBox(color: context.chroma.accentContainer, child: child)
      : child;
}

class _ConversationMeta extends StatelessWidget {
  final Conversation conversation;

  /// When the chat last had activity: the list's order, not `updatedAt`.
  final DateTime activityAt;
  final DateTime now;

  const _ConversationMeta({
    required this.conversation,
    required this.activityAt,
    required this.now,
  });

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.end,
      mainAxisAlignment: MainAxisAlignment.start,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (conversation.isBookmarked)
          Icon(AppIcons.starFilled, size: 10, color: context.chroma.warning),
        if (conversation.isBookmarked) const SizedBox(height: 4),
        Text(
          formatRelativeConversationTime(
            activityAt,
            now,
            locale: Localizations.localeOf(context).toLanguageTag(),
          ),
          style: AppTypography.metaMono.copyWith(
            color: context.chroma.textSecondary,
          ),
        ),
      ],
    );
  }
}
