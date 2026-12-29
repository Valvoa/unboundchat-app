// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:intl/intl.dart' show DateFormat;
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../domain/conversation_families.dart';
import '../providers/conversation_family_providers.dart';

/// "Thread · Mon, Nov 17": the short weekday and date of [createdAt] in the
/// app locale. Never a time of day or a guess at why the thread exists.
String conversationThreadDateTitle(BuildContext context, DateTime createdAt) {
  final tag = Localizations.localeOf(context).toLanguageTag();
  final locale = tag == 'zh-Hant' || tag == 'zh-TW'
      ? 'zh_TW'
      : tag.replaceAll('-', '_');
  return AppLocalizations.of(context)!.conversationListThreadDateTitle(
    DateFormat.MMMEd(locale).format(createdAt.toLocal()),
  );
}

/// The thread glyph, mirrored for right-to-left text.
class ConversationThreadGlyph extends StatelessWidget {
  const ConversationThreadGlyph({super.key, this.size = 16});
  final double size;

  @override
  Widget build(BuildContext context) => Transform.flip(
    flipX: Directionality.of(context) == TextDirection.rtl,
    child: Icon(
      AppIcons.threadReply,
      size: size,
      color: context.chroma.textTertiary,
    ),
  );
}

/// Leading box of a grouped thread row: the same size as a chat's icon tile,
/// so row height, title alignment and the unread dot match the parent.
class ConversationThreadLeading extends StatelessWidget {
  const ConversationThreadLeading({super.key, this.dense = false});
  final bool dense;

  @override
  Widget build(BuildContext context) => SizedBox.square(
    dimension: dense ? 32 : 40,
    child: const Center(child: ConversationThreadGlyph()),
  );
}

/// The marker on a thread row shown outside its family.
class ConversationThreadMarker extends StatelessWidget {
  const ConversationThreadMarker({super.key});

  @override
  Widget build(BuildContext context) => Tooltip(
    message: AppLocalizations.of(context)!.conversationListThreadMarker,
    child: const ConversationThreadGlyph(size: 14),
  );
}

/// Shows or hides the older threads of one family. No swipe, no menu.
class ConversationEarlierThreadsRow extends ConsumerWidget {
  const ConversationEarlierThreadsRow({
    super.key,
    required this.entry,
    this.dense = false,
  });
  final ConversationListEarlierThreads entry;
  final bool dense;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final parentTitle = entry.parent.title.trim().isEmpty
        ? l10n.untitled
        : entry.parent.title;
    final label = entry.expanded
        ? l10n.conversationListEarlierThreadsHide
        : l10n.conversationListEarlierThreadsShow(entry.hiddenCount);
    void toggle() => ref
        .read(conversationFamilyExpansionProvider.notifier)
        .toggle(entry.parent.localConversationId);
    // The chat rows' insets; the content fills the rest of a 44 px target.
    final vertical = dense ? 9.0 : 12.0;
    return Semantics(
      excludeSemantics: true,
      button: true,
      expanded: entry.expanded,
      label: label,
      onTap: toggle,
      onTapHint: l10n.conversationListEarlierThreadsHint(parentTitle),
      child: Interactive(
        style: InteractiveStyle.row,
        padding: EdgeInsetsDirectional.symmetric(
          horizontal: dense ? 12 : 16,
          vertical: vertical,
        ),
        onTap: toggle,
        child: ConstrainedBox(
          constraints: BoxConstraints(
            minHeight: AppLayout.hitTarget - 2 * vertical,
          ),
          child: Row(
            children: [
              SizedBox(
                width: dense ? 32 : 40,
                child: Center(
                  child: Icon(
                    entry.expanded ? AppIcons.expandLess : AppIcons.expandMore,
                    size: 16,
                    color: context.chroma.textTertiary,
                  ),
                ),
              ),
              SizedBox(width: dense ? 10 : AppSpacing.m),
              Expanded(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: AppTypography.rowTitle.copyWith(
                    fontSize: dense ? 11.5 : 12.5,
                    fontWeight: FontWeight.w400,
                    color: context.chroma.textSecondary,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
