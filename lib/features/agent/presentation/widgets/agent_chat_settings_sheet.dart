// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:unboundchat/core/config/app_chroma.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_icons.dart';
import '../../../../core/config/spacing.dart';
import '../../../../core/config/typography.dart';
import '../../../../core/widgets/interactive.dart';
import '../../../../shared/utils/app_overlays.dart';
import '../settings/runtime_agent_settings_screen.dart';
import '../settings/runtime_chat_settings_body.dart';

/// Existing settings route backed by the runtime Agent settings screen.
class AgentChatSettingsScreen extends StatelessWidget {
  /// Creates the route body.
  const AgentChatSettingsScreen({super.key});

  @override
  Widget build(BuildContext context) => const RuntimeAgentSettingsScreen();
}

/// Agent settings for one chat, or global settings before a chat exists.
class AgentChatSettingsSheet extends StatelessWidget {
  /// Creates the sheet body.
  const AgentChatSettingsSheet({
    super.key,
    this.conversationId,
    this.asPane = false,
  });

  /// The chat being configured, when one already exists.
  final int? conversationId;

  /// Whether this body is displayed within a page.
  final bool asPane;

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    final header = asPane
        ? null
        : Padding(
            padding: const EdgeInsets.fromLTRB(
              AppSpacing.l,
              AppSpacing.l,
              AppSpacing.l,
              0,
            ),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    conversationId == null
                        ? l10n.agentModeBadge
                        : l10n.runtimeSettingsThisChatTitle,
                    style: AppTypography.screenTitle.copyWith(
                      color: context.chroma.textPrimary,
                    ),
                  ),
                ),
                Interactive(
                  style: InteractiveStyle.icon,
                  onTap: () => Navigator.pop(context),
                  semanticLabel: l10n.close,
                  child: const Icon(AppIcons.close, size: 18),
                ),
              ],
            ),
          );
    final chatId = conversationId;
    if (chatId != null) {
      return RuntimeChatSettingsBody(
        conversationId: chatId,
        header: header,
        shrinkWrap: !asPane,
      );
    }
    return RuntimeAgentSettingsBody(header: header, shrinkWrap: !asPane);
  }
}

/// Opens the agent settings for a chat or the global defaults.
Future<void> showAgentChatSettingsSheet({
  required BuildContext context,
  int? conversationId,
}) => showAppSheet(
  context: context,
  isScrollControlled: true,
  builder: (_) => AgentChatSettingsSheet(conversationId: conversationId),
);
