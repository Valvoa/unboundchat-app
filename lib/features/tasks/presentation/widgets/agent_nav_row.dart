// SPDX-License-Identifier: MIT
import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/semantics.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:go_router/go_router.dart';

import '../../../../core/config/app_chroma.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/navigation/app_routes.dart';
import '../../../../l10n/app_localizations.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../../../chat/domain/conversation_list_item.dart';
import '../../../e2e/data/agent_profile_provider.dart';
import '../../../chat/presentation/providers/chat_engine_ports.dart';
import '../../../chat/presentation/widgets/conversations_filter_row.dart';
import '../../../chat/presentation/widgets/agent_chats_filter_widgets.dart';
import '../../../hermes/presentation/screens/hermes_management_screen.dart';
import '../../../settings/presentation/widgets/settings_row.dart';

/// Opens the exact agent's existing management card, including legacy routes.
void openAgentSettings(BuildContext context, String gatewayId) {
  Navigator.of(context).push<void>(
    platformPageRoute(
      builder: (_) => HermesManagementScreen(initialGatewayId: gatewayId),
    ),
  );
}

/// Catalog selection remains unsaved until the first Send.
void openAgentChat(BuildContext context, ChatAgentEngine agent) {
  if (agent.canCreateDraft) {
    context.pushRoute<void>(
      NewChatRoute(agentEngine: agent.engine, autofocus: true),
    );
  } else {
    openAgentSettings(context, agent.engine.gatewayId);
  }
}

String agentNavAvailability(
  AppLocalizations l10n,
  ConversationListAvailability availability,
) => switch (availability) {
  ConversationListAvailability.available => l10n.enginePickerAvailable,
  ConversationListAvailability.unavailable => l10n.syncOffline,
  ConversationListAvailability.unknown => l10n.unknown,
  ConversationListAvailability.missing => l10n.enginePickerUnavailable,
};

/// Open a fresh chat on tap, with saved chats and settings in the menu.
class AgentNavRow extends ConsumerStatefulWidget {
  const AgentNavRow({
    required this.agent,
    this.active = false,
    this.chatCount = 0,
    this.focusRequest,
    super.key,
  });

  final ChatAgentEngine agent;
  final bool active;
  final int chatCount;
  final Object? focusRequest;

  @override
  ConsumerState<AgentNavRow> createState() => _AgentNavRowState();
}

class _AgentNavRowState extends ConsumerState<AgentNavRow> {
  final _rowFocus = FocusNode(skipTraversal: true, canRequestFocus: false);

  @override
  void initState() {
    super.initState();
    _scheduleFocus();
  }

  @override
  void didUpdateWidget(AgentNavRow oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.active ||
        !identical(widget.focusRequest, oldWidget.focusRequest)) {
      _scheduleFocus();
    }
  }

  void _scheduleFocus() {
    if (!widget.active || widget.focusRequest == null) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.active) {
        _rowFocus.traversalDescendants.firstOrNull?.requestFocus();
      }
    });
  }

  @override
  void dispose() {
    _rowFocus.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final agent = widget.agent;
    final gatewayId = agent.engine.gatewayId;
    final canShowChats = widget.chatCount > 0;
    void showChats() => ref
        .read(agentChatsRequestProvider.notifier)
        .show(gatewayId, router: GoRouter.maybeOf(context));
    final l10n = AppLocalizations.of(context)!;
    final profile = ref.watch(agentProfileProvider(agent.engine.gatewayId));
    final availability = profile.state == AgentProfileState.approvalRequired
        ? l10n.agentWaitingForApproval
        : agentNavAvailability(
            l10n,
            profile.state == AgentProfileState.unreachable
                ? ConversationListAvailability.unavailable
                : agent.availability,
          );
    Future<void> menu(Offset position) async {
      final action = await showAppMenu<String>(
        context: context,
        position: RelativeRect.fromLTRB(
          position.dx,
          position.dy,
          position.dx,
          position.dy,
        ),
        items: [
          PopupMenuItem(
            value: 'chat',
            enabled: agent.canCreateDraft,
            child: Text(l10n.newChat),
          ),
          PopupMenuItem(
            value: 'show_chats',
            enabled: canShowChats,
            child: Text(l10n.agentShowChats),
          ),
          PopupMenuItem(value: 'settings', child: Text(l10n.homeAgentSettings)),
        ],
      );
      if (!context.mounted) return;
      if (action == 'chat') openAgentChat(context, agent);
      if (action == 'show_chats') showChats();
      if (action == 'settings') openAgentSettings(context, gatewayId);
    }

    final row = ConstrainedBox(
      constraints: const BoxConstraints(minHeight: 44),
      child: GestureDetector(
        onLongPressStart: (details) => unawaited(menu(details.globalPosition)),
        onSecondaryTapUp: (details) => unawaited(menu(details.globalPosition)),
        child: FilterRow(
          key: ValueKey('home-agent-${agent.engine.gatewayId}'),
          icon: const Icon(AppIcons.server, size: 18),
          label: agent.label,
          semanticLabel: agent.canCreateDraft
              ? l10n.homeAgentNewChatSemantics(agent.label)
              : '${agent.label}. $availability',
          trailing: agent.canCreateDraft
              ? Icon(AppIcons.add, size: 16, color: context.chroma.textTertiary)
              : Text(
                  availability,
                  style: AppTypography.supporting.copyWith(
                    color: context.chroma.textTertiary,
                  ),
                ),
          active: widget.active,
          onTap: () => openAgentChat(context, agent),
        ),
      ),
    );

    void menuFromKeyboard() {
      final box = context.findRenderObject()! as RenderBox;
      unawaited(menu(box.localToGlobal(box.size.center(Offset.zero))));
    }

    final accessibleRow = MergeSemantics(
      child: Semantics(
        customSemanticsActions: canShowChats
            ? {CustomSemanticsAction(label: l10n.agentShowChats): showChats}
            : null,
        child: CallbackShortcuts(
          bindings: {
            const SingleActivator(LogicalKeyboardKey.f10, shift: true):
                menuFromKeyboard,
            const SingleActivator(LogicalKeyboardKey.contextMenu):
                menuFromKeyboard,
          },
          child: Focus(focusNode: _rowFocus, child: row),
        ),
      ),
    );
    return widget.active && widget.focusRequest != null
        ? FocusTraversalOrder(
            order: const NumericFocusOrder(0),
            child: accessibleRow,
          )
        : accessibleRow;
  }
}

/// Management card actions in their shared order.
List<Widget> agentChatSettingsRows(String gatewayId) => [
  AgentNewChatSettingsRow(gatewayId: gatewayId),
  AgentChatsSettingsRow(gatewayId: gatewayId),
];

/// First settings action, admitted by the same catalog as Home and the picker.
class AgentNewChatSettingsRow extends ConsumerWidget {
  const AgentNewChatSettingsRow({required this.gatewayId, super.key});
  final String gatewayId;
  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final agents =
        ref.watch(chatEngineCatalogProvider).asData?.value.agents ??
        const <ChatAgentEngine>[];
    final agent = agents
        .where((a) => a.engine.gatewayId == gatewayId)
        .firstOrNull;
    return SettingsRow(
      key: ValueKey('agent-new-chat-$gatewayId'),
      icon: AppIcons.chat,
      title: l10n.newChat,
      subtitle: l10n.agentNewChatSubtitle,
      semanticLabel: '${l10n.newChat}. ${l10n.agentNewChatSubtitle}',
      enabled: agent?.canCreateDraft == true,
      onTap: agent?.canCreateDraft == true
          ? () => openAgentChat(context, agent!)
          : null,
    );
  }
}
