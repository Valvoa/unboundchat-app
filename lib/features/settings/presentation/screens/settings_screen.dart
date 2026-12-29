// SPDX-License-Identifier: MIT
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:unboundchat/l10n/app_localizations.dart';

import '../../../../core/config/app_config.dart';
import '../../../../core/config/app_icons.dart';
import '../../../../core/config/page_transitions.dart';
import '../../../../core/widgets/section_header.dart';
import '../../../../services/sync/sync_providers.dart';
import '../../../../shared/widgets/circular_icon_button.dart';
import '../../../../shared/widgets/open_rail/kit/list_stagger.dart';
import '../widgets/sections/about_section.dart';
import '../widgets/sections/account_section.dart';
import '../widgets/sections/api_keys_section.dart';
import '../widgets/sections/appearance_section.dart';
import '../widgets/sections/chat_section.dart';
import '../widgets/sections/notifications_section.dart';
import '../widgets/sections/support_section.dart';
import '../widgets/settings_card.dart';
import '../widgets/settings_row.dart';
import 'advanced_settings_screen.dart';
import '../widgets/settings_footer.dart';
import '../widgets/settings_profile_card.dart';
import '../widgets/settings_scaffold.dart';
import '../widgets/settings_search.dart';

class SettingsScreen extends ConsumerWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    final l10n = AppLocalizations.of(context)!;

    return SettingsScaffold(
      title: l10n.settings,
      actions: [
        CircularIconButton(
          icon: AppIcons.search,
          tooltip: l10n.searchSettings,
          onPressed: () => showSearch(
            context: context,
            delegate: SettingsSearchDelegate(l10n: l10n),
          ),
        ),
        const SizedBox(width: 4),
      ],
      child: SingleChildScrollView(
        // Pad past the Android system nav bar / iOS home indicator so
        // the "Made with care" footer isn't clipped on edge-to-edge.
        padding: EdgeInsets.only(
          bottom: 24 + MediaQuery.of(context).padding.bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            const StaggeredReveal(index: 0, child: SettingsProfileCard()),

            // Basic settings and the credentials needed to start chatting.

            // Account subscription is hidden on Apple pure-BYOK builds, while
            // recovery-phrase account guidance remains available.
            if (AppConfig.kSubscriptionsEnabled ||
                ref.watch(isSyncAuthenticatedProvider) ||
                ref.watch(isAnonymousSyncAccountProvider))
              const StaggeredReveal(index: 1, child: AccountSection()),

            // API keys are a first-class destination in this BYOK app.
            const StaggeredReveal(index: 2, child: ApiKeysSection()),

            // Chat (assistant hub, agentic chats, folders, projects, …)
            const StaggeredReveal(index: 3, child: ChatSection()),

            // Appearance
            const StaggeredReveal(index: 4, child: AppearanceSection()),

            // Notifications
            const StaggeredReveal(index: 5, child: NotificationsSection()),

            // Support the developer (iOS only — replaces subscription as
            // optional monetization in the pure-BYOK build).
            if (AppConfig.kTipJarEnabled)
              const StaggeredReveal(index: 6, child: SupportSection()),

            // About
            const StaggeredReveal(index: 7, child: AboutSection()),

            // Advanced
            const StaggeredReveal(index: 8, child: _AdvancedEntrySection()),

            const StaggeredReveal(index: 9, child: SettingsFooter()),
          ],
        ),
      ),
    );
  }
}

class _AdvancedEntrySection extends StatelessWidget {
  const _AdvancedEntrySection();

  @override
  Widget build(BuildContext context) {
    final l10n = AppLocalizations.of(context)!;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SectionHeader(label: l10n.advancedSettings),
        SettingsCard(
          children: [
            SettingsRow(
              icon: AppIcons.settingsOutlined,
              title: l10n.advancedSettings,
              subtitle: l10n.advancedSettingsSubtitle,
              onTap: () => Navigator.push(
                context,
                platformPageRoute(
                  builder: (_) => const AdvancedSettingsScreen(),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}
