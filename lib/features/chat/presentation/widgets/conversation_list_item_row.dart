// SPDX-License-Identifier: MIT
import '../../../hermes/presentation/widgets/hermes_source_mark.dart';
import '../../../hermes/presentation/widgets/hermes_source_platform.dart';
import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/motion.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/kit/swipe_row.dart';
import '../../domain/conversation_list_item.dart';
import '../helpers/conversation_time_formatter.dart';

String conversationAvailabilityLabel(
  AppLocalizations l10n,
  ConversationListAvailability availability,
) => switch (availability) {
  ConversationListAvailability.available => l10n.enginePickerAvailable,
  ConversationListAvailability.unavailable => l10n.syncOffline,
  ConversationListAvailability.missing => l10n.enginePickerUnavailable,
  ConversationListAvailability.unknown => l10n.unknown,
};

/// The 1.5.170 compact composition, fed by the unified saved-row projection.
class ConversationListItemRow extends StatelessWidget {
  const ConversationListItemRow({
    super.key,
    required this.item,
    required this.now,
    required this.onTap,
    required this.onActions,
    required this.onDelete,
    this.onBookmark,
    this.onContextMenu,
    this.dense = false,
    this.selected = false,
    this.bookmarked = false,
    this.pendingMutation,
    this.allowPendingDelete = false,
    this.mutationStatus,
    this.leading,
    this.agentBadge,
    this.importedSource,
    this.displayTitle,
    this.familySemantic,
  });
  final ConversationListItem item;
  final DateTime now;
  final VoidCallback onTap;
  final VoidCallback onActions;
  final ValueChanged<Offset>? onContextMenu;
  final Future<void> Function() onDelete;
  final Future<void> Function()? onBookmark;
  final bool dense;
  final bool selected;
  final bool bookmarked;
  final ConversationListPendingMutation? pendingMutation;

  /// Saved remote work cannot take away the existing local Delete action.
  final bool allowPendingDelete;
  final String? mutationStatus;
  final Widget? leading;
  final Widget? agentBadge;
  final String? importedSource;

  /// Replaces the saved title on screen and for screen readers.
  final String? displayTitle;

  /// Where the row sits among agent threads, read right after the title.
  final String? familySemantic;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final mutation = pendingMutation ?? item.pendingMutation;
    final pending =
        mutationStatus ??
        switch (mutation) {
          ConversationListPendingMutation.delete =>
            l10n.conversationListDeleting,
          ConversationListPendingMutation.rename =>
            l10n.conversationListRenaming,
          null => null,
        };
    final status =
        pending ??
        (item.availability != ConversationListAvailability.available
            ? conversationAvailabilityLabel(l10n, item.availability)
            : null);
    final title =
        displayTitle ?? (item.title.isEmpty ? l10n.untitled : item.title);
    // The label stays on the owner of tap, long press and custom swipe actions.
    return Semantics(
      excludeSemantics: true,
      liveRegion: pending != null,
      label: [
        title,
        ?familySemantic,
        if (importedSource != null)
          l10n.hermesImportedFrom(
            HermesSourcePlatform.label(l10n, importedSource!),
          ),
        if (item.unread) l10n.hermesUnreadDivider,
        ?status,
      ].join(', '),
      customSemanticsActions: {
        if (mutation == null || allowPendingDelete)
          CustomSemanticsAction(label: l10n.delete): () => onDelete(),
        if (mutation == null) ...{
          if (onBookmark != null)
            CustomSemanticsAction(
              label: bookmarked ? l10n.removeBookmark : l10n.addBookmark,
            ): () =>
                onBookmark!(),
        },
      },
      button: true,
      onTap: onTap,
      onLongPress: mutation == null || allowPendingDelete ? onActions : null,
      enabled: true,
      selected: selected,
      child: SwipeRow(
        startAction: mutation != null && !allowPendingDelete
            ? null
            : SwipeAction(
                icon: AppIcons.delete,
                label: l10n.delete,
                tone: context.chroma.danger,
                toneContainer: context.chroma.dangerContainer,
                onTriggered: onDelete,
              ),
        endAction: mutation != null || onBookmark == null
            ? null
            : SwipeAction(
                icon: bookmarked ? AppIcons.starFilled : AppIcons.starBorder,
                armedIcon: AppIcons.starFilled,
                label: bookmarked ? l10n.removeBookmark : l10n.addBookmark,
                tone: context.chroma.warning,
                toneContainer: context.chroma.warningContainer,
                onTriggered: onBookmark!,
              ),
        child: GestureDetector(
          excludeFromSemantics: true,
          onLongPressStart: mutation == null || allowPendingDelete
              ? (details) {
                  if (onContextMenu case final show?) {
                    show(details.globalPosition);
                  } else {
                    onActions();
                  }
                }
              : null,
          onSecondaryTapUp: mutation == null || allowPendingDelete
              ? (details) {
                  if (onContextMenu case final show?) {
                    show(details.globalPosition);
                  } else {
                    onActions();
                  }
                }
              : null,
          child: Interactive(
            style: InteractiveStyle.row,
            padding: dense
                ? const EdgeInsetsDirectional.fromSTEB(12, 9, 12, 9)
                : null,
            active: dense && selected,
            onTap: onTap,
            builder: (context, state, _) => Row(
              children: [
                if (leading != null) ...[
                  _RowLeading(
                    leading: leading!,
                    dense: dense,
                    hovered: state.hovered,
                    importedSource: importedSource,
                    unreadDot: item.unread && !selected,
                  ),
                  SizedBox(width: dense ? 10 : AppSpacing.m),
                ],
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
                              style:
                                  (dense
                                          ? AppTypography.rowTitleDense
                                          : AppTypography.rowTitle)
                                      .copyWith(
                                        color: context.chroma.textPrimary,
                                        fontWeight: item.unread
                                            ? FontWeight.w700
                                            : FontWeight.w600,
                                      ),
                            ),
                          ),
                          if (agentBadge != null) ...[
                            SizedBox(width: dense ? 5 : 6),
                            agentBadge!,
                          ],
                        ],
                      ),
                      if (item.preview != null) ...[
                        const SizedBox(height: 2),
                        Text(
                          item.preview!,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: AppTypography.rowTitle.copyWith(
                            fontSize: dense ? 11.5 : 12.5,
                            fontWeight: FontWeight.w400,
                            color: context.chroma.textTertiary,
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
                if (status != null) ...[
                  const SizedBox(width: AppSpacing.xs),
                  Icon(
                    pending != null ? AppIcons.history : AppIcons.infoOutline,
                    size: 14,
                    color: pending != null
                        ? context.chroma.warning
                        : context.chroma.textTertiary,
                  ),
                ],
                SizedBox(width: dense ? 6 : AppSpacing.s),
                Column(
                  crossAxisAlignment: CrossAxisAlignment.end,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (bookmarked)
                      Icon(
                        AppIcons.starFilled,
                        size: dense ? 11 : 10,
                        color: context.chroma.warning,
                      ),
                    if (bookmarked) const SizedBox(height: AppSpacing.xs),
                    Text(
                      formatRelativeConversationTime(
                        item.activityAt,
                        now,
                        locale: Localizations.localeOf(context).toLanguageTag(),
                      ),
                      style: AppTypography.metaMono.copyWith(
                        fontSize: dense ? 10.5 : null,
                        color: context.chroma.textSecondary,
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
}

class _RowLeading extends StatelessWidget {
  const _RowLeading({
    required this.leading,
    required this.dense,
    required this.hovered,
    required this.importedSource,
    required this.unreadDot,
  });
  final Widget leading;
  final bool dense;
  final bool hovered;
  final String? importedSource;
  final bool unreadDot;

  @override
  Widget build(BuildContext context) => Stack(
    clipBehavior: Clip.none,
    children: [
      if (dense)
        AnimatedRotation(
          duration: AppMotion.accessible(context, AppMotion.slow),
          curve: AppMotion.easeSpring,
          turns: hovered ? -5 / 360 : 0,
          child: leading,
        )
      else
        leading,
      if (importedSource != null)
        PositionedDirectional(
          end: -4,
          bottom: -4,
          child: HermesSourceMark(platform: importedSource!),
        ),
      if (unreadDot)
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
  );
}
