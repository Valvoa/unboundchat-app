// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../../core/config/app_icons.dart';
import '../../../../../core/widgets/section_header.dart';
import '../../../../../services/agent/agent_run_notification_settings.dart';
import '../../../../../services/notifications/notification_content_settings.dart';
import '../settings_card.dart';
import '../settings_toggle_row.dart';

/// Tile list shared by [NotificationsSection] (mobile) and
/// `DesktopSettingsShell`'s per-category page.
List<Widget> notificationsSectionTiles() {
  return const [_AgentRunNotificationsToggle(), _NotificationDetailsToggle()];
}

/// Agent-run notification preferences shared by the settings shells.
class NotificationsSection extends ConsumerWidget {
  const NotificationsSection({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.notifications),
        SettingsCard(children: notificationsSectionTiles()),
      ],
    );
  }
}

class _AgentRunNotificationsToggle extends ConsumerWidget {
  const _AgentRunNotificationsToggle();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final enabled = ref.watch(agentRunNotificationsEnabledProvider);
    return SettingsToggleRow(
      icon: AppIcons.notifications,
      title: l10n.agentRunNotifications,
      subtitle: l10n.agentRunNotificationsSubtitle,
      value: enabled,
      onChanged: (value) {
        ref
            .read(agentRunNotificationsEnabledProvider.notifier)
            .setEnabled(value);
      },
    );
  }
}

class _NotificationDetailsToggle extends ConsumerWidget {
  const _NotificationDetailsToggle();

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;
    final visibility = ref.watch(notificationContentVisibilityProvider);
    return SettingsToggleRow(
      icon: AppIcons.notifications,
      title: l10n.notificationShowDetailsTitle,
      subtitle: l10n.notificationShowDetailsSubtitle,
      value: visibility == NotificationContentVisibility.showContent,
      onChanged: (show) {
        ref
            .read(notificationContentVisibilityProvider.notifier)
            .setVisibility(
              show
                  ? NotificationContentVisibility.showContent
                  : NotificationContentVisibility.anonymous,
            );
      },
    );
  }
}
