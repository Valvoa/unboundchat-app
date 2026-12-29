// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/database/database.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/widgets/open_rail/animated_ub_logo.dart';
import '../../../../shared/widgets/open_rail/rail_indicator.dart';
import '../providers/chat_providers.dart';
import '../providers/conversation_list_ports.dart';
import '../widgets/conversation_icon.dart';
import 'sidebar_toggle.dart';

/// The desktop sidebar in its narrow form.
class ChatSidebarRail extends ConsumerWidget {
  const ChatSidebarRail({
    super.key,
    required this.selectedConversationId,
    required this.onSelectConversation,
    required this.onNewChat,
    required this.onOpenSearch,
    required this.onOpenSettings,
    required this.onExpand,
    this.expandFocusNode,
  });

  final int? selectedConversationId;
  final ValueChanged<int> onSelectConversation;
  final VoidCallback onNewChat;
  final VoidCallback onOpenSearch;
  final VoidCallback onOpenSettings;
  final VoidCallback onExpand;
  final FocusNode? expandFocusNode;

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    // The visible projection owns eligibility and activity order. Metadata is
    // only for the saved icon; never take nine before applying visibility.
    final metadata = {
      for (final c
          in ref.watch(conversationsProvider).value ?? <Conversation>[])
        c.id: c,
    };
    final recent = [
      for (final item in visibleConversationItems(
        ref.watch(visibleConversationListViewProvider).value ?? const [],
      ).take(9))
        ?metadata[item.localConversationId],
    ];
    return DecoratedBox(
      decoration: BoxDecoration(
        color: context.chroma.chrome,
        border: BorderDirectional(
          end: BorderSide(color: context.chroma.borderSubtle),
        ),
      ),
      child: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 12, bottom: 10),
              child: AnimatedUbLogo(
                dimension: 32,
                intro: true,
                introOnceKey: 'sidebar-header',
                interactive: true,
                semanticLabel: l10n.appTitle,
              ),
            ),
            _divider(context),
            _button(
              context,
              l10n.newChat,
              AppIcons.add,
              onNewChat,
              active: true,
            ),
            _button(context, l10n.search, AppIcons.search, onOpenSearch),
            _divider(context),
            Expanded(
              child: ListView.builder(
                itemCount: recent.length,
                itemBuilder: (context, index) =>
                    _conversation(context, recent[index], l10n.untitled),
              ),
            ),
            SidebarToggle(
              expanded: false,
              onTap: onExpand,
              focusNode: expandFocusNode,
              compactFace: true,
            ),
            _button(
              context,
              l10n.settings,
              AppIcons.settingsOutlined,
              onOpenSettings,
            ),
          ],
        ),
      ),
    );
  }

  Widget _divider(BuildContext context) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: SizedBox(
      width: 24,
      child: Divider(height: 1, color: context.chroma.borderSubtle),
    ),
  );

  Widget _button(
    BuildContext context,
    String label,
    IconData icon,
    VoidCallback onTap, {
    bool active = false,
  }) => Tooltip(
    message: label,
    excludeFromSemantics: true,
    child: Interactive(
      style: InteractiveStyle.iconGhost,
      active: active,
      onTap: onTap,
      semanticLabel: label,
      child: SizedBox.square(
        dimension: 44,
        child: Center(child: Icon(icon, size: 20)),
      ),
    ),
  );

  Widget _conversation(
    BuildContext context,
    Conversation conversation,
    String untitled,
  ) {
    final selected = conversation.id == selectedConversationId;
    final title = conversation.title.isEmpty ? untitled : conversation.title;
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3),
      child: Tooltip(
        message: title,
        excludeFromSemantics: true,
        child: Stack(
          alignment: AlignmentDirectional.center,
          children: [
            Interactive(
              style: InteractiveStyle.iconGhost,
              active: selected,
              semanticSelected: selected,
              onTap: () => onSelectConversation(conversation.id),
              semanticLabel: title,
              child: SizedBox(
                width: 64,
                height: 44,
                child: Center(
                  child: ConversationIconTile(
                    raw: conversation.emoji,
                    size: 36,
                  ),
                ),
              ),
            ),
            RailIndicator(active: selected, spark: selected),
          ],
        ),
      ),
    );
  }
}
